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
      # The fixture crates exercise the Rust driver in this repository's own
      # CI. The main one is exposed under a `fixture-` prefix; the one whose
      # build script links a library from rust.hostLibraries under
      # `host-library-`.
      fixture = dnixLib.package {
        src = ./fixtures/rust;
        config = ./fixtures/rust/dnix.json;
      };
      hostLibraryFixture = dnixLib.package {
        src = ./fixtures/host-library;
        config = ./fixtures/host-library/dnix.json;
      };
      prefixed = prefix: outputs: nixpkgs.lib.mapAttrs (_system: attrs:
        nixpkgs.lib.mapAttrs' (name: value: nixpkgs.lib.nameValuePair "${prefix}${name}" value) attrs) outputs;
      both = attr: nixpkgs.lib.recursiveUpdate
        (prefixed "fixture-" fixture.${attr})
        (prefixed "host-library-" hostLibraryFixture.${attr});
    in {
      lib = dnixLib;
      packages = both "packages";
      devShells = both "devShells";
    };
}
