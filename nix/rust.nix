# The Rust driver: builds one cdylib crate for every target the environment
# supports, from vendored crates, with cargo. Apple targets are built by
# apple-rust.sh inside the `apple` shell, since they need the host's Xcode.
{ pkgs, zig, env, settings, rust, src, name }:
let
  inherit (pkgs) lib stdenvNoCC;
  isDarwin = pkgs.stdenv.hostPlatform.isDarwin;
  library = settings.library;
  paths = settings.paths;
  registryPath = "${paths.registry}/${paths.registryIndex}";

  workspaceRoot = if rust.workspace == "." then src else src + "/${rust.workspace}";
  workspaceSrc = lib.cleanSourceWith {
    name = "${name}-workspace";
    src = workspaceRoot;
    # Cargo's build directory at the workspace root and the git store are
    # not source; a module directory named target deeper down is.
    filter = path: _type:
      path != toString workspaceRoot + "/target" && baseNameOf path != ".git";
  };

  # Official Rust release with the standard library for every target, and
  # for the fixed host below: build scripts of host-side crates are told
  # that is the host, and some (autocfg) compile a probe for it.
  rustToolchain = pkgs.rust-bin.stable.${settings.toolchains.rust}.minimal.override {
    targets = env.pureTargets ++ lib.optionals isDarwin env.appleTargets ++ [ fixedHost ];
  };
  # zig's linker driver takes -Bdynamic and -Bstatic as orders where GNU
  # ld takes them as preferences: told -Bdynamic by rustc ahead of a library
  # a build script names without a kind, it refuses the archive that is all
  # there is (randomx). The zig that links drops the two hints, which gives
  # zig's default order back: a shared library when there is one, the
  # archive otherwise, as ld does.
  linkingZig = pkgs.writeShellScriptBin "zig" ''
    if [ "''${1:-}" = cc ] || [ "''${1:-}" = c++ ]; then
      args=()
      for arg in "$@"; do
        case "$arg" in -Wl,-Bdynamic|-Wl,-Bstatic) ;; *) args+=("$arg") ;; esac
      done
      exec ${zig}/bin/zig "''${args[@]}"
    fi
    exec ${zig}/bin/zig "$@"
  '';
  # nixpkgs wraps cargo-zigbuild with its own zig on PATH; point it at the
  # pinned official binary instead so the pin actually takes effect. The
  # patch keeps rustc's export list on Windows GNU links, which
  # cargo-zigbuild drops: without it lld exports every global symbol of the
  # DLL and can strip nothing, so the library is many times its size.
  cargoZigbuild = (pkgs.cargo-zigbuild.override { zig = linkingZig; }).overrideAttrs (previous: {
    patches = (previous.patches or [ ]) ++ [ ./cargo-zigbuild-export-list.patch ];
  });

  # Every crate in Cargo.lock, fetched by the checksum recorded there, laid
  # out as <name>-<version> directories like a cargo registry.
  # Git dependencies are fetched at the revision Cargo.lock records, so they
  # need no hashes of their own; outputHashes remains for the odd case.
  vendor = pkgs.rustPlatform.importCargoLock {
    lockFile = workspaceSrc + "/Cargo.lock";
    outputHashes = rust.outputHashes;
    allowBuiltinFetchGit = true;
  };

  # Flags, variables, and tools the package adds, from dnix.json.
  userCflags = target: rust.cflags.${target} or [ ];
  userEnv = lib.concatStringsSep "\n" (lib.mapAttrsToList
    (name: value: "export ${name}=${lib.escapeShellArg value}") rust.env);
  userTools = map (name: pkgs.${name}) rust.tools;

  # Cargo mixes every dependency's metadata hash into a crate's own, and for
  # build scripts and proc macros, which are compiled for the host, that hash
  # includes rustc's `host:` line. Every crate downstream of one therefore
  # gets a host-dependent symbol hash, which also reorders the emitted code.
  # Cargo reads `rustc -vV` through RUSTC_WRAPPER, so this wrapper answers
  # that one query with a fixed host and is transparent otherwise. The fixed
  # name is a real triple that is never a build target here, so no target
  # configuration can be mistaken for host configuration.
  fixedHost = "x86_64-unknown-linux-musl";
  # A qsort that sorts the same on every build host, loaded into rustc;
  # see stable-qsort.c.
  stableQsort = pkgs.runCommandCC "dnix-stable-qsort" { } ''
    mkdir -p $out/lib
    $CC -O2 -shared -fPIC -o $out/lib/libstable-qsort${pkgs.stdenv.hostPlatform.extensions.sharedLibrary} ${./stable-qsort.c}
  '';
  # Set on each rustc command and never exported: another program given it
  # would load the library too, and macOS's own tools, which are arm64e,
  # refuse an arm64 library and abort.
  withStableQsort = "${if isDarwin then "DYLD_INSERT_LIBRARIES" else "LD_PRELOAD"}=${stableQsort}/lib/libstable-qsort${pkgs.stdenv.hostPlatform.extensions.sharedLibrary}";
  rustcWrapper = pkgs.writeShellScript "rustc-fixed-host" ''
    if [ "$#" -eq 2 ] && [ "$2" = "-vV" ]; then
      ${withStableQsort} "$1" -vV | sed 's/^host: .*/host: ${fixedHost}/'
      exit "''${PIPESTATUS[0]}"
    fi
    # Cargo's query for the host's configuration, the one --print=cfg
    # without --target, also answers dnix_host; see host-graph.py.
    if [[ " $* " == *" --print=cfg "* && " $* " != *" --target "* && " $* " != *" --target="* ]]; then
      # rustc answers the queries in order, so cfg must be the last one
      # for dnix_host to land in its answer.
      last=
      for arg in "$@"; do
        case "$arg" in --print=*) last=$arg ;; esac
      done
      if [ "$last" != "--print=cfg" ]; then
        echo "dnix: Cargo no longer asks for the host's cfg last; update rust.nix: $*" >&2
        exit 1
      fi
      ${withStableQsort} "$@" || exit
      echo dnix_host
      exit 0
    fi
    ${withStableQsort} exec "$@"
  '';

  # Native libraries for build scripts and proc macros, from dnix.json's
  # rust.hostLibraries: {"<links>": "<nixpkgs package>"}. Cargo runs those
  # for the host it is told about, the fixed host above, so a -sys crate
  # that only build-time code depends on compiles its C for that triple and
  # fails. Overriding its `links` for the fixed host links this machine's
  # copy from the pinned nixpkgs instead, the way a system library would be.
  #
  # Only host units see the override: the fixed host is never a target, so
  # the shipped library's own C still comes from the target's toolchain.
  # Cargo does not hash an override's contents into crate metadata, so the
  # store paths, which differ between build machines, never reach the
  # library. Which `links` are overridden does change the crate graph, and
  # so the bytes; that set comes from dnix.json and is the same everywhere.
  hostLibraries = rust.hostLibraries;
  # Appends the overrides to the cargo configuration named by its argument,
  # after checking that each package has the library. Only called when the
  # package lists any, so other packages' builds are unchanged.
  hostLibrarySetup =
    assert lib.assertMsg (!(lib.elem fixedHost settings.targets))
      "dnix: the fixed host ${fixedHost} can never be a target, or rust.hostLibraries would reach the shipped library";
    pkgs.writeShellScript "${name}-host-libraries" ''
      set -euo pipefail
      config=''${1:?usage: host-libraries <cargo-config>}
      ${lib.concatStrings (lib.mapAttrsToList (links: attr:
        assert lib.assertMsg (pkgs ? ${attr})
          "dnix.json: rust.hostLibraries.${links} names \"${attr}\", which the pinned nixpkgs does not have";
        let
          libDir = "${lib.getLib pkgs.${attr}}/lib";
          includeDir = "${lib.getDev pkgs.${attr}}/include";
        in ''
          found=
          for file in ${libDir}/lib${links}.*; do [ -e "$file" ] && found=1; done
          if [ -z "$found" ]; then
            echo "dnix.json: rust.hostLibraries.${links} names ${attr}, but ${libDir} has no lib${links}" >&2
            exit 1
          fi
          cat >> "$config" <<'EOF'

          [target.${fixedHost}.${links}]
          rustc-link-lib = ["${links}"]
          rustc-link-search = ["native=${libDir}"]
          include = "${includeDir}"
          EOF
        '') hostLibraries)}
    '';

  # The machines dnix builds on. A platform condition in a vendored manifest
  # that differs between them is widened for build-time dependencies.
  buildHosts = [ "x86_64-unknown-linux-gnu" "aarch64-unknown-linux-gnu" "x86_64-apple-darwin" "aarch64-apple-darwin" ];

  targetVariable = target: builtins.replaceStrings [ "-" ] [ "_" ] target;

  # The dynamic library, the one file a target ships and the lock records.
  # A static library or import library the crate also builds is left
  # behind: nothing uses it, and its member names and debug info carry the
  # build directory and toolchain store paths, so keeping it would only
  # make every comparison fail on bytes nobody receives.
  libraryFile = target:
    if lib.hasInfix "-windows-" target then "${library}.dll" else "lib${library}.so";

  # importCargoLock writes the cargo configuration that serves every crate
  # from the vendored set, including a replacement section per git source,
  # with a placeholder for the vendor directory.
  cargoConfig = ''
    sed "s|cargo-vendor-dir|$vendor|" "$vendor/.cargo/config.toml" > "$CARGO_HOME/config.toml"
  '' + lib.optionalString (hostLibraries != { }) ''
    ${hostLibrarySetup} "$CARGO_HOME/config.toml"
  '';

  mkTarget = target:
    let
      t = env.targets.${target};
      v = targetVariable target;
      # Linux and GNU Windows go through cargo-zigbuild, which configures
      # the compiler, archiver, and linker from the same zig itself.
      viaZigbuild = t ? zigTarget;
      shipped = libraryFile target;
    in stdenvNoCC.mkDerivation ({
      name = "${name}-${target}";
      src = workspaceSrc;
      # perl and make serve build scripts that configure C libraries the
      # classic way (OpenSSL); they run the build, nothing of them is in it.
      nativeBuildInputs = [ rustToolchain pkgs.perl pkgs.gnumake ] ++ t.tools ++ userTools
        ++ lib.optionals viaZigbuild [ cargoZigbuild ];
      dontConfigure = true;
      # Fixup would strip and patch the outputs, changing their bytes.
      dontFixup = true;
      buildPhase = ''
        runHook preBuild
        ${env.setup}
        export CARGO_HOME=$TMPDIR/cargo-home
        mkdir -p "$CARGO_HOME"
        export RUSTC_WRAPPER=${rustcWrapper}
        if [ "$(DNIX_STABLE_QSORT_CHECK=1 "$RUSTC_WRAPPER" rustc --version 2>&1 >/dev/null)" != dnix-stable-qsort ]; then
          echo "dnix: rustc did not load ${stableQsort}, so the code it emits would depend on the build host's C library" >&2
          exit 1
        fi
        vendor=$TMPDIR/vendor
        cp -RL ${vendor} "$vendor"
        chmod -R u+w "$vendor"
        mkdir -p "$TMPDIR/build-hosts"
        for host in ${lib.escapeShellArgs buildHosts}; do
          rustc --print cfg --target "$host" > "$TMPDIR/build-hosts/$host"
        done
        ${pkgs.python3}/bin/python3 ${./host-graph.py} "$vendor" "$TMPDIR"/build-hosts/*
        ${cargoConfig}
        ${t.prepare}

        # Source paths are remapped onto the canonical prefixes, so the
        # build directory never reaches the binaries. Computed at build time
        # because the sandbox directory differs between Linux and macOS. The
        # catch-all comes first: rustc and clang take the last matching
        # prefix. It covers cargo's target directory, whose path otherwise
        # reaches code that build scripts generate.
        remaps=("$TMPDIR=/build" "$PWD=${paths.workspace}" "$vendor=${registryPath}")
        rustflags=()
        # Flags that name directories go to the compiler wrappers, not into
        # CFLAGS, so a build that records its C flags records nothing
        # host-specific; see cc-wrapper.sh. They are spelled as the
        # target's compiler takes them.
        ccargs=()
        for remap in "''${remaps[@]}"; do
          rustflags+=("--remap-path-prefix=$remap")
          ccargs+=("${t.prefixMapFlag}$remap")
        done
        for arg in ${lib.escapeShellArgs t.ldflags}; do
          rustflags+=("-Clink-arg=$arg")
        done
        for dir in "''${dnix_lib_dirs[@]}"; do
          rustflags+=("-Lnative=$dir")
        done
        for dir in "''${dnix_include_dirs[@]}"; do
          ccargs+=("${t.includeFlag}$dir")
        done
        export DNIX_BUILD_ROOT=$TMPDIR
        export DNIX_CC_ARGS=$(printf '%s\n' "''${ccargs[@]}")
        cflags=(${lib.escapeShellArgs t.cflags} "''${dnix_cflags[@]}" ${lib.escapeShellArgs (userCflags target)})
        export CARGO_ENCODED_RUSTFLAGS=$(IFS=$'\x1f'; printf '%s' "''${rustflags[*]}")
        # The cc crate reads CXXFLAGS for C++ sources, not CFLAGS.
        export CFLAGS_${v}="''${cflags[*]}" CXXFLAGS_${v}="''${cflags[*]}"
        ${userEnv}

        cargo ${if viaZigbuild then "zigbuild" else "build"} \
          --locked --offline --release --lib --package ${rust.crate} \
          --manifest-path "$PWD/${rust.manifest}" \
          --target ${t.cargoTarget or target} \
          --target-dir "$TMPDIR/target"
        runHook postBuild
      '';
      installPhase = ''
        runHook preInstall
        mkdir -p "$out/lib"
        cp "$TMPDIR/target/${target}/release/${shipped}" "$out/lib/"
        # Remapping covers paths the compiler records, not strings a crate
        # makes from env!("CARGO_MANIFEST_DIR") or env!("OUT_DIR"); those
        # would differ per host, so fail here rather than drift. The Linux
        # sandbox's /build is the canonical form, so only another build
        # directory can tell host-specific strings apart.
        if [ "$TMPDIR" != /build ]; then
          file=$out/lib/${shipped}
          if grep -a -q -F -e "$PWD" -e "$TMPDIR/target" -e "$TMPDIR/vendor" "$file"; then
            echo "$file embeds the build directory; a crate turns its manifest or output directory into a string, which no remap can fix" >&2
            exit 1
          fi
        fi
        runHook postInstall
      '';
      "CC_${v}" = t.cc;
      "CXX_${v}" = t.cxx;
      "AR_${v}" = t.ar;
      "RANLIB_${v}" = t.ranlib;
    } // lib.optionalAttrs (!viaZigbuild) {
      # cargo-zigbuild supplies the linker itself where it drives the build.
      "CARGO_TARGET_${lib.toUpper v}_LINKER" = t.linker;
    });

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

  # What apple-rust.sh needs, resolved here so the script carries no
  # defaults of its own.
  settingsFile = pkgs.writeText "${name}-dnix-settings.json" (builtins.toJSON settings);
  rustFile = pkgs.writeText "${name}-dnix-rust.json" (builtins.toJSON {
    inherit (rust) crate manifest;
    inherit library;
  });
  appleBuild = pkgs.writeShellScriptBin "dnix-apple-build" ''
    exec ${./apple-rust.sh} "$@"
  '';
in
{
  packages = targetPackages // {
    inherit vendor all;
    default = all;
  };
  devShells = {
    default = pkgs.mkShellNoCC {
      packages = [ rustToolchain zig cargoZigbuild pkgs.jq ];
    };
  } // lib.optionalAttrs isDarwin {
    # No C compiler from nixpkgs: Apple targets must link with Xcode's.
    apple = pkgs.mkShellNoCC ({
      packages = [ rustToolchain pkgs.jq appleBuild ] ++ userTools;
      # The same fixed host as the pure derivations, so crate metadata does
      # not depend on the Mac that builds.
      RUSTC_WRAPPER = rustcWrapper;
      DNIX_SETTINGS = settingsFile;
      DNIX_RUST = rustFile;
      DNIX_SRC = workspaceSrc;
      DNIX_VENDOR = vendor;
      DNIX_CC_WRAPPER = ./cc-wrapper.sh;
    } // lib.optionalAttrs (hostLibraries != { }) {
      DNIX_HOST_LIBRARIES = hostLibrarySetup;
    });
  };
}
