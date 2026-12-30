# The C++ driver: builds one shared library for every target the environment
# supports, from the package's own source and the inputs dnix.json pins,
# with CMake or with a build script the package supplies. Apple targets are
# built by apple-cxx.sh inside the `apple` shell, since they need the host's
# Xcode.
{ pkgs, zig, env, settings, cxx, src, name }:
let
  inherit (pkgs) lib stdenvNoCC;
  isDarwin = pkgs.stdenv.hostPlatform.isDarwin;
  library = settings.library;
  paths = settings.paths;

  sourceRoot = if cxx.source == "." then src else src + "/${cxx.source}";
  sourceSrc = lib.cleanSourceWith {
    name = "${name}-source";
    src = sourceRoot;
    filter = path: _type: baseNameOf path != ".git";
  };

  # Every input the package's source does not hold, fetched by the hash
  # dnix.json records: a file kept as it is, or an archive unpacked. An
  # empty hash makes the first build report the one to record. The hash is
  # SHA-256, as sha256sum prints it for a file or as Nix does (sha256-…).
  fetched = lib.mapAttrs (sourceName: spec:
    let
      hash = spec.hash or "";
      pinned =
        if hash == "" then { hash = lib.fakeHash; }
        else if builtins.match "[0-9a-f]{64}" hash != null then { sha256 = hash; }
        else { inherit hash; };
    in (if spec.unpack or false then pkgs.fetchzip else pkgs.fetchurl)
      ({ name = sourceName; url = spec.url; } // pinned)) cxx.sources;
  # The inputs under their own names. The build links to them from its own
  # directory instead, so their paths in anything it records are the same
  # on every host; this is for looking at what a package builds from.
  sources = pkgs.linkFarm "${name}-sources" fetched;

  # Flags, variables, and tools the package adds, from dnix.json.
  userCflags = target: cxx.cflags.${target} or [ ];
  userEnv = lib.concatStringsSep "\n" (lib.mapAttrsToList
    (name: value: "export ${name}=${lib.escapeShellArg value}") cxx.env);
  userTools = map (name: pkgs.${name}) cxx.tools;
  # perl and make serve builds that configure a C library the classic way;
  # like CMake and Ninja they run the build, and nothing of them is in it.
  buildTools = [ pkgs.cmake pkgs.ninja pkgs.gnumake pkgs.perl ];

  # A compiler for the machine that builds, for the programs a build makes
  # only to run them: a code generator, a table of constants. It is the
  # pinned zig again, so the same compiler everywhere. On Linux it links
  # statically against its own musl: the sandbox has no dynamic loader for
  # a program to name. zig's cc adds UBSan to a compile that names no
  # optimisation level, and its traps would end such a program.
  hostPlatform = pkgs.stdenv.hostPlatform;
  buildTriple =
    if isDarwin then "${hostPlatform.parsed.cpu.name}-macos"
    else "${hostPlatform.parsed.cpu.name}-linux-musl";
  buildCompilers = [
    (pkgs.writeShellScriptBin "dnix-build-cc" ''
      exec ${zig}/bin/zig cc -target ${buildTriple} -fno-sanitize=all "$@"
    '')
    (pkgs.writeShellScriptBin "dnix-build-c++" ''
      exec ${zig}/bin/zig c++ -target ${buildTriple} -fno-sanitize=all "$@"
    '')
    (pkgs.writeShellScriptBin "dnix-build-ar" ''
      exec ${zig}/bin/zig ar "$@"
    '')
    (pkgs.writeShellScriptBin "dnix-build-ranlib" ''
      exec ${zig}/bin/zig ranlib "$@"
    '')
    # A linker under GNU ld's interface, for a build that asks for one by
    # name: libtool's configure will not go on without, though it links
    # through the compiler. zig's lld links ELF for any machine.
    (pkgs.writeShellScriptBin "dnix-ld" ''
      exec ${zig}/bin/zig ld.lld "$@"
    '')
  ];
  # The tools that read and rewrite objects, from the pinned LLVM, which
  # handles every target's format. Only these: its ar and ranlib write the
  # host's archive format unless told otherwise, as each target's own are.
  llvm = pkgs."llvmPackages_${toString settings.toolchains.llvm}";
  objectTools = pkgs.runCommand "dnix-object-tools" { } ''
    mkdir -p "$out/bin"
    for tool in nm strip objcopy; do
      ln -s ${llvm.llvm}/bin/llvm-$tool "$out/bin/llvm-$tool"
    done
  '';
  buildMachine = ''
    export CC_FOR_BUILD=dnix-build-cc CXX_FOR_BUILD=dnix-build-c++
    export AR_FOR_BUILD=dnix-build-ar RANLIB_FOR_BUILD=dnix-build-ranlib
    export NM=llvm-nm STRIP=llvm-strip OBJCOPY=llvm-objcopy
  '';

  # The dynamic library, the one file a target ships and the lock records.
  libraryFile = target:
    if lib.hasInfix "-windows-" target then "${library}.dll" else "lib${library}.so";

  # What the build is given besides the compilers: where its inputs are,
  # where to leave the library, and how it is named.
  buildEnvironment = ''
    export DNIX_LIBRARY=${lib.escapeShellArg library}
    export DNIX_OUT=$TMPDIR/dnix-out
    export DNIX_SOURCES=$TMPDIR/dnix-sources
    export DNIX_JOBS=''${NIX_BUILD_CORES:-1}
    mkdir -p "$DNIX_OUT" "$DNIX_SOURCES"
  '';

  # The build itself, the same on every target, Apple ones included: the
  # package's script, or CMake configured for a release with the library
  # written straight to $DNIX_OUT. A build tree's own run path is left out
  # of the library, and a DLL is named as on every other platform's
  # toolchain, without MinGW's lib prefix. With Microsoft's toolchain the
  # C++ runtime is linked in, as every other target's is, so the DLL needs
  # no redistributable beside it; an option of the package's comes later
  # and wins.
  build =
    if cxx.build != null then ''
      bash "$PWD"/${lib.escapeShellArg cxx.build}
    '' else ''
      cmake -S . -B "$TMPDIR/dnix-cmake" \
        -DCMAKE_BUILD_TYPE=Release \
        -DCMAKE_BUILD_WITH_INSTALL_RPATH=ON \
        -DCMAKE_MSVC_RUNTIME_LIBRARY=MultiThreaded \
        -DCMAKE_PROJECT_INCLUDE=${./cmake-project.cmake} \
        -DCMAKE_LIBRARY_OUTPUT_DIRECTORY="$DNIX_OUT" \
        -DCMAKE_RUNTIME_OUTPUT_DIRECTORY="$DNIX_OUT" \
        ${lib.escapeShellArgs (lib.mapAttrsToList (option: value: "-D${option}=${value}") cxx.options)}
      cmake --build "$TMPDIR/dnix-cmake" --target ${lib.escapeShellArg cxx.target} --parallel "$DNIX_JOBS"
    '';
  buildScript = pkgs.writeText "${name}-dnix-build.sh" build;

  mkTarget = target:
    let
      t = env.targets.${target};
      msvc = lib.hasSuffix "-windows-msvc" target;
      gnuWindows = lib.hasInfix "-windows-gnu" target;
      android = lib.hasInfix "-linux-android" target;
      # Linux and GNU Windows: zig's clang compiles them and zig links them.
      zigBuilt = t ? zigTarget;
      shipped = libraryFile target;
      # The environment's own wrapper of that name.
      wrapper = name: "${lib.findFirst (tool: (tool.name or "") == name)
        (throw "dnix: no compiler named ${name} for ${target}") t.tools}/bin/${name}";
      # The flags that keep host details out of the library reach every
      # compiler through DNIX_CC_ARGS (see cc-wrapper.sh). A build that
      # clears its environment loses them without noticing: the library
      # still builds, and differs per host. So each compiler is entered
      # through a stub that will not run without the variable.
      entered = name: command: pkgs.writeShellScriptBin name ''
        if [ -z "''${DNIX_CC_ARGS:-}" ]; then
          echo "${name}: DNIX_CC_ARGS is not set. A build that clears its environment (env -i) must pass DNIX_CC_ARGS and DNIX_BUILD_ROOT on to the compilers." >&2
          exit 1
        fi
        exec ${command} "$@"
      '';
      # A zig compiler is entered through zig-cc-front.sh as well, which
      # takes the commands of a build written for GCC that zig's cc does
      # not; see there. The target is zig's without the glibc floor.
      fronted = name: driver: extension: entered name (lib.concatStringsSep " " [
        pkgs.runtimeShell "${./zig-cc-front.sh}" name (wrapper name) "${zig}/bin/zig" driver
        (builtins.head (builtins.match "([^.]+)(\\..*)?" t.zigTarget)) extension
        (if gnuWindows then "pe" else "elf") "${objectTools}/bin/llvm-nm" "--"
      ]);
      compilers = map (tool:
        let name = tool.name or ""; in
        if name != t.cc && name != t.cxx then tool
        else if !zigBuilt then entered name (wrapper name)
        else if name == t.cc then fronted name "cc" "c"
        else fronted name "c++" "cpp") t.tools;
      # A GNU Windows build compiles its resources (a version block, an
      # icon) with windres, which libtool and CMake both look for: LLVM's,
      # preprocessing with the target's own compiler, so that the headers
      # an .rc file includes are the ones its C does.
      windres = pkgs.writeShellScriptBin "dnix-windres-${target}" ''
        exec ${llvm.llvm}/bin/llvm-windres \
          --target=${builtins.head (lib.splitString "-" target)}-w64-mingw32 \
          --preprocessor=${t.cc} \
          --preprocessor-arg=-E --preprocessor-arg=-xc --preprocessor-arg=-DRC_INVOKED \
          "$@"
      '';
      # A flag that names a directory (where the NDK's crt objects are
      # taken from) goes to the wrappers with the other such flags.
      namesDirectory = lib.hasPrefix "-B";
      ldflags = builtins.filter (flag: !(namesDirectory flag)) t.ldflags;
      # What every link gets, from the wrappers and not from LDFLAGS, which
      # a build may never read. No debug sections: zig compiles the C++
      # runtime it links into the library, and with debug information
      # unless the link strips it, line tables that name zig's own headers
      # by store path, which differs per host system. On Android the NDK's
      # C++ runtime goes into the library, as zig's does on the targets it
      # builds: one file ships, with nothing beside it to load. Its symbols
      # stay inside: exported, they would be the ones another library in
      # the same process resolves its own C++ runtime to.
      linkArgs = lib.optionals (!msvc) ([ "-Wl,--strip-debug" ]
        ++ lib.optionals android [
          "-static-libstdc++"
          "-Wl,--exclude-libs,libc++_static.a"
          "-Wl,--exclude-libs,libc++abi.a"
        ]);
    in stdenvNoCC.mkDerivation {
      name = "${name}-${target}";
      src = sourceSrc;
      nativeBuildInputs = buildTools ++ compilers ++ buildCompilers ++ [ objectTools ]
        ++ lib.optional gnuWindows windres ++ userTools;
      dontConfigure = true;
      # Fixup would strip and patch the outputs, changing their bytes.
      dontFixup = true;
      buildPhase = ''
        runHook preBuild
        ${env.setupWithoutBindgen}
        ${t.prepare}
        ${t.cmake}
        ${buildEnvironment}
        ${buildMachine}
        ${lib.concatStrings (lib.mapAttrsToList (sourceName: path: ''
          ln -sfn ${path} "$DNIX_SOURCES"/${lib.escapeShellArg sourceName}
        '') fetched)}

        # Source paths are remapped onto canonical prefixes, so neither the
        # build directory nor a toolchain's store path reaches the library.
        # Computed at build time because the sandbox directory differs
        # between Linux and macOS. The catch-all comes first: clang takes
        # the last matching prefix.
        remaps=("$TMPDIR=/build" "$PWD=${paths.workspace}")
        ${lib.concatMapStrings (root: ''
          remaps+=(${lib.escapeShellArg "${root.path}=${root.name}"} "$(realpath ${lib.escapeShellArg root.path})=${root.name}")
        '') t.roots}
        # Flags that name directories go to the compiler wrappers, not into
        # CFLAGS, so a build that records its C flags records nothing
        # host-specific; see cc-wrapper.sh. They are spelled as the
        # target's compiler takes them.
        ccargs=()
        ${lib.optionalString (msvc && isDarwin) ''
          # Clang's Microsoft ABI hashes the input name into anonymous
          # namespace RTTI before applying -ffile-prefix-map. Give it the
          # Linux sandbox's /build name even for absolute inputs from CMake.
          # The lower VFS layer reads the real files under that name. The
          # upper one redirects the driver's existing paths to those names.
          cat > "$TMPDIR/dnix-read.yaml" <<EOF
          version: 0
          use-external-names: false
          roots: [{type: directory-remap, name: /build, external-contents: "$TMPDIR"}]
          EOF
          cat > "$TMPDIR/dnix-name.yaml" <<EOF
          version: 0
          use-external-names: true
          roots: [{type: directory-remap, name: "$TMPDIR", external-contents: /build}]
          EOF
          ccargs+=(/clang:-ivfsoverlay "/clang:$TMPDIR/dnix-read.yaml"
                   /clang:-ivfsoverlay "/clang:$TMPDIR/dnix-name.yaml")
          remaps+=("/build=/build" "/build/''${PWD#"$TMPDIR"/}=${paths.workspace}")
        ''}
        for remap in "''${remaps[@]}"; do
          ccargs+=("${t.prefixMapFlag}$remap")
        done
        for dir in "''${dnix_include_dirs[@]}"; do
          ccargs+=("${t.includeFlag}$dir")
        done
        # The flags that keep the output host-independent go there as well
        # as into CFLAGS: a C++ project's build, unlike cargo's, may never
        # read CFLAGS, and may ask for debug information itself. The
        # wrapper's flags come last, so they are the ones that hold.
        ccargs+=(${lib.escapeShellArgs (t.cflags ++ builtins.filter namesDirectory t.ldflags)})
        # The wrappers' flags reach every command, one that only compiles
        # and one that only links alike, and clang warns of each a command
        # has no use for. A build that turns warnings into errors, as
        # ZeroMQ's does, must not fail on flags it never wrote.
        ccargs+=(-Wno-unused-command-line-argument ${lib.escapeShellArgs linkArgs})
        ldflags=(${lib.escapeShellArgs ldflags})
        for dir in "''${dnix_lib_dirs[@]}"; do
          ${if msvc then ''
            ldflags+=("/libpath:$dir")
          '' else ''
            ccargs+=("-L$dir")
          ''}
        done
        export DNIX_BUILD_ROOT=$TMPDIR
        export DNIX_CC_ARGS=$(printf '%s\n' "''${ccargs[@]}")
        cflags=(${lib.escapeShellArgs t.cflags} "''${dnix_cflags[@]}" ${lib.escapeShellArgs (userCflags target)})
        export DNIX_TARGET=${target}
        export DNIX_LIBRARY_FILE=${lib.escapeShellArg shipped}
        export CC=${t.cc} CXX=${t.cxx} AR=${t.ar} RANLIB=${t.ranlib}
        ${lib.optionalString (!msvc) ''
          export LD=dnix-ld
        ''}
        ${lib.optionalString gnuWindows ''
          export RC=dnix-windres-${target} WINDRES=dnix-windres-${target}
        ''}
        export CFLAGS="''${cflags[*]}" CXXFLAGS="''${cflags[*]}" LDFLAGS="''${ldflags[*]}"
        ${userEnv}

        ${build}
        runHook postBuild
      '';
      installPhase = ''
        runHook preInstall
        file=$DNIX_OUT/${shipped}
        if [ ! -f "$file" ]; then
          echo "The build left no ${shipped} in \$DNIX_OUT; it has: $(ls "$DNIX_OUT" | tr '\n' ' ')" >&2
          exit 1
        fi
        mkdir -p "$out/lib"
        cp "$file" "$out/lib/"
        # Remapping covers the paths a compiler records, not a string the
        # build makes of a directory itself. Those would differ per host,
        # so fail here rather than drift. The Linux sandbox's /build is the
        # canonical form, so only another build directory can tell such
        # strings apart; a store path is never canonical, since the
        # toolchains' differ per host system.
        if [ "$TMPDIR" != /build ] && grep -a -q -F -e "$TMPDIR" "$out/lib/${shipped}"; then
          echo "$out/lib/${shipped} embeds the build directory, which no remap can fix:" >&2
          grep -a -o -F -e "$TMPDIR" "$out/lib/${shipped}" | sort | uniq -c | head -n 20 >&2
          exit 1
        fi
        if grep -a -q -F -e "$NIX_STORE/" "$out/lib/${shipped}"; then
          echo "$out/lib/${shipped} embeds store paths, which differ per build host:" >&2
          grep -a -o -E -e "$NIX_STORE/[0-9a-z]{32}-[-.+_?=0-9A-Za-z]+[^[:cntrl:]\"' ]*" "$out/lib/${shipped}" | sort | uniq -c | head -n 20 >&2
          exit 1
        fi
        runHook postInstall
      '';
    };

  targetPackages = lib.genAttrs env.pureTargets mkTarget;

  # Every pure target this host can build, plus a SHA256SUMS to diff against
  # another host's.
  all = pkgs.runCommand "${name}-all" { } ''
    ${lib.concatMapStringsSep "\n" (target: ''
      mkdir -p "$out/${target}"
      cp ${targetPackages.${target}}/lib/* "$out/${target}/"
    '') env.pureTargets}
    cd "$out"
    find . -type f ! -name SHA256SUMS | sort | xargs -r sha256sum > SHA256SUMS
  '';

  # What apple-cxx.sh needs, resolved here so the script carries no
  # defaults of its own.
  settingsFile = pkgs.writeText "${name}-dnix-settings.json" (builtins.toJSON settings);
  appleBuild = pkgs.writeShellScriptBin "dnix-apple-build" ''
    exec ${./apple-cxx.sh} "$@"
  '';
in
{
  packages = targetPackages // {
    inherit sources all;
    default = all;
  };
  devShells = {
    default = pkgs.mkShellNoCC {
      packages = buildTools ++ buildCompilers ++ [ objectTools zig pkgs.jq ];
    };
  } // lib.optionalAttrs isDarwin {
    # No C compiler from nixpkgs: Apple targets must compile and link with
    # Xcode's.
    apple = pkgs.mkShellNoCC {
      packages = buildTools ++ [ pkgs.jq appleBuild ] ++ userTools;
      DNIX_SETTINGS = settingsFile;
      DNIX_SRC = sourceSrc;
      DNIX_SOURCE_LINKS = sources;
      DNIX_BUILD_SCRIPT = buildScript;
      DNIX_CC_WRAPPER = ./cc-wrapper.sh;
    };
  };
}
