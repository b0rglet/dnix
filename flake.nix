{
  description = "Reproducible native assets for Dart packages: a flake library and the build hook that uses it";

  inputs = {
    nixpkgs.url = "github:NixOS/nixpkgs/nixos-unstable";
    # Official Rust releases, fetched by hash rather than built from source.
    rust-overlay = {
      url = "github:oxalica/rust-overlay";
      inputs.nixpkgs.follows = "nixpkgs";
    };
    # Official zig releases, same reasoning.
    zig-overlay = {
      url = "github:mitchellh/zig-overlay";
      inputs.nixpkgs.follows = "nixpkgs";
    };
  };

  outputs = { self, nixpkgs, rust-overlay, zig-overlay }:
    let
      dnixLib = import ./nix/lib.nix { inherit nixpkgs rust-overlay zig-overlay; };
      # The fixtures exercise the drivers in this repository's own CI. The
      # main Rust crate is exposed under a `fixture-` prefix; the one whose
      # build script links a library from rust.hostLibraries under
      # `host-library-`; the C++ library, built by CMake from its own source
      # and two pinned inputs, under `cxx-`; the one a script of its own
      # builds, under `cxx-script-`.
      fixture = dnixLib.package {
        src = ./fixtures/rust;
        config = ./fixtures/rust/dnix.json;
      };
      hostLibraryFixture = dnixLib.package {
        src = ./fixtures/host-library;
        config = ./fixtures/host-library/dnix.json;
      };
      cxxFixture = dnixLib.package {
        src = ./fixtures/cxx;
        config = ./fixtures/cxx/dnix.json;
      };
      cxxScriptFixture = dnixLib.package {
        src = ./fixtures/cxx-script;
        config = ./fixtures/cxx-script/dnix.json;
      };
      prefixed = prefix: outputs: nixpkgs.lib.mapAttrs (_system: attrs:
        nixpkgs.lib.mapAttrs' (name: value: nixpkgs.lib.nameValuePair "${prefix}${name}" value) attrs) outputs;
      every = attr: builtins.foldl' nixpkgs.lib.recursiveUpdate { } [
        (prefixed "fixture-" fixture.${attr})
        (prefixed "host-library-" hostLibraryFixture.${attr})
        (prefixed "cxx-" cxxFixture.${attr})
        (prefixed "cxx-script-" cxxScriptFixture.${attr})
      ];
    in {
      lib = dnixLib;
      packages = every "packages";
      devShells = every "devShells";
    };
}
