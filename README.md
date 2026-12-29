# dnix

Native libraries for Dart packages that anyone can rebuild, byte for byte.

A package that ships a Rust or C++ library adds dnix and gets:

- a build hook that downloads the library for the exact release the package
  was published with and checks its hash, or builds it the same way;
- a Nix build whose Linux, Android, and Windows libraries are identical on
  every machine, and whose Apple libraries are identical on every Mac with
  the pinned Xcode;
- CI that rebuilds on four machines, fails if a byte differs, and publishes
  the releases.

## Setup

1. Add dnix to your package's `pubspec.yaml`.

   ```yaml
   dependencies:
     dnix: ^0.1.1
   ```

2. Delegate the build hook in `hook/build.dart` to dnix.

   ```dart
   import 'package:dnix/dnix.dart';

   void main(List<String> args) => buildNativeLibrary(args);
   ```

3. Describe the library in `dnix.json` at the package root.

   ```json
   {
     "name": "frostdart",
     "repository": "https://github.com/cypherstack/frostdart",
     "library": "hrf_api",
     "asset": "frostdart_bindings_generated.dart",
     "rust": { "workspace": "src/serai", "crate": "hrf-api" },
     "toolchains": { "rust": "1.99.1" },
     "targets": ["aarch64-apple-darwin", "x86_64-unknown-linux-gnu"]
   }
   ```

   `library` is the crate's library name (`hrf-api` builds `hrf_api`), and
   the crate must build a `cdylib` with an explicit release profile (see
   [doc/configuration.md](doc/configuration.md)).

   A C or C++ library has a `cxx` section in place of `rust` and
   `toolchains`: `"cxx": { "source": "native" }` builds the CMake project
   in `native`, and a project with a build of its own names a script. See
   [What a C++ library needs](doc/configuration.md#what-a-c-library-needs).

4. Create `flake.nix`. Replace `<commit>` here and in step 5 with the full
   Git SHA of the [dnix](https://github.com/cypherstack/dnix) commit used
   to publish the version you selected.

   ```nix
   {
     inputs.dnix.url = "github:cypherstack/dnix/<commit>";
     outputs = { self, dnix, ... }: dnix.lib.package {
       src = self;
       config = ./dnix.json;
     };
   }
   ```

   Then `git add dnix.json flake.nix && nix flake lock`, and commit
   `flake.lock`. Nix only sees files git knows about, so `git add` new
   files before building.

5. Add `.github/workflows/native.yml` using the same SHA. Replace `main`
   with your default branch if it has a different name.

   ```yaml
   on:
     push:
       branches: [main]
     pull_request:
   permissions:
     contents: write
   concurrency:
     group: native-${{ github.ref }}
     cancel-in-progress: ${{ github.ref != format('refs/heads/{0}', github.event.repository.default_branch) }}
   jobs:
     native:
       uses: cypherstack/dnix/.github/workflows/native.yml@<commit>
   ```

6. Add [the maintainer tools](doc/tools.md) to `tool/` and
   `.dnix-build` to `.gitignore`. Run the tools with plain `dart` to
   skip the package's build hook.

7. Run `dart pub get`, then `dart tool/update_lock.dart` on an Apple
   Silicon Mac with Nix and Xcode 27.0. Commit `dnix.lock`. If you lack a
   required build host, the first CI run prints the lock to commit in its
   job summary. The first build downloads a few gigabytes of toolchains.

   Before [publishing your package to pub.dev](doc/workflow.md#before-publishing-to-pubdev),
   check that the release named in `dnix.lock` is available on GitHub.

## Day to day

**Changed the native code?** Run `dart tool/update_lock.dart` on a Mac and
commit `dnix.lock` with the change. The lock lists the hash of every library
the source now builds to, and names the release that will hold them.

**Working on the native code?** `echo dev > .dnix-build` makes the hook
build locally without checking hashes. The hook sees the file from its next
run on, so touch `dnix.json` once after creating it.

**[CI](doc/workflow.md#how-ci-verifies-native-builds)** reuses toolchain
downloads and builds each target twice. Every required host must agree
with the committed lock before CI can publish from the default branch.

**Users** of the package get the prebuilt library, checked against the lock.
An app can download it from its own mirror instead; see
[Mirrors](doc/configuration.md#mirrors). Anyone can rebuild one platform
and compare:

```
dart tool/verify_release.dart linux
```

## What builds where

| Host | Prebuilt (default) | Build from source |
|---|---|---|
| Linux x86_64 | yes | Linux, Android, and Windows targets |
| Linux aarch64 | yes | Linux and Windows targets |
| macOS on Apple Silicon | yes | every target; Apple ones need Xcode 27.0 |
| macOS on Intel | yes | no |
| Windows | yes | non-Apple targets through WSL2; the Linux host limits above apply |

On Windows, install Nix inside a WSL2 Linux distribution. Native Windows
Dart and Flutter invoke it through `wsl.exe`, then copy the built library
back and verify its hash. The default WSL distribution is used unless the
package's hook user defines specify `wsl_distribution`; see
[Windows source builds](doc/configuration.md#windows-source-builds).

## More

- [doc/configuration.md](doc/configuration.md): every field of `dnix.json`
  and `dnix.lock`, what the crate or the C++ project needs, the build modes.
- [doc/workflow.md](doc/workflow.md): what CI does, how releases happen,
  how to work on a package, how to bump dnix, Rust, or nixpkgs.
- [doc/reproducibility.md](doc/reproducibility.md): how the bytes stay
  identical across hosts.
- [doc/tools.md](doc/tools.md): the maintainer tools.

MIT license. Rust and C++ today; a Go driver can share the same per-target
environment.
