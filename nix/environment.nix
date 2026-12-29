# The per-target build environment: which compiler, archiver, and linker
# each target uses, the flags that keep their output host-independent, and
# the SDKs they need. Nothing here knows which build tool consumes it; the
# language drivers (rust.nix and cxx.nix) read these attribute sets.
#
# Every target set has: cc, cxx, ar, ranlib, linker (names of wrappers that `tools`
# puts on PATH; see cc-wrapper.sh for why names rather than paths), cflags
# and ldflags (lists of host-independent flags), includeFlag and
# prefixMapFlag (how the compiler spells a system include directory and a
# path remap, since clang-cl spells them differently), tools
# (nativeBuildInputs), and prepare (bash run before the build, which may
# append to the arrays dnix_cflags, dnix_include_dirs, and dnix_lib_dirs).
# For a driver that runs CMake itself there are cmake (bash run after
# prepare, which leaves CMAKE_TOOLCHAIN_FILE naming a toolchain file for
# the target) and roots (the toolchain's own directories, with the names
# they are recorded under).
# Targets built through cargo-zigbuild (Linux, and Windows with the GNU
# ABI) add zigTarget, zig's spelling of the triple, and cargoTarget, the
# triple cargo-zigbuild is given, which for Linux carries the glibc floor.
{ pkgs, zig, settings }:
let
  inherit (pkgs) lib stdenvNoCC;
  system = pkgs.stdenv.hostPlatform.system;
  isDarwin = pkgs.stdenv.hostPlatform.isDarwin;
  toolchains = settings.toolchains;
  floors = settings.floors;

  linuxTargets = builtins.filter (lib.hasSuffix "-linux-gnu") settings.targets;
  androidTargets = builtins.filter (lib.hasInfix "-linux-android") settings.targets;
  windowsMsvcTargets = builtins.filter (lib.hasSuffix "-windows-msvc") settings.targets;
  # The GNU ABI in Rust's -gnullvm flavour: MinGW-w64 as the LLVM toolchain
  # builds it, with libunwind and SEH unwinding, which is what zig's is.
  # Rust's older x86_64-pc-windows-gnu assumes GCC's runtime and DWARF
  # unwinding instead, and links three times as much of std into a DLL.
  windowsGnuTargets = builtins.filter (lib.hasSuffix "-windows-gnullvm") settings.targets;
  windowsTargets = windowsMsvcTargets ++ windowsGnuTargets;
  appleTargets = builtins.filter (lib.hasInfix "-apple-") settings.targets;
  # Google ships no NDK host binaries for aarch64 Linux.
  androidSupported = system != "aarch64-linux";
  pureTargets = linuxTargets ++ lib.optionals androidSupported androidTargets ++ windowsTargets;

  llvm = pkgs."llvmPackages_${toString toolchains.llvm}";

  # No debug info in the C objects: with it, the static libraries carry
  # compiler, include, and object paths that differ between hosts. No
  # compiler identification either: the NDK's clang stamps host-specific
  # build flags into it.
  baseCflags = [ "-g0" "-fno-ident" ];

  # Every compiler is a wrapper invoked by a bare name from a bin directory
  # on PATH, through cc-wrapper.sh. A build that records its compiler
  # (OpenSSL's build info, for one) then records a name that is the same on
  # every host, not a store path that differs per host system. The script
  # runs under the store's bash: the Linux sandbox has no /usr/bin/env for
  # its shebang to find.
  wrap = name: command: pkgs.writeShellScriptBin name ''
    exec ${pkgs.runtimeShell} ${./cc-wrapper.sh} ${command} -- "$@"
  '';
  # Archivers take no compiler flags, so they skip the wrapper's additions.
  wrapTool = name: command: pkgs.writeShellScriptBin name ''
    exec ${command} "$@"
  '';
  ccName = target: "dnix-cc-${target}";
  cxxName = target: "dnix-c++-${target}";
  # The name contains "llvm-ar" so the cc crate uses ar-style invocation,
  # which stores base names rather than paths. ranlib is the same tool's
  # `s` operation: left to be found on PATH, a build like OpenSSL's would
  # run the host's ranlib and rewrite the archive in the host's format.
  arName = target: "llvm-ar-dnix-${target}";
  ranlibName = target: "llvm-ranlib-dnix-${target}";

  # zig's clang takes its target from -target; the cc crate's --target with
  # the Rust spelling of the triple would be rejected, so it is dropped.
  wrapWithoutTarget = name: command: pkgs.writeShellScriptBin name ''
    args=()
    for arg in "$@"; do
      case "$arg" in --target=*) ;; *) args+=("$arg") ;; esac
    done
    exec ${pkgs.runtimeShell} ${./cc-wrapper.sh} ${command} -- "''${args[@]}"
  '';
  wrapZig = name: zigArgs: wrapWithoutTarget name "${zig}/bin/zig ${zigArgs}";
  # A CodeView object names the file the compiler wrote in an S_OBJNAME
  # record, which no prefix map reaches: zig's cc driver asks clang for
  # CodeView on Windows targets, so even at -g0 that is a temporary under
  # zig's cache in the build directory, and clang-cl with /Z7 records the
  # output path. The Windows compilers leave the name empty. Not the
  # output's name: the cc crate names an object after a hash of its source
  # directory, which for a source outside the crate, such as one a build
  # script generates, is the build directory's, and so differs per host.
  # The flag goes before a `--`, which ends options for clang-cl, where
  # the cc crate puts one. zig's cc has no such option and rejects it,
  # while CMake's resource preprocessing passes one before the source, so
  # the zig wrappers drop it. A compile of plain assembly does not reach
  # the stage that takes the flag and says so, as it already does about
  # -fno-ident. The cmake crate names the C compiler as the resource
  # compiler on GNU Windows targets, and a toolchain file cannot name
  # another: CMake would delete its cache and configure again, for ever.
  # CMake then drives the compiler as rc.exe, `<defines> <includes>
  # <flags> /fo <object> <source>`; the GNU wrapper preprocesses the script
  # itself, with the target's headers in scope, and hands the result to
  # llvm-rc.
  wrapWindowsCompiler = clangCl: name: command: pkgs.writeShellScriptBin name ''
    args=()
    compile=
    resource=
    for arg in "$@"; do
      case "$arg" in
        --target=*) continue ;;
        ${lib.optionalString (!clangCl) ''
          --) continue ;;
          /fo|/fo*|-fo|-fo*) resource=1 ;;
        ''}
        -c|/c) compile=1 ;;
      esac
      args+=("$arg")
    done
    if [ -n "$resource" ]; then
      object=
      source=
      options=()
      expect=
      for arg in "$@"; do
        if [ -n "$expect" ]; then
          case "$expect" in fo) object=$arg ;; I) options+=(-I "$arg") ;; esac
          expect=
          continue
        fi
        case "$arg" in
          /fo|-fo) expect=fo ;;
          /fo*|-fo*) object=''${arg#???} ;;
          -I|/I) expect=I ;;
          -I*|/I*) options+=(-I "''${arg#??}") ;;
          -D*|/D*) options+=(-D "''${arg#??}") ;;
          *.rc|*.RC) source=$arg ;;
        esac
      done
      "$0" -E -x c -DRC_INVOKED "''${options[@]}" -o "$object.pp" "$source" || exit
      exec ${windowsRc}/bin/llvm-rc /fo "$object" "$object.pp"
    fi
    extra=()
    if [ -n "$compile" ]; then extra=(-Xclang -object-file-name=); fi
    exec ${pkgs.runtimeShell} ${./cc-wrapper.sh} ${command} "''${extra[@]}" -- "''${args[@]}"
  '';

  # Linux: zig provides the C compiler, linker, and a glibc at the floor
  # version, so the result does not depend on the host's toolchain. Windows
  # with the GNU ABI is the same toolchain with zig's bundled MinGW-w64
  # headers and runtime in place of a glibc.
  zigTriple = target: "${builtins.replaceStrings [ "-unknown-linux-gnu" ] [ "-linux-gnu" ] target}.${floors.glibc}";
  zigWindowsTriple = target:
    builtins.replaceStrings [ "-pc-windows-gnullvm" ] [ "-windows-gnu" ] target;
  # zig's cc adds UBSan, with its runtime, to a compile that names no
  # optimisation level, as a build script compiling at -O0 does, and the
  # sanitizer's records name zig's headers by store path, which differs
  # per host system; no wrapper lets it. (zig consumes the flag: UBSan and
  # TSan cannot be asked for through the wrappers, ASan still can. Debug
  # info, which zig also turns on by default, is for CFLAGS' -g0 to
  # refuse.) The GNU Windows flag that keeps CodeView records
  # host-independent (see cflags below) rides in the wrapper too, where a
  # build that ignores CFLAGS still gets it.
  zigCc = target: triple: wrapZig (ccName target) "cc -target ${triple} -fno-sanitize=all";
  zigCxx = target: triple: wrapZig (cxxName target) "c++ -target ${triple} -fno-sanitize=all";
  zigWindowsArgs = "-fno-sanitize=all -gno-codeview-command-line";
  zigWindowsCc = target: triple:
    wrapWindowsCompiler false (ccName target) "${zig}/bin/zig cc -target ${triple} ${zigWindowsArgs}";
  zigWindowsCxx = target: triple:
    wrapWindowsCompiler false (cxxName target) "${zig}/bin/zig c++ -target ${triple} ${zigWindowsArgs}";
  zigAr = target: wrapTool (arName target) "${zig}/bin/zig ar";
  zigRanlib = target: wrapTool (ranlibName target) "${zig}/bin/zig ar s";

  # Android: the pinned NDK's clang at the API floor.
  androidSdk = (pkgs.androidenv.composeAndroidPackages {
    includeNDK = true;
    ndkVersions = [ toolchains.ndk ];
  }).androidsdk;
  ndkHost = if isDarwin then "darwin-x86_64" else "linux-x86_64";
  ndkBin = "${androidSdk}/libexec/android-sdk/ndk-bundle/toolchains/llvm/prebuilt/${ndkHost}/bin";
  ndkSysroot = "${androidSdk}/libexec/android-sdk/ndk-bundle/toolchains/llvm/prebuilt/${ndkHost}/sysroot";
  # Google compiles each NDK host package's crtbegin objects with that
  # package's own clang, so the darwin and Linux packages ship different
  # bytes for them, and crtbegin_so.o is linked into every shared library.
  # Every host links the Linux package's objects instead. The checksum is
  # the one androidenv records for the same download.
  ndkLinuxZip = pkgs.fetchurl {
    url = toolchains.ndkLinux.url;
    sha256 = toolchains.ndkLinux.sha256;
  };
  androidCrt = pkgs.runCommand "android-ndk-crt-${toolchains.ndk}" {
    nativeBuildInputs = [ pkgs.unzip ];
  } ''
    unzip -q ${ndkLinuxZip} \
      'android-ndk-*/toolchains/llvm/prebuilt/linux-x86_64/sysroot/usr/lib/*/${toString floors.android}/crt*.o' \
      -d "$TMPDIR/ndk"
    cd "$TMPDIR"/ndk/android-ndk-*/toolchains/llvm/prebuilt/linux-x86_64/sysroot/usr/lib
    for abi in *; do
      mkdir -p "$out/$abi"
      cp "$abi/${toString floors.android}"/crt*.o "$out/$abi/"
    done
  '';
  # Sysroot directory names differ from the Rust triples for 32-bit ARM.
  androidSysrootDir = target:
    builtins.replaceStrings [ "armv7-linux-androideabi" ] [ "arm-linux-androideabi" ] target;
  androidClang = target:
    "${ndkBin}/${builtins.replaceStrings [ "armv7-" ] [ "armv7a-" ] target}${toString floors.android}-clang";
  # The NDK's per-API driver sets --target with the API level; the cc
  # crate's own --target without one would come later and win, which
  # changes the API the headers assume. Drop the cc crate's.
  androidCc = target: wrapWithoutTarget (ccName target) (androidClang target);
  androidCxx = target: wrapWithoutTarget (cxxName target) "${androidClang target}++";
  # llvm-ar in GNU format.
  androidArchiver = target: wrapTool (arName target) "${llvm.llvm}/bin/llvm-ar --format=gnu";
  androidRanlib = target: wrapTool (ranlibName target) "${llvm.llvm}/bin/llvm-ar --format=gnu s";

  # Windows SDK and CRT for x86_64 and arm64, fetched by xwin from
  # Microsoft's CDN. The Visual Studio channel manifest is pinned by its
  # content-addressed URL and names every package with a hash, so the
  # download set is fixed. Fixed-output: the first build reports the hash
  # to put into toolchains.xwin.splatHash.
  vsChannel = pkgs.fetchurl {
    url = toolchains.xwin.channelUrl;
    sha256 = toolchains.xwin.channelSha256;
  };
  xwinSdk = stdenvNoCC.mkDerivation {
    name = "xwin-sdk";
    nativeBuildInputs = [ pkgs.xwin ];
    outputHashAlgo = "sha256";
    outputHashMode = "recursive";
    outputHash =
      if toolchains.xwin.splatHash == "" then lib.fakeHash else toolchains.xwin.splatHash;
    SSL_CERT_FILE = "${pkgs.cacert}/etc/ssl/certs/ca-bundle.crt";
    buildCommand = ''
      export HOME=$TMPDIR
      # xwin only adds its case-fixing symlinks on case-sensitive file
      # systems, which would make this output differ between hosts. Skip
      # them here; the Windows build generates its own view below. Copy
      # rather than move: the build directory and the store are usually on
      # different file systems, and a rename across them fails.
      xwin --accept-license --arch x86_64,aarch64 --variant desktop \
        --manifest ${vsChannel} --cache-dir "$TMPDIR/xwin-cache" \
        splat --disable-symlinks --copy --output "$out"
    '';
  };
  # zig's clang in its cl driver mode. Build scripts that target the MSVC
  # ABI assume cl.exe's syntax (ring 0.16 passes /GS and names its output
  # with /Fo), and the cc crate drives a compiler called clang-cl that way
  # too, so the compiler has to take cl's flags as well as clang's; the
  # name tells the cc crate which driver it is. zig keeps clang's builtin
  # headers under lib/include, where a resource directory of lib has them.
  # C++ exceptions are on, as in a Visual Studio project: cl.exe compiles
  # a `throw` without them and warns, clang-cl refuses (bitcoinconsensus
  # throws). A flag from the build script comes later and wins.
  windowsCcName = target: "dnix-clang-cl-${target}";
  windowsCc = target: wrapWindowsCompiler true (windowsCcName target)
    "${zig}/bin/zig clang --driver-mode=cl --target=${target} -resource-dir ${zig}/lib /EHsc";
  # llvm-rc preprocesses a resource script with a clang it finds beside
  # itself or on PATH, and the preprocessing CMake does first does not tell
  # it to skip its own. No tool set here has a program called clang, so
  # the llvm-rc the toolchain files name, and the one PATH finds first,
  # gives it zig's for the duration.
  windowsClang = pkgs.writeShellScriptBin "clang" ''
    exec ${zig}/bin/zig clang "$@"
  '';
  windowsRc = pkgs.writeShellScriptBin "llvm-rc" ''
    export PATH=${windowsClang}/bin:$PATH
    exec ${llvm.llvm}/bin/llvm-rc "$@"
  '';
  # Two conventions reach the archiver: ar's (`cq archive objects`, from
  # the cc crate when the archiver's name says llvm-ar) and lib.exe's
  # (`-out:archive objects`, from cc crates before 1.0.9x on any MSVC
  # target, and from the old gcc crate, which runs whatever `lib.exe` is on
  # PATH, so the same script is installed under that name too). Both
  # produce a GNU-format archive of base names. The objects keep their
  # CodeView sections: the linker drops them without a PDB, and removing
  # them would renumber the symbols that the address-significance table
  # refers to, which the linker then rejects.
  windowsArchiver = target: windowsArchiverNamed (arName target);
  windowsLib = windowsArchiverNamed "lib.exe";
  windowsArchiverNamed = name: pkgs.writeShellScriptBin name ''
    lib=
    for arg in "$@"; do
      case "$arg" in -out:*|/out:*|-OUT:*|/OUT:*) lib=1 ;; esac
    done
    if [ -n "$lib" ]; then
      out=
      objects=()
      for arg in "$@"; do
        case "$arg" in
          -out:*|/out:*|-OUT:*|/OUT:*) out=''${arg#*:} ;;
          # lib.exe options (/nologo, CMake's /machine:x64) look like
          # absolute paths; an object is a path that exists.
          /[A-Za-z]*|-[A-Za-z]*) if [ -e "$arg" ]; then objects+=("$arg"); fi ;;
          *) objects+=("$arg") ;;
        esac
      done
      # lib.exe takes the archive it extends as an input; ar appends to it.
      inputs=()
      for arg in "''${objects[@]}"; do
        if [ "$arg" != "$out" ]; then inputs+=("$arg"); fi
      done
      set -- qcs "$out" "''${inputs[@]}"
    fi
    exec ${llvm.llvm}/bin/llvm-ar --format=gnu "$@"
  '';
  windowsRanlib = target: wrapTool (ranlibName target) "${llvm.llvm}/bin/llvm-ar --format=gnu s";
  windowsIncludeDirs = [ "crt/include" "sdk/include/ucrt" "sdk/include/um" "sdk/include/shared" ];
  # xwin names the architectures as LLVM does.
  windowsArch = target: if lib.hasPrefix "aarch64-" target then "aarch64" else "x86_64";
  windowsLibDirs = target:
    map (dir: "${dir}/${windowsArch target}") [ "crt/lib" "sdk/lib/um" "sdk/lib/ucrt" ];
  # LLVM assembles MASM for x86 only; an arm64 project would need armasm64.
  windowsMasm = target: lib.optionalString (windowsArch target == "x86_64") ''
    set(CMAKE_ASM_MASM_COMPILER $(command -v llvm-ml))
    set(CMAKE_ASM_MASM_FLAGS_INIT -m64)
  '';
  # The SDK's headers and import libraries reference each other with
  # casings that differ from the file names, and rustc asks for lowercase
  # import libraries. On a case-sensitive file system that needs symlinks.
  # Build an overlay next to the SDK with every lowercase name plus every
  # casing an #include directive uses, and search both. The overlay is
  # derived purely from the SDK contents.
  windowsPrepare = target: ''
    sdk=${xwinSdk}
    overlay=$TMPDIR/xwin-overlay
    include_dirs="${toString windowsIncludeDirs}"
    lib_dirs="${toString (windowsLibDirs target)}"
    for dir in $include_dirs $lib_dirs; do
      mkdir -p "$overlay/$dir"
      for file in "$sdk/$dir"/*; do
        printf 'file\t%s\t%s\n' "$dir" "''${file##*/}"
      done
    done > "$TMPDIR/xwin-files"
    grep -rhoE '^[[:space:]]*#[[:space:]]*include[[:space:]]*[<"][^>"]+[>"]' \
      $(printf "$sdk/%s " $include_dirs) > "$TMPDIR/xwin-refs" || true
    # Emit "dir, link name, file name" for every lowercase alias and for
    # every casing an #include directive uses that differs from the file.
    awk -F'\t' -v dirs="$include_dirs" '
      BEGIN { n = split(dirs, include, " ") }
      $1 == "file" {
        name[$2 "/" tolower($3)] = $3
        if ($3 != tolower($3)) print $2 "\t" tolower($3) "\t" $3
      }
      /^[[:space:]]*#/ && match($0, /[<"][^>"]+[>"]/) {
        base = substr($0, RSTART + 1, RLENGTH - 2)
        sub(/.*\//, "", base)
        for (i = 1; i <= n; i++) {
          key = include[i] "/" tolower(base)
          if (key in name && name[key] != base) print include[i] "\t" base "\t" name[key]
        }
      }
    ' "$TMPDIR/xwin-files" "$TMPDIR/xwin-refs" | sort -u \
      | while IFS=$'\t' read -r dir link file; do
      [ -e "$overlay/$dir/$link" ] || ln -s "$sdk/$dir/$file" "$overlay/$dir/$link"
    done
    for dir in $include_dirs; do
      dnix_include_dirs+=("$sdk/$dir" "$overlay/$dir")
    done
    for dir in $lib_dirs; do
      dnix_lib_dirs+=("$sdk/$dir" "$overlay/$dir")
    done
    # CMake builds (the cmake crate) get a toolchain file naming the
    # platform, the same clang-cl, and LLVM's stand-ins for Microsoft's
    # tools, as cargo-zigbuild gives Linux builds one. Compile tests link
    # nothing, so no project has to find a C runtime on its own.
    export CMAKE_GENERATOR=Ninja
    export CMAKE_TOOLCHAIN_FILE=$TMPDIR/dnix-windows.cmake
    libpaths=
    for dir in "''${dnix_lib_dirs[@]}"; do libpaths="$libpaths /libpath:$dir"; done
    cat > "$CMAKE_TOOLCHAIN_FILE" <<EOF
    set(CMAKE_SYSTEM_NAME Windows)
    set(CMAKE_SYSTEM_PROCESSOR ${cmakeProcessor target})
    set(CMAKE_C_COMPILER $(command -v ${windowsCcName target}))
    set(CMAKE_CXX_COMPILER $(command -v ${windowsCcName target}))
    ${windowsMasm target}set(CMAKE_RC_COMPILER ${windowsRc}/bin/llvm-rc)
    set(CMAKE_MT $(command -v llvm-mt))
    set(CMAKE_AR $(command -v lib.exe))
    set(CMAKE_LINKER $(command -v lld-link))
    set(CMAKE_EXE_LINKER_FLAGS_INIT "$libpaths")
    set(CMAKE_SHARED_LINKER_FLAGS_INIT "$libpaths")
    set(CMAKE_MODULE_LINKER_FLAGS_INIT "$libpaths")
    set(CMAKE_TRY_COMPILE_TARGET_TYPE STATIC_LIBRARY)
    EOF
  '';

  # What a driver that runs CMake itself adds after `prepare`: a toolchain
  # file naming the platform and the same wrappers, as the Windows targets'
  # `prepare` already writes for build scripts, so CMake compiles with
  # exactly what every other build tool is given. Kept out of `prepare`,
  # which the Rust driver runs: a crate's CMake build is configured by
  # cargo-zigbuild and the NDK there.
  cmakeFile = ''
    export CMAKE_GENERATOR=Ninja
    export CMAKE_TOOLCHAIN_FILE=$TMPDIR/dnix-toolchain.cmake
  '';
  # zig's linker driver has no --dependency-file, which CMake passes to a
  # GNU-style linker it has not been told lacks it.
  cmakeZig = ''
    set(CMAKE_C_LINKER_DEPFILE_SUPPORTED FALSE)
    set(CMAKE_CXX_LINKER_DEPFILE_SUPPORTED FALSE)
  '';
  linuxCmake = target: cmakeFile + ''
    cat > "$CMAKE_TOOLCHAIN_FILE" <<EOF
    set(CMAKE_SYSTEM_NAME Linux)
    set(CMAKE_SYSTEM_PROCESSOR ${builtins.head (lib.splitString "-" target)})
    set(CMAKE_C_COMPILER $(command -v ${ccName target}))
    set(CMAKE_CXX_COMPILER $(command -v ${cxxName target}))
    set(CMAKE_AR $(command -v ${arName target}))
    set(CMAKE_RANLIB $(command -v ${ranlibName target}))
    ${cmakeZig}EOF
  '';
  androidAbi = target: {
    "aarch64-linux-android" = "arm64-v8a";
    "armv7-linux-androideabi" = "armeabi-v7a";
    "i686-linux-android" = "x86";
    "x86_64-linux-android" = "x86_64";
  }.${target};
  # CMake's own Android support takes the compilers from the NDK it is
  # pointed at, past the wrappers. A system version of 1 is what toolchain
  # files older than that support set, and CMake leaves a build that says
  # so alone; the variables below are the ones such files define.
  androidCmake = target: cmakeFile + ''
    cat > "$CMAKE_TOOLCHAIN_FILE" <<EOF
    set(CMAKE_SYSTEM_NAME Android)
    set(CMAKE_SYSTEM_VERSION 1)
    set(CMAKE_SYSTEM_PROCESSOR ${builtins.replaceStrings [ "armv7" ] [ "armv7-a" ] (builtins.head (lib.splitString "-" target))})
    set(CMAKE_ANDROID_ARCH_ABI ${androidAbi target})
    set(ANDROID_ABI ${androidAbi target})
    set(ANDROID_PLATFORM android-${toString floors.android})
    set(ANDROID_NATIVE_API_LEVEL ${toString floors.android})
    set(CMAKE_C_COMPILER $(command -v ${ccName target}))
    set(CMAKE_CXX_COMPILER $(command -v ${cxxName target}))
    set(CMAKE_AR $(command -v ${arName target}))
    set(CMAKE_RANLIB $(command -v ${ranlibName target}))
    EOF
  '';
  # Where each toolchain keeps its headers, and the name the path is given
  # in anything the compiler records. A C++ header that reports its own
  # location (an assertion in an inline function) would otherwise carry a
  # store path, and zig's and the NDK's differ per host system.
  zigRoots = [ { path = "${zig}"; name = "/zig"; } ];
  androidRoots = [ {
    path = "${androidSdk}/libexec/android-sdk/ndk-bundle/toolchains/llvm/prebuilt/${ndkHost}";
    name = "/ndk";
  } ];

  linuxTarget = target: {
    cc = ccName target;
    cxx = cxxName target;
    ar = arName target;
    ranlib = ranlibName target;
    linker = ccName target;
    cflags = baseCflags;
    ldflags = [ ];
    includeFlag = "-isystem";
    prefixMapFlag = "-ffile-prefix-map=";
    tools = [ zig (zigCc target (zigTriple target)) (zigCxx target (zigTriple target)) (zigAr target) (zigRanlib target) ];
    prepare = "";
    cmake = linuxCmake target;
    roots = zigRoots;
    zigTarget = zigTriple target;
    cargoTarget = "${target}.${floors.glibc}";
  };
  androidTarget = target: {
    cc = ccName target;
    cxx = cxxName target;
    ar = arName target;
    ranlib = ranlibName target;
    linker = ccName target;
    cflags = baseCflags;
    # -B makes clang take crtbegin_so.o and crtend_so.o from here first.
    ldflags = [ "-B${androidCrt}/${androidSysrootDir target}" ];
    includeFlag = "-isystem";
    prefixMapFlag = "-ffile-prefix-map=";
    tools = [ (androidCc target) (androidCxx target) (androidArchiver target) (androidRanlib target) ];
    # CMake-based build scripts find the NDK's toolchain file through these.
    prepare = ''
      export ANDROID_NDK_ROOT=${androidSdk}/libexec/android-sdk/ndk-bundle
      export ANDROID_NDK_HOME=$ANDROID_NDK_ROOT
      # bindgen reads the headers the NDK's clang compiles against, as
      # cargo-zigbuild arranges for the Linux targets, and not whatever
      # a search of the build machine turns up.
      export BINDGEN_EXTRA_CLANG_ARGS="--sysroot=${ndkSysroot}"
    '';
    cmake = androidCmake target;
    roots = androidRoots;
  };
  cmakeProcessor = target: if windowsArch target == "aarch64" then "ARM64" else "AMD64";
  # Windows with the GNU ABI: zig's clang, lld, and bundled MinGW-w64, the
  # Linux targets' toolchain driven by cargo-zigbuild, so there is no SDK
  # to fetch. zig links its libc++ for -lc++ and -lstdc++ alike, so C++
  # build scripts work unchanged. An MSVC-built application loads the DLL
  # like any other; the runtime pieces linked into it are what differ.
  windowsGnuTarget = target: let triple = zigWindowsTriple target; in {
    cc = ccName target;
    cxx = cxxName target;
    ar = arName target;
    ranlib = ranlibName target;
    linker = ccName target;
    # The wrapper adds one more: no compiler command line, with its store
    # paths, in the CodeView records of a build script that compiles with
    # -g. COFF objects carry no timestamp for this target unless asked,
    # and the PE header's comes from SOURCE_DATE_EPOCH, which setup fixes.
    cflags = baseCflags;
    # No debug info in the DLL, as /DEBUG:NONE says for MSVC: a link with
    # any writes a PDB beside it and stamps the DLL with a GUID derived
    # from the PDB, whose contents name build paths. rustc only asks for
    # this itself when the profile strips debug info.
    ldflags = [ "-Wl,--strip-debug" ];
    includeFlag = "-isystem";
    prefixMapFlag = "-ffile-prefix-map=";
    tools = [ zig windowsRc llvm.llvm pkgs.ninja (zigWindowsCc target triple) (zigWindowsCxx target triple) (zigAr target) (zigRanlib target) ];
    # CMake builds get a toolchain file naming the platform and the same
    # wrappers, as the MSVC targets do, so their objects are compiled the
    # same way as the rest. It names llvm-rc for resources only when the
    # caller named nothing: the cmake crate names the C compiler, which
    # hands resource scripts on, and naming another over it makes CMake
    # delete its cache and configure again without end.
    prepare = ''
      # bindgen hands clang the Rust triple, and clang rejects -gnullvm;
      # given a --target of its own, bindgen uses that instead. The plain
      # variable: cargo-zigbuild derives the per-target ones from it, and
      # bindgen reads those first.
      export BINDGEN_EXTRA_CLANG_ARGS="--target=${builtins.replaceStrings [ "-gnullvm" ] [ "-gnu" ] target}"
      # zig's MinGW has no import library called synchronization, the
      # SDK's umbrella for api-ms-win-core-synch-l1-2-0, which the windows
      # crate links by that name; one is made from zig's definition of the
      # latter. cargo-zigbuild would copy the definition into zig's own
      # tree for the same purpose, which the store does not allow.
      mkdir -p "$TMPDIR/dnix-import-libraries"
      ${llvm.llvm}/bin/llvm-dlltool -m ${if windowsArch target == "aarch64" then "arm64" else "i386:x86-64"} \
        -d ${zig}/lib/libc/mingw/lib-common/api-ms-win-core-synch-l1-2-0.def \
        -l "$TMPDIR/dnix-import-libraries/libsynchronization.a"
      dnix_lib_dirs+=("$TMPDIR/dnix-import-libraries")
      export CMAKE_GENERATOR=Ninja
      export CMAKE_TOOLCHAIN_FILE=$TMPDIR/dnix-windows.cmake
      cat > "$CMAKE_TOOLCHAIN_FILE" <<EOF
      set(CMAKE_SYSTEM_NAME Windows)
      set(CMAKE_SYSTEM_PROCESSOR ${cmakeProcessor target})
      set(CMAKE_C_COMPILER $(command -v ${ccName target}))
      set(CMAKE_CXX_COMPILER $(command -v ${cxxName target}))
      set(CMAKE_AR $(command -v ${arName target}))
      set(CMAKE_RANLIB $(command -v ${ranlibName target}))
      if(NOT CMAKE_RC_COMPILER)
        set(CMAKE_RC_COMPILER ${windowsRc}/bin/llvm-rc)
      endif()
      set(CMAKE_TRY_COMPILE_TARGET_TYPE STATIC_LIBRARY)
      EOF
    '';
    # `prepare` wrote the toolchain file; a driver that links through CMake
    # needs one more thing in it.
    cmake = ''
      cat >> "$CMAKE_TOOLCHAIN_FILE" <<EOF
      ${cmakeZig}EOF
    '';
    roots = zigRoots;
    zigTarget = triple;
    cargoTarget = target;
  };
  windowsTarget = target: {
    cc = windowsCcName target;
    cxx = windowsCcName target;
    ar = arName target;
    ranlib = ranlibName target;
    linker = "lld-link";
    # No debug info is the cl driver's default (-g0 is not a cl flag). No
    # compiler identification, and no timestamp in the COFF objects: clang
    # stamps one for incremental linking unless told otherwise, which the
    # cc crate does with -Brepro but a build script may not.
    cflags = [ "-fno-ident" "-gno-codeview-command-line" "-mno-incremental-linker-compatible" ];
    # /Brepro derives the PE timestamp from the content. No PDB: its
    # content-derived GUID would otherwise land in the DLL.
    ldflags = [ "/Brepro" "/DEBUG:NONE" ];
    # clang-cl ignores -isystem and -ffile-prefix-map; these are its forms.
    includeFlag = "/imsvc";
    prefixMapFlag = "/clang:-ffile-prefix-map=";
    tools = [ zig llvm.lld windowsRc llvm.llvm pkgs.ninja (windowsCc target) (windowsArchiver target) windowsLib (windowsRanlib target) ];
    prepare = windowsPrepare target;
    # `prepare` wrote the whole toolchain file.
    cmake = "";
    roots = zigRoots;
  };
  # Bash every driver runs first, in three parts: caches inside the
  # sandbox and a fixed timestamp for anything that stamps one, what
  # bindgen needs, and the arrays `prepare` appends to.
  setupCaches = ''
    export HOME=$TMPDIR
    export XDG_CACHE_HOME=$TMPDIR/cache
    export ZIG_GLOBAL_CACHE_DIR=$TMPDIR/zig-global
    export ZIG_LOCAL_CACHE_DIR=$TMPDIR/zig-local
    export SOURCE_DATE_EPOCH=0
  '';
  setupBindgen = ''
    # bindgen loads libclang at build time. Without this it searches the
    # host, which finds nothing in the Linux sandbox and the Mac's own
    # Xcode or Command Line Tools copy on macOS, so builds would fail on
    # one host and depend on the other's Xcode.
    export LIBCLANG_PATH=${llvm.libclang.lib}/lib
    # bindgen also runs a clang to learn its header directories and puts
    # them ahead of libclang's own. Left to look, it found Xcode's clang
    # on macOS and none on Linux, so the same headers gave different
    # bindings; the clang that belongs to the libclang above answers the
    # same everywhere.
    export CLANG_PATH=${llvm.libclang}/bin/clang
  '';
  setupArrays = ''
    dnix_cflags=()
    dnix_include_dirs=()
    dnix_lib_dirs=()
  '';
in
{
  inherit pureTargets appleTargets linuxTargets androidTargets windowsTargets xwinSdk;
  targets = lib.genAttrs pureTargets (target:
    if lib.elem target linuxTargets then linuxTarget target
    else if lib.elem target androidTargets then androidTarget target
    else if lib.elem target windowsGnuTargets then windowsGnuTarget target
    else windowsTarget target);
  # Bash every driver runs first: caches inside the sandbox, a fixed
  # timestamp for anything that stamps one.
  setup = setupCaches + setupBindgen + setupArrays;
  # The same without bindgen's part, for a driver whose builds never run
  # it: libclang is then no input of theirs.
  setupWithoutBindgen = setupCaches + setupArrays;
}
