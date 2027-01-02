## Unreleased

* C and C++ libraries. A `cxx` section in `dnix.json`, in place of `rust`,
  builds the library with the same per-target compilers, hook, lock and
  releases: `cxx.source` names a CMake project that dnix configures and
  builds (`cxx.target`, `cxx.options`), or `cxx.build` names a script for
  a library with a build of its own, such as one that builds its
  dependencies first. `cxx.sources` pins what the source does not hold, by
  URL and hash; the build has no network. `cxx.cflags`, `cxx.env` and
  `cxx.tools` are as for Rust. See
  [What a C++ library needs](doc/configuration.md#what-a-c-library-needs).
  Rust packages build from the same derivations as before. Two more CI
  fixtures build a C++ library for every target: `fixtures/cxx` with
  CMake, `fixtures/cxx-script` with a build script.
* For builds written for GCC, the C++ driver's compilers answer version
  and search-directory queries, compile from standard input, honor
  `-Wl,--exclude-libs,ALL` on the link of a shared library, and on the GNU
  Windows targets name objects `x.o`, accept `-mwin32` and come with a
  `windres` (`RC`, `WINDRES`). They refuse to run in an environment a
  build has cleared of `DNIX_CC_ARGS`, the flags that keep a library the
  same on every host. See [C++](doc/reproducibility.md#c).
* Apple C++ builds using `-Werror` can link existing objects without
  Clang rejecting dnix's compile-only `-fno-ident` flag. Clang still
  reports unused arguments from the project.
* C++ builds for the Windows MSVC ABI now use the same source paths for
  anonymous namespace type names on macOS and Linux.
* CMake builds for Linux, Android and Windows targets no longer search
  CMake's system paths, where a Linux build host keeps its own C library.
  A `find_library` could link the host's library into the target, or fail
  on another architecture. Apple targets still find the SDK there.

## 0.1.1

* The reusable GitHub Actions workflow now runs one local Nix build at
  a time on WSL2 to reduce disk usage. Cargo still compiles crates in
  parallel. The workflow logs disk space, memory usage and out-of-memory
  kills every two minutes to help diagnose interrupted builds.

To pick up the workflow fix, pin both the workflow and the Nix flake to
the 0.1.1 release commit. See the
[upgrade instructions](doc/workflow.md#bumping-dnix-rust-or-nixpkgs).

## 0.1.0

First pub.dev release of dnix, extracted from frostdart.

* The Dart build hook downloads a prebuilt Rust library or builds it with
  Nix. Both `prebuilt` and `source` verify the library against `dnix.lock`.
  Use `dev` to test changes before updating the lock.
* `update_lock` builds the libraries and records their SHA-256 hashes.
  `verify_release` rebuilds a platform or target and checks its hashes.
* The reusable GitHub Actions workflow compares builds across four hosts,
  checks the committed lock and publishes the matching native release
  from the default branch.

### Build options

* `rust.hostLibraries` in `dnix.json` links a native library from the pinned
  nixpkgs into build scripts and proc macros, for a `-sys` crate that only
  build-time code uses and whose C cannot be compiled for dnix's fixed
  host, such as `libgit2-sys` under a build script that records git
  information. The override applies only to that host, never to a target,
  and its store paths do not reach the bytes. Packages that do not list any
  build exactly as before. A second CI fixture builds a library whose build
  script calls zlib this way.
* The `mirror` user define names where an app downloads a package's
  prebuilt libraries instead of its release: a URL template with
  `{release}`, `{tag}`, `{target}`, `{file}` and `{asset}`, over http, https
  or `file:`. Downloads are verified against the lock as before, and a
  failed one fails the build; nothing falls back to another source.
* Native Windows source and development builds invoke Nix through WSL2.
  The hook translates paths, builds the requested non-Apple target, copies
  the library back, and retains source mode's pinned hash verification.
  The optional `wsl_distribution` user define selects a distribution;
  otherwise the default is used. `verify_release`, and `update_lock` for
  packages without Apple targets, also work from Windows through WSL2.
  This changes only the Dart build runner; Nix recipes, native sources,
  and expected library hashes are unchanged.
* Source builds resolve the flake from the package directory, supporting
  parent paths containing `#`. Windows source dependencies with non-ASCII
  filenames are tracked correctly.

### Changes for packages migrating from earlier Git revisions

* Three more Windows targets beside `x86_64-pc-windows-msvc`:
  `x86_64-pc-windows-gnullvm` and `aarch64-pc-windows-gnullvm` build with zig's
  MinGW-w64 toolchain, for C and C++ dependencies that need GCC-style flags,
  and `aarch64-pc-windows-msvc` with the SDK's arm64 libraries. A package
  lists the ABI it ships per architecture; the hook serves a Windows build
  from whichever is listed, and from the MSVC one when both are. The SDK is
  now fetched for both architectures, so a `toolchains.xwin` override needs
  the hash of such a splat.
* `rust.cflags` keys must be listed targets; flags for a target the package
  no longer builds are an error rather than silently ignored.
* A CMake build on a Windows target can compile resource scripts: the
  `llvm-rc` on its path has a clang for its preprocessing.
* zig compiles C without its debug-mode sanitizer. A library whose C was
  compiled with no optimisation level changes bytes; one compiled with
  `-O1` or higher does not.
* The default iOS floor is 13, the version Flutter 3.47 asks native assets
  for. With the former default, 15, the hook refused every iOS build. A
  package that kept the default gets new iOS bytes with this version: run
  `dart tool/update_lock.dart`, commit the lock, and the default branch
  publishes the new release. The floor error now says what to change.
* The Windows host in CI loads every x64 Windows library the package lists,
  resolving imports against Windows' own DLLs only, before anything is
  released; a library that fails to load fails the run with the reason.
  Each host job may run for four hours instead of two.
* The workflows pin every action to a commit, the publishing job's included.
* bindgen loads libclang from the pinned LLVM. A crate that generates
  bindings no longer fails to build on Linux, where the sandbox has no
  libclang, nor depends on the Mac's Xcode or Command Line Tools on macOS.
* A library built on macOS is now byte-identical to the same library built
  on Linux. Three things differed by build host, and each change below can
  alter a package's bytes once; run `dart tool/update_lock.dart` after
  updating dnix:
  * Cargo resolved build scripts' and proc macros' dependencies for the
    machine running the build, so a dependency that only one host's
    platform needs changed the symbol hashes of everything above it. A
    platform condition in a vendored manifest that holds on some build
    hosts and not on others now holds on all of them for build-time
    dependencies; what the library itself links is unchanged.
  * LLVM sorts some lists with the C library's `qsort`, and glibc and macOS
    order equal elements differently, which changed instruction order and
    the names of promoted symbols on ARM targets. rustc runs with a `qsort`
    that is glibc's merge sort on every host, and a build stops if rustc
    did not load it.
  * bindgen ran Xcode's clang on macOS, and none on Linux, to find header
    directories, so the same header gave different bindings. It now runs
    the clang that belongs to the pinned libclang, and Android builds hand
    it the NDK's sysroot.
* A target keeps only its dynamic library, the file the lock records and
  the hook ships. A static library or import library the crate also builds
  is no longer in the build output, the CI artifacts, or `SHA256SUMS`; its
  member names and debug info carry the build directory and toolchain
  paths, so it could not be compared across machines.
