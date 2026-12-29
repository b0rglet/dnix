# The flake library consumers call from their own flake.nix:
#
#   outputs = { self, dnix, ... }: dnix.lib.package {
#     src = self;
#     config = ./dnix.json;
#   };
#
# It returns `packages` and `devShells` for every supported system: one
# package per non-Apple target, `all` with a SHA256SUMS, the fetched inputs
# (`vendor` for Rust, `sources` for C++), and the `apple` shell whose
# `dnix-apple-build` command builds the Apple targets.
{ nixpkgs, rust-overlay, zig-overlay }:
let
  lib = nixpkgs.lib;
  defaults = import ./defaults.nix;
  # nixpkgs unstable no longer supports x86_64-darwin as a host. The x86_64
  # macOS target is still built, from an Apple Silicon host.
  systems = [ "x86_64-linux" "aarch64-linux" "aarch64-darwin" ];
  # The same list as supportedTargets in lib/src/targets.dart.
  supportedTargets = [
    "aarch64-apple-darwin"
    "x86_64-apple-darwin"
    "aarch64-apple-ios"
    "aarch64-apple-ios-sim"
    "x86_64-apple-ios"
    "aarch64-linux-android"
    "armv7-linux-androideabi"
    "i686-linux-android"
    "x86_64-linux-android"
    "aarch64-unknown-linux-gnu"
    "x86_64-unknown-linux-gnu"
    "x86_64-pc-windows-msvc"
    "x86_64-pc-windows-gnullvm"
    "aarch64-pc-windows-msvc"
    "aarch64-pc-windows-gnullvm"
  ];

  # A directory or file of the package as dnix.json names it, normalised the
  # same way as the hook: no trailing slashes, no leading ./, "." for the
  # root; nothing absolute and nothing escaping the package.
  normalisePath = given:
    let
      trimmed = let m = builtins.match "(.*[^/])/*" given; in if m == null then "" else builtins.head m;
      stripped = lib.removePrefix "./" trimmed;
      value = if stripped == "" then "." else stripped;
    in {
      inherit value;
      ok = !(lib.hasPrefix "/" given)
        && !(builtins.any (s: s == ".." || s == "") (lib.splitString "/" value))
        && builtins.match ".*[#?\\\\].*" value == null;
    };

  # What the two drivers share: per-target flags, variables, and tools.
  extrasOk = targets: section: builtins.isAttrs section.cflags
    && builtins.all (target: builtins.elem target targets) (builtins.attrNames section.cflags)
    && builtins.all (flags: builtins.isList flags && builtins.all builtins.isString flags) (builtins.attrValues section.cflags)
    && builtins.isAttrs section.env
    && builtins.all builtins.isString (builtins.attrValues section.env)
    && builtins.isList section.tools
    && builtins.all builtins.isString section.tools;

  # dnix.json on top of the defaults. A package names one driver: `rust` or
  # `cxx`. What holds for both is checked first, so a file that lacks a
  # field hears of that field and not of what reads it.
  resolveSettings = config:
    let
      user = builtins.fromJSON (builtins.readFile config);
      merged = lib.recursiveUpdate defaults user;
      unknown = lib.subtractLists supportedTargets user.targets;
    in
    assert lib.assertMsg (user ? name && user ? library && user ? targets)
      "dnix.json needs name, library, and targets";
    assert lib.assertMsg (unknown == [ ])
      "dnix.json lists targets dnix cannot build: ${toString unknown}";
    assert lib.assertMsg (!(user ? rust && user ? cxx))
      "dnix.json names two drivers, rust and cxx; a package builds its library with one";
    if user ? cxx then resolveCxx user merged else resolveRust user merged;

  resolveRust = user: merged:
    let
      rust = { manifest = "Cargo.toml"; outputHashes = { }; cflags = { }; env = { }; tools = [ ]; hostLibraries = { }; } // (user.rust or { });
      rustExtrasOk = extrasOk user.targets rust
        # A `links` name becomes a TOML key and a library name; the value is
        # one nixpkgs attribute.
        && builtins.isAttrs rust.hostLibraries
        && builtins.all (links: builtins.match "[A-Za-z0-9_-]+" links != null) (builtins.attrNames rust.hostLibraries)
        && builtins.all (attr: builtins.isString attr && builtins.match "[A-Za-z_][A-Za-z0-9_'-]*" attr != null) (builtins.attrValues rust.hostLibraries);
      given = rust.workspace or ".";
      workspace = (normalisePath given).value;
    in
    assert lib.assertMsg (user ? rust && rust ? workspace && rust ? crate)
      "dnix.json needs rust.workspace (the directory holding Cargo.lock) and rust.crate (the cargo package to build), or a cxx section for a C++ library";
    assert lib.assertMsg (normalisePath given).ok
      "dnix.json: rust.workspace must be a directory inside the package, relative to its root, like src/native or \".\", not \"${given}\"";
    assert lib.assertMsg rustExtrasOk
      "dnix.json: rust.cflags must map a listed target to a list of strings, rust.env a variable to a string, rust.tools must list nixpkgs package names, and rust.hostLibraries must map a `links` name (letters, digits, _ and -) to a nixpkgs package name";
    assert lib.assertMsg (merged.toolchains ? rust)
      "dnix.json needs toolchains.rust, the Rust version to build with";
    merged // {
      rust = rust // { inherit workspace; };
      paths = {
        workspace = if workspace == "." then "/${merged.name}" else "/${merged.name}/${workspace}";
      } // merged.paths;
    };

  resolveCxx = user: merged:
    let
      cxx = { target = merged.library; options = { }; build = null; sources = { }; cflags = { }; env = { }; tools = [ ]; } // user.cxx;
      given = cxx.source;
      source = (normalisePath given).value;
      script = if cxx.build == null then null else normalisePath cxx.build;
      scripted = cxx.build != null;
      # A CMake cache entry is written as -D<name>=<value>; a source's name
      # is a file name in the build and in the store.
      optionsOk = builtins.isAttrs cxx.options
        && builtins.all (option: builtins.match "[A-Za-z_][A-Za-z0-9_]*" option != null) (builtins.attrNames cxx.options)
        && builtins.all builtins.isString (builtins.attrValues cxx.options)
        && builtins.isString cxx.target
        && builtins.match "[A-Za-z0-9_.+-]+" cxx.target != null;
      sourceOk = spec: builtins.isAttrs spec
        && builtins.isString (spec.url or null)
        && builtins.match "(https?|ftp)://[^[:space:]]+" spec.url != null
        && builtins.isString (spec.hash or "")
        && builtins.isBool (spec.unpack or false)
        && lib.subtractLists [ "url" "hash" "unpack" ] (builtins.attrNames spec) == [ ];
      sourcesOk = builtins.isAttrs cxx.sources
        && builtins.all (source: builtins.match "[A-Za-z0-9_][A-Za-z0-9_.+-]*" source != null) (builtins.attrNames cxx.sources)
        && builtins.all sourceOk (builtins.attrValues cxx.sources);
    in
    assert lib.assertMsg (builtins.isAttrs user.cxx && builtins.isString (user.cxx.source or null))
      "dnix.json needs cxx.source, the directory holding CMakeLists.txt or the build script";
    assert lib.assertMsg (normalisePath given).ok
      "dnix.json: cxx.source must be a directory inside the package, relative to its root, like src/native or \".\", not \"${given}\"";
    assert lib.assertMsg (!scripted || (builtins.isString cxx.build && script.ok && script.value != "."))
      "dnix.json: cxx.build must be a script inside cxx.source, relative to it, like build.sh";
    assert lib.assertMsg (!scripted || !(user.cxx ? target || user.cxx ? options))
      "dnix.json: cxx.target and cxx.options describe the CMake build dnix runs; a package with cxx.build runs its own";
    assert lib.assertMsg optionsOk
      "dnix.json: cxx.target must name a CMake target and cxx.options must map CMake cache entries to strings, like {\"WITH_TESTS\": \"OFF\"}";
    assert lib.assertMsg sourcesOk
      "dnix.json: cxx.sources must map a file name (letters, digits, _ . + and -) to {\"url\": …, \"hash\": …}, with \"unpack\": true for an archive to unpack";
    assert lib.assertMsg (extrasOk user.targets cxx)
      "dnix.json: cxx.cflags must map a listed target to a list of strings, cxx.env a variable to a string, and cxx.tools must list nixpkgs package names";
    merged // {
      cxx = cxx // { inherit source; build = if scripted then script.value else null; };
      paths = {
        workspace = if source == "." then "/${merged.name}" else "/${merged.name}/${source}";
      } // merged.paths;
    };

  pkgsFor = system: import nixpkgs {
    inherit system;
    overlays = [ rust-overlay.overlays.default ];
    config = {
      # The Android NDK carries Google's SDK license.
      allowUnfree = true;
      android_sdk.accept_license = true;
    };
  };
in
{
  inherit systems defaults supportedTargets;

  package = { src, config }:
    let
      settings = resolveSettings config;
      perSystem = f: lib.genAttrs systems (system:
        let
          pkgs = pkgsFor system;
          zig = zig-overlay.packages.${system}.${settings.toolchains.zig};
          env = import ./environment.nix { inherit pkgs zig settings; };
        in f (if settings ? cxx then import ./cxx.nix {
          inherit pkgs zig env settings src;
          cxx = settings.cxx;
          name = settings.name;
        } else import ./rust.nix {
          inherit pkgs zig env settings src;
          rust = settings.rust;
          name = settings.name;
        }));
    in {
      packages = perSystem (r: r.packages);
      devShells = perSystem (r: r.devShells);
    };
}
