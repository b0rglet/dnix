# Configuration

## dnix.json

The facts about the package that both the hook and the Nix build read.

| Field | Meaning |
|---|---|
| `name` | The package name, used in messages and as the default path prefix. |
| `repository` | The GitHub repository URL. Prebuilt libraries download from its releases. A trailing `.git` is ignored. |
| `library` | The library's base name, without `lib` or an extension. `hrf_api` means `libhrf_api.so`, `libhrf_api.dylib`, `hrf_api.dll`. |
| `asset` | The code asset name the package's `@Native` bindings reference. |
| `rust.workspace` | Directory holding `Cargo.lock`, relative to the package root. `"."` for the root. |
| `rust.crate` | The cargo package to build. |
| `rust.manifest` | `Cargo.toml` to pass to cargo, relative to the workspace. Default `Cargo.toml`. |
| `rust.cflags` | Extra C and C++ flags per target, `{"<target>": ["-D…"]}`, appended to what dnix sets. For a `-sys` crate that needs a define on one platform. Every key must be a listed target, so flags do not go stale unnoticed when a target changes. |
| `rust.env` | Extra environment variables for the build, `{"NAME": "value"}`, set for every target. For example `CXXSTDLIB_aarch64_linux_android: "static:-bundle=c++"` links the NDK's C++ runtime statically instead of shipping `libc++_shared.so`. Not for `CFLAGS`, `CXXFLAGS`, or `RUSTFLAGS`, which dnix composes itself. |
| `rust.tools` | Extra tools build scripts run, as nixpkgs package names, like `["protobuf"]` for a crate that runs `protoc`. They are on `PATH` in the sandbox and in the Apple shell; `perl` and `make` are always there. Their output must not depend on the host, which holds for code generators. |
| `rust.hostLibraries` | Native libraries for build scripts and proc macros, `{"<links>": "<nixpkgs package>"}`, like `{"git2": "libgit2", "z": "zlib"}` for a build script that uses `git2`. The key is the `links` name of the `-sys` crate and the library linked; see [Build-time native libraries](#build-time-native-libraries). |
| `rust.outputHashes` | Normally empty: git dependencies are fetched at the revision `Cargo.lock` records. Only a lock that names a git source without a full revision needs hashes here, as nixpkgs' `importCargoLock` takes them: `{"<crate>-<version>": "sha256-…"}`. |
| `cxx.source` | Directory holding the C or C++ source: its `CMakeLists.txt`, or the script `cxx.build` names. Relative to the package root, `"."` for the root. A `cxx` section selects the C++ driver in place of the Rust one; a package has `rust` or `cxx`, not both. See [What a C++ library needs](#what-a-c-library-needs). |
| `cxx.target` | The CMake target to build, a shared library. Default: `library`. |
| `cxx.options` | CMake cache entries, `{"WITH_TESTS": "OFF"}`, each passed as `-D<name>=<value>`. |
| `cxx.build` | A script inside `cxx.source` that builds the library itself, for a project that is more than one CMake build: one that first builds its dependencies, say. It replaces dnix's CMake commands, so `cxx.target` and `cxx.options` cannot be given with it. See [The build script](#the-build-script). |
| `cxx.sources` | Inputs the package's own source does not hold, `{"<name>": {"url": "https://…", "hash": "…"}}`, each fetched once and checked against its hash; `"unpack": true` unpacks an archive. See [Pinned sources](#pinned-sources). |
| `cxx.cflags` | Extra C and C++ flags per target, as `rust.cflags`. |
| `cxx.env` | Extra environment variables for the build, as `rust.env`. Not for `CC`, `CFLAGS`, and the rest of what dnix sets. |
| `cxx.tools` | Extra tools the build runs, as nixpkgs package names, like `["autoconf", "automake", "libtool"]`. `cmake`, `ninja`, `make`, and `perl` are always there. |
| `targets` | The target triples the package ships. See the list below. |
| `toolchains.rust` | The Rust version to build with, a stable release like `"1.99.1"`. Required for a Rust library. |
| `toolchains.xcode` | The Xcode version for Apple targets. Default `"27.0"`; must match the `macos-runner` the workflow uses. `toolchains.xcodeBuild` optionally pins the build number too, like `"27A266a"`, which tells a beta from the release. |
| `toolchains.*` | Overrides for the other pins: `zig`, `llvm`, `ndk`, `xwin`, `ndkLinux`. Defaults live in `nix/defaults.nix`. An MSVC Windows target fetches the SDK for x86_64 and arm64 together, whichever of the two it is for, so an `xwin` override gives the hash of a splat that holds both; the GNU Windows targets fetch no SDK. |
| `floors` | Lowest supported `macos`, `ios`, `android` (API level) as integers, and `glibc` as a string. Defaults: 12, 13, 24, `"2.28"`. iOS and macOS cannot go above 13: Flutter 3.47 asks native assets for iOS 13 and macOS 13, and writes 13.0 into each iOS framework as its minimum. |
| `paths` | Canonical path prefixes embedded instead of build directories: `workspace` (default `/<name>/<rust.workspace>`, or `/<name>/<cxx.source>`), and for Rust `registry`, `registryIndex`. Defaults are fine. |

Supported targets: `aarch64-apple-darwin`, `x86_64-apple-darwin`,
`aarch64-apple-ios`, `aarch64-apple-ios-sim`, `x86_64-apple-ios`,
`aarch64-linux-android`, `armv7-linux-androideabi`, `i686-linux-android`,
`x86_64-linux-android`, `aarch64-unknown-linux-gnu`,
`x86_64-unknown-linux-gnu`, `x86_64-pc-windows-msvc`,
`x86_64-pc-windows-gnullvm`, `aarch64-pc-windows-msvc`,
`aarch64-pc-windows-gnullvm`. Anything else is rejected by both the hook
and the flake.

Windows comes in two ABIs per architecture. MSVC is what Rust and Flutter
default to; GNU is MinGW-w64 in Rust's `-gnullvm` flavour, built as the
LLVM toolchain builds it, which zig's is. (Rust's older
`x86_64-pc-windows-gnu` assumes GCC's runtime and unwinder, and links far
more of the standard library into a DLL.) List the one the package should
ship, for each architecture it supports: Flutter asks for
the arm64 triple when it builds for Windows on arm, and a package that
lists none for an architecture fails there. The hook serves a Windows
build from whichever ABI is listed, and from the MSVC one when both are.
Listing both builds and publishes both, though no hook then asks for the
GNU one; dnix's own fixture lists all four to prove them.

What decides the choice is the C and C++ in the dependency tree; a crate
without any takes MSVC, the default. On the MSVC targets C is compiled by
clang-cl, which takes cl.exe's flags, with the Windows SDK in scope; a
dependency that needs Microsoft's own compiler builds on neither ABI, and
MASM assembly is assembled only in CMake builds on x86_64, through
`llvm-ml` (the cc crate looks for `ml64.exe`, which is not there, and
LLVM has no MASM assembler for arm64; GNU-syntax `.S` sources are fine
everywhere). On the GNU targets C is compiled by zig's clang in its
GCC-style driver with zig's MinGW-w64 headers, so GCC-style flags and
MinGW conventions apply, `rust.cflags` for the target are spelled that
way, and nothing of the SDK is in scope. What ships differs too: an MSVC
DLL imports the Visual C++ runtime (`vcruntime140.dll`, and `msvcp140.dll`
for C++), the redistributable a Flutter Windows application needs anyway;
a GNU DLL links zig's runtime pieces statically and imports only system
DLLs, at the cost of a larger file. Both allocate from the Universal C
Runtime's heap, so an application loads either kind and may mix them
across packages.

The hook names the field for every mistake in the fields it reads, and
rejects unknown fields so a typo cannot fall back to a default. The Nix
side checks `toolchains`, `paths`, and the rest when it builds.

Every field except `asset` and `repository` is part of the bytes: `name`
and `rust.workspace` (or `cxx.source`) set the path prefix embedded in the
libraries,
`library` names the file, and the toolchains and floors decide the code.
Changing any of them means a new lock and a new release.

## What the crate needs

- `crate-type` includes `cdylib`. The dynamic library is what ships and the
  only file a build keeps; a `staticlib` or import library the crate also
  builds is left behind.
- A release profile that does not depend on toolchain defaults, like the
  fixture in `fixtures/rust/Cargo.toml`:

  ```toml
  [profile.release]
  debug = false
  strip = "debuginfo"
  incremental = false
  ```

- A current `Cargo.lock` with every dependency: the build runs
  `cargo --locked --offline`. Git dependencies are fine; they are fetched
  at the locked revision.
- No `.cargo/config.toml` that changes codegen; the build sets its own
  flags and ignores configuration outside the workspace.
- Build scripts that configure a C library the classic way, such as
  `openssl-src`, work: `perl` and `make` are in the build, and the compiler
  is invoked by a bare name so what such a library records about its build
  is the same on every host.
- No crate that turns `env!("CARGO_MANIFEST_DIR")` or `env!("OUT_DIR")`
  into a string in the library. Remapping covers the paths the compiler
  records, not those; the build fails if a build directory reaches the
  output.

Build scripts and proc macros are fine. Paths inside the build are remapped
to `/build`, `paths.workspace`, and the cargo registry prefix, so generated
code carries no host paths, and C and C++ compiled by build scripts get the
same flags. On the MSVC Windows targets the compiler is clang-cl with C++
exceptions on, as in a Visual Studio project; it takes cl.exe's flags as
well as clang's, so a build script written for either works, and `lib.exe`
is on `PATH` for build scripts that run it by name. On the GNU Windows
targets it is zig's clang as on Linux, with zig's MinGW-w64 headers and
runtime, and C++ gets zig's libc++ whether a build script asks for `c++`
or `stdc++`. A CMake build on Windows (the `cmake` crate, with `cmake` in
`rust.tools`) uses Ninja and a toolchain file that names the same compiler,
`llvm-rc` for resources, and for MSVC LLVM's `llvm-ml` (x86_64 only) and
`lld-link`. On the GNU targets the cmake crate names the C compiler as the
resource compiler itself; the wrapper hands a resource script on to
`llvm-rc`, preprocessed with the target's headers in scope. bindgen is
told the clang spelling of the GNU triple through `BINDGEN_EXTRA_CLANG_ARGS`,
since clang rejects `-gnullvm`; a package that sets that variable itself
keeps the `--target` in it.
Build scripts see only the tools of the Nix build, or on a Mac Xcode's
tools plus the flake's shell, never Homebrew or `~/.cargo/bin`.

### Build-time native libraries

Cargo builds build scripts and proc macros, and their dependencies, for
the host. dnix tells Cargo that host is `x86_64-unknown-linux-musl`
whatever machine builds, so their crate hashes, and through them the
library's symbols, do not depend on the build machine. A `-sys` crate that
only build-time code depends on, such as `libgit2-sys` under a build
script that records git information, then compiles its C for that triple
and fails. List it in `rust.hostLibraries` instead: dnix overrides its
`links` for that host, so Cargo skips its build script and links the
build machine's copy of the library from the pinned nixpkgs, with
`DEP_<LINKS>_INCLUDE` pointing at its headers.

```json
"rust": {
  "workspace": "rust",
  "crate": "example-ffi",
  "hostLibraries": { "git2": "libgit2", "z": "zlib" }
}
```

The override reaches only what runs during the build: the fixed host is
never a target, so a crate the library itself links still compiles its C
with the target's toolchain. Cargo does not hash an override's contents
into crate metadata, so the libraries' store paths, which differ from one
build machine to the next, never reach the bytes; CI's fixture builds
with a different zlib path on every host to keep that true. Which `links`
names are listed does change the crate graph, so the list is part of the
bytes like every other field. A build script must not produce different
code depending on the library's version; the cross-host comparison catches
one that does.

## What a C++ library needs

A package whose library is C or C++ has a `cxx` section instead of `rust`.
Everything else is the same: the hook, the lock, the releases, the targets,
and the per-target compilers, so the same file comes out on every host.

```json
{
  "name": "example",
  "repository": "https://github.com/example/example",
  "library": "example",
  "asset": "example_bindings_generated.dart",
  "cxx": { "source": "native", "options": { "EXAMPLE_TESTS": "OFF" } },
  "targets": ["aarch64-linux-android", "x86_64-unknown-linux-gnu"]
}
```

With only that, dnix runs CMake on `cxx.source`: a `Release` configuration
with a toolchain file that names the target's compiler, Ninja as the
generator, and the `cxx.options`, then builds `cxx.target`. The project
needs:

- A `SHARED` library target named `cxx.target` whose output name is
  `library`. It is the one file a build keeps. dnix names a DLL as the
  other platforms' toolchains do, `<library>.dll`, without MinGW's `lib`.
- Its exported symbols chosen by the source, not by the toolchain's
  defaults: hidden visibility with an export macro, as in
  `fixtures/cxx/include/dnix_cxx_fixture.h`. The C++ runtime is linked into
  the library wherever the system has none of its own (zig's libc++ on
  Linux and GNU Windows, the NDK's on Android with its symbols kept out of
  the exports, Microsoft's static one on MSVC Windows); on Apple platforms
  the library uses the system's. Either way one file ships with no runtime
  beside it.
- Nothing fetched while it builds. The sandbox has no network; what
  `FetchContent` or a `git clone` would download goes in `cxx.sources`.
- No string made of a build directory. `__FILE__` is fine, since the
  compiler's paths are remapped (to `paths.workspace` for the source,
  `/build` for anything the build writes); a `configure_file` that writes
  `CMAKE_BINARY_DIR` into a header is not, and the build fails if a build
  directory or a store path reaches the library. `__DATE__` and `__TIME__`
  are the epoch.

Debug information is always left out and the compiler's identification
with it, whatever the build type asks for.

### Pinned sources

Each entry of `cxx.sources` is fetched by Nix before the build and checked
against its hash, so the build itself needs no network and cannot get
different bytes on another day:

```json
"sources": {
  "sha256.c": {
    "url": "https://raw.githubusercontent.com/B-Con/crypto-algorithms/cfbde48414baacf51fc7c74f275190881f037d32/sha256.c",
    "hash": "4cbc93d30c28cee2a056d6f52cbce6e66ff9450f1d712ee4f59761b9b4486fad"
  },
  "crypto-algorithms": {
    "url": "https://github.com/B-Con/crypto-algorithms/archive/cfbde48414baacf51fc7c74f275190881f037d32.tar.gz",
    "hash": "sha256-ekz2jbHJZB21ouQz55wKBlR1gShZQDlllpy8kqS6bL4=",
    "unpack": true
  }
}
```

(dnix's own C++ fixture, `fixtures/cxx`, builds from these two.)

The build finds them under `$DNIX_SOURCES/<name>` (in CMake,
`$ENV{DNIX_SOURCES}/<name>`): the file as downloaded, or with `unpack` the
archive's contents, without the single top-level directory most archives
have. `hash` is the SHA-256 of the file as `sha256sum` prints it, or
Nix's `sha256-…` form; with `unpack` it is Nix's hash of the unpacked
tree, which is not the archive's. Leave it empty and the first build stops
and prints the hash to record. Name a commit or a release in the URL,
never a branch. `nix build .#sources` fetches them all.

A source archive of a git repository holds no submodules; pin each as a
source of its own, at the commit the parent records.

### The build script

A library that is more than one CMake build (dependencies built first with
their own build systems, patches applied to a pinned tree) names a script
in `cxx.build`. dnix runs it with bash from `cxx.source`, with the same
compilers and sources, and takes the library from where the script leaves
it:

| Variable | Holds |
|---|---|
| `DNIX_TARGET` | The target triple, like `aarch64-linux-android`. |
| `DNIX_LIBRARY`, `DNIX_LIBRARY_FILE` | The library's base name, and the file name to produce for this target: `lib<library>.so`, `<library>.dll`, `lib<library>.dylib`. |
| `DNIX_OUT` | The directory to leave that file in. |
| `DNIX_SOURCES` | The directory holding the pinned sources, each under its name. Read-only: copy what must be patched. |
| `DNIX_JOBS` | How many jobs to run at once. |
| `CC`, `CXX`, `AR`, `RANLIB` | The target's compiler, archiver, and ranlib. The compilers are bare names on `PATH`; for an Apple target the archiver and ranlib are Xcode's, by their paths. |
| `CFLAGS`, `CXXFLAGS`, `LDFLAGS` | The flags dnix builds with. The compilers add the ones that matter for reproducibility themselves, so a build that ignores these still gets them. |
| `DNIX_CC_ARGS`, `DNIX_BUILD_ROOT` | Where the compilers read those flags from. Leave them as they are; see below for a build that clears its environment. |
| `CMAKE_TOOLCHAIN_FILE`, `CMAKE_GENERATOR` | What a plain `cmake` run needs to build for the target. |
| `CC_FOR_BUILD`, `CXX_FOR_BUILD`, `AR_FOR_BUILD`, `RANLIB_FOR_BUILD` | A compiler for the machine that builds, for a generator the build compiles only to run: the pinned zig, or Xcode's for an Apple target. |
| `NM`, `STRIP`, `OBJCOPY` | LLVM's, which read every target's objects. For an Apple target `NM` and `STRIP` are Xcode's and there is no `OBJCOPY`. |
| `LD` | A linker under GNU ld's interface, for a `configure` that will not go on without finding one. Link through the compiler all the same: it links ELF whatever the target (Xcode's `ld` for an Apple one). Not set for the MSVC targets. |
| `RC`, `WINDRES` | On the GNU Windows targets, a `windres` for the resources a library carries. It preprocesses with `CC`, so an `.rc` file sees the headers C does. |
| `TMPDIR` | The build directory; work here, not in the source directory's parents. |

The script runs once per target, in the sandbox, and should do the same
thing on every host: use only these tools and `cxx.tools`, pass
`--host` and the compilers to a `configure` explicitly, and keep build
trees under `$TMPDIR`. The package directory is `paths.workspace` in
anything the compiler records and `$TMPDIR` is `/build`.

The sandbox has `/bin/sh` and nothing else of a system: no `/usr/bin/env`,
no `/bin/bash`. Run a script that starts with either through its
interpreter (`perl ./Configure`, `bash ./autogen.sh`), or rewrite its first
line.

The compilers take the flags that keep a library the same on every host
from `DNIX_CC_ARGS`, and refuse to run without it. A build that clears its
environment (`env -i make`, as some dependency builds do) must pass it on,
and with it `DNIX_BUILD_ROOT`, `HOME`, `TMPDIR`, `SOURCE_DATE_EPOCH`,
zig's `ZIG_GLOBAL_CACHE_DIR` and `ZIG_LOCAL_CACHE_DIR`, and on a Mac
`DEVELOPER_DIR` and `ZERO_AR_DATE`.

For an Android target `ANDROID_NDK_ROOT` and `ANDROID_NDK_HOME` name the
pinned NDK. A build that takes its compiler from there instead of `CC`
(OpenSSL's `android-*` configurations, the NDK's own CMake toolchain file)
goes past those flags, and links start-up objects that differ between a
Linux and a Mac build host. Point such a build at `CC` under the name it
looks for.

An Apple target is built on the Mac itself, outside a sandbox, with the
same tools ahead of the Mac's own on `PATH`; a tool from `cxx.tools`
therefore hides Xcode's of the same name (GNU `libtool`, for one). Give the
library an install name that is not the path it is written to
(`-Wl,-install_name,@rpath/$DNIX_LIBRARY_FILE`; CMake does so by itself),
and pass `$LDFLAGS` to its link, which leaves room for tools that rewrite
that name. `fixtures/cxx-script/build.sh` is a script that builds for every
kind of target this way.

When a CMake project uses `ExternalProject_Add` to build a code generator,
the nested CMake process inherits `CMAKE_TOOLCHAIN_FILE` too. For a
generator that must run on the Mac, give only the outer project the target
toolchain. Keep the host compilers in scope through the build step, when
CMake configures the nested project.

```sh
(
  toolchain=$CMAKE_TOOLCHAIN_FILE
  unset CMAKE_TOOLCHAIN_FILE
  export CC=$CC_FOR_BUILD CXX=$CXX_FOR_BUILD
  cmake -S . -B "$TMPDIR/build" -DCMAKE_TOOLCHAIN_FILE="$toolchain"
  cmake --build "$TMPDIR/build" --parallel "$DNIX_JOBS"
)
```

A script that builds for the MSVC targets asks for Microsoft's static C++
runtime itself (`-DCMAKE_MSVC_RUNTIME_LIBRARY=MultiThreaded`, or `/MT`),
as the CMake build dnix runs does.

On Linux the compiler's headers are the newest glibc's while the library
links against `floors.glibc`. A `configure` that looks for a declaration
finds functions newer than the floor, and the link then misses them
(`gettid`, with the default floor of 2.28). Raise the floor to what the
code needs, or tell `configure` the function is absent.

The compilers are a current clang with its own C++ library, newer than
whatever a library was last built with, and stricter. A `configure` script
made by a recent Autoconf asks for C23 where the compiler has it, which
pre-ANSI function definitions do not survive: `ac_cv_prog_cc_c23=no`, in a
`CONFIG_SITE` file, keeps the older default. libc++ no longer has what
C++17 removed, `std::unary_function` among them, unless asked by name
(`-D_LIBCPP_ENABLE_CXX17_REMOVED_UNARY_BINARY_FUNCTION` and its siblings).

On Linux a program compiled with `CC_FOR_BUILD` is linked statically, since
the sandbox has no loader for it to name. One that a build links against
shared libraries of its own (ICU's tools) therefore does not start; have
such a build make static libraries (`--disable-shared`).

A library that links static libraries exports their functions too unless
the link says otherwise. `-Wl,--exclude-libs,ALL` says so on Linux, Android
and GNU Windows alike (see [reproducibility](reproducibility.md#c)); on
Linux it also keeps the C++ runtime's own symbols out of the exports.
Apple's linker has no such option.

What applies to the library applies to everything linked into it: a
dependency that records its install prefix or its compiler's command line
(OpenSSL does both) records the bare compiler names and, when the prefix
arrives as a `-D` macro, `/build`. A dependency that writes its prefix into
a generated source file as a string embeds the build directory; that is the
same on every Linux and WSL2 host, where the sandbox names it `/build`, and
differs on macOS, where the build then fails rather than drift. Configure
such a dependency with a prefix that does not exist, or with the option
that leaves the path out.

## dnix.lock

What the native source currently builds to. Written by
`dart tool/update_lock.dart`, committed with the change that affected it.

```json
{
  "release": "3f9a1c2b7d4e",
  "date": "2026-10-21",
  "files": {
    "aarch64-apple-darwin/libhrf_api.dylib": "8e04…",
    "x86_64-unknown-linux-gnu/libhrf_api.so": "73e8…"
  }
}
```

- `release` is derived from the hashes: the first twelve hex digits of the
  SHA-256 over the sorted `<file>  <hash>` lines. The GitHub release and tag
  are named `native-<release>`. It changes exactly when the bytes change,
  and a lock whose `release` does not match its hashes is rejected, so a
  mangled merge is caught before anything is downloaded.
- `date` is for people reading the file. Rewriting the lock with unchanged
  hashes keeps it, so the file stays byte-identical.
- `files` lists every dynamic library by `<target>/<file name>`.

The lock does not affect the bytes, so a commit that only adds the lock
builds to the same libraries as the commit before it.

## The flake

`dnix.lib.package { src, config }` returns the package's flake outputs.
`src` is the package directory, normally `self`; `config` is `dnix.json`.

Outputs, per supported host system (`x86_64-linux`, `aarch64-linux`,
`aarch64-darwin`): one package per non-Apple target this host can build,
`all` with a `SHA256SUMS`, `vendor`, the `default` shell, and on macOS the
`apple` shell whose `dnix-apple-build <out-dir> [target...]` builds the
Apple targets. Android targets are not built on `aarch64-linux`, which has
no NDK; Intel Macs are not supported hosts.

Nix reads a git checkout as a flake of its tracked files, so a new file is
invisible until `git add`. The consumer's `flake.lock` has one direct input,
`dnix`; nixpkgs and the Rust and zig overlays are nested under it and are
pinned there too. They decide the bytes as much as dnix does, so commit the
lock and change it on purpose (see the bump section of
[workflow.md](workflow.md)).

## Build modes

The hook's mode comes from a `.dnix-build` file in the package checkout,
then the package's `build` user define in the app's `pubspec.yaml`, then
defaults to `prebuilt`. Hooks receive almost no environment variables, so
none is consulted.

```sh
echo dev > .dnix-build      # while working on the package; add it to .gitignore
```

```yaml
hooks:
  user_defines:
    frostdart:
      build: source         # in an app's pubspec.yaml
```

| Mode | What happens | Needs |
|---|---|---|
| `prebuilt` | Downloads the library of the release `dnix.lock` names and verifies its hash. | Dart only. |
| `source` | Builds with Nix exactly as the release did and verifies the same hash. | Nix on Linux, an Apple Silicon Mac, or WSL2 on Windows; the pinned Xcode for Apple targets. |
| `dev` | Builds with Nix, skipping the Xcode pin and the hash check. | Nix on Linux, an Apple Silicon Mac, or WSL2 on Windows. |

Intel Macs can only use prebuilt libraries. On Windows the hook invokes
Nix inside WSL2 for non-Apple targets, as described below.

In `source` and `dev` mode the hook declares the flake files and the
workspace's files (the git-tracked ones in a checkout, which is what Nix
builds from) as inputs, so editing the native code rebuilds. The hook only
notices files that existed when it last ran: a `.dnix-build` created after
a build takes effect once something else reruns the hook, such as touching
`dnix.json`. Before the first lock exists every mode falls back to `dev`.
The hook refuses static linking and refuses builds whose deployment target
is below the floors, since those could not match the release. Flutter asks
for iOS 13 and macOS 13 whatever the application's own deployment target,
so floors above those make every Apple build fail.

### Mirrors

In `prebuilt` mode the hook downloads from the package's GitHub release:
`<repository>/releases/download/native-<release>/<target>-<file>`. An app
can name a mirror for a package instead, with the `mirror` user define, a
URL template:

```yaml
hooks:
  user_defines:
    frostdart:
      mirror: https://mirror.example/frostdart/{tag}/{asset}
```

| Placeholder | Stands for |
|---|---|
| `{release}` | The release from `dnix.lock`, like `3f9a1c2b7d4e` |
| `{tag}` | `native-` and the release |
| `{target}` | The target triple, like `aarch64-linux-android` |
| `{file}` | The library file name, like `libhrf_api.so` |
| `{asset}` | `<target>-<file>`, the release's own asset name |

The template must name the release (`{tag}` or `{release}`) and the file
(`{asset}`, or `{target}` and `{file}`), so each library of each release has
its own URL. `http`, `https`, and `file` URLs work; a `file` template such
as `file:///srv/prebuilts/frostdart/{tag}/{asset}` builds from a local
copy with no network.

A mirror only changes where the bytes come from. They are checked against
the same `dnix.lock`, so a mirror cannot change what the app ships, and a
missing or wrong file fails the build. Nothing falls back to the release or
to building from source.

### Windows source builds

Install WSL2 with a Linux distribution and install Nix inside it. Flutter
and Dart stay on Windows. In `source` and `dev` mode, dnix starts
`wsl.exe`, translates the package and output paths with `wslpath`, and
builds the requested target in Nix's Linux store. A Windows target still
builds a Windows DLL. The library is copied back to the Windows hook
output directory; `source` mode then checks its hash against `dnix.lock`
before Flutter bundles it. A build or hash failure stops the hook.

The build reads the checked-out native files, including local edits. Keep
native text in LF form through the package's `.gitattributes`, and preserve
any required symlinks and executable permissions. CI builds a fresh clone
on WSL's Linux filesystem, so check for checkout differences when diagnosing
a Windows-only hash mismatch. The expected hash remains the release hash.

By default, dnix uses the default WSL distribution. Inspect installed
distributions with `wsl.exe --list --verbose`, or select one per package:

```yaml
hooks:
  user_defines:
    frostdart:
      build: source
      wsl_distribution: Ubuntu-24.04
```

The selected distribution must be set up for WSL2, and must be able to
access the package and output directories. Nix is found on its `PATH` or
in `~/.nix-profile/bin`, `/nix/var/nix/profiles/default/bin`, or NixOS's
`/run/current-system/sw/bin`, without loading login-shell profiles. The
distribution's existing Nix configuration is retained, and flakes are
enabled for the build. Configure proxies and other Nix environment settings
inside the distribution; Windows environment variables are not forwarded
automatically. The first build downloads Nix's pinned inputs; later builds
reuse its store as usual.

No separate application `dnix.lock` is needed. The package supplies the
same flake, native sources, and expected hashes used on other hosts.
Apple targets still require a Mac; Android targets need an x86_64 Linux
distribution because the NDK is not available on Linux arm64.
