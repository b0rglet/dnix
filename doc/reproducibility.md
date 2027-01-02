# Reproducibility

Every non-Apple target is a Nix derivation built from toolchains pinned by
hash: the official Rust and zig releases, lld from nixpkgs for the MSVC
link, the Windows SDK fetched by xwin from a pinned Visual Studio channel
manifest, and the Android NDK. The pinned inputs carry the guarantee; the
Nix sandbox (on by default on Linux, `sandbox = true` in `nix.conf` on
macOS) additionally keeps the host out of the build.

Within a build, source paths are remapped onto canonical prefixes (the
build directory to `/build`, the workspace to `paths.workspace`, vendored
crates to the cargo registry prefix), C and C++ objects carry no debug info
or compiler identification, PE timestamps are fixed (lld-link derives them
from the content, zig's lld takes `SOURCE_DATE_EPOCH`), archives use the GNU
format with base names only, and deployment targets are fixed at the
floors. A library that still embeds a build directory, which happens when a
crate turns `env!("CARGO_MANIFEST_DIR")` into a string, fails the build
rather than differing per host.

Some C libraries record how they were built. OpenSSL keeps its compiler
command line and its install directories in `libcrypto`, which would carry
a store path that differs per host system and a build directory that
differs per machine. So every compiler, archiver, and ranlib is a wrapper
invoked by a bare name from `PATH`, the flags that name directories are
added inside the compiler wrapper rather than in `CFLAGS`, and a `-D` macro
whose value mentions the build directory is rewritten to `/build`, the name
the Linux sandbox gives it. What such a library records is then the same
everywhere, and no build can pick up the host's own `ranlib`, which on
macOS would rewrite an archive in Darwin format.

These details make the output independent of the host that builds it:

- **Cargo's host triple.** Cargo mixes rustc's host triple into the metadata
  hash of build scripts and proc macros, and from there into the symbol hash
  of nearly every crate. Cargo reads `rustc -vV` through `RUSTC_WRAPPER`, so
  a wrapper answers that one query with a fixed host.
- **Cargo's host platform.** Cargo resolves the dependencies of build
  scripts and proc macros for the machine running the build: a crate that
  needs `libc` on Linux but not on macOS gives each host a different graph,
  and the metadata hashes follow. The wrapper adds a `dnix_host` flag to
  Cargo's query for the host's configuration, and `nix/host-graph.py`
  rewrites each vendored manifest's platform condition that holds on some
  build hosts and not on others to `cfg(any(dnix_host, …))`. Build-time
  dependencies are then the union of every build host's, the same set
  everywhere; target conditions are untouched, so the library links what
  it did.
- **The C library inside rustc.** LLVM sorts some lists with `qsort`, and
  where two entries compare equal the C library picks their order: glibc's
  merge sort keeps it, macOS's sort does not. On ARM targets that changed
  instruction order and the names of symbols promoted across codegen units.
  The wrapper loads `nix/stable-qsort.c`, glibc's merge sort, into rustc on
  every host (`LD_PRELOAD` or `DYLD_INSERT_LIBRARIES`, removed again before
  rustc starts anything else), and the build stops unless rustc confirms
  it loaded it.
- **bindgen's headers.** bindgen asks a clang for its header directories
  and puts them ahead of libclang's own. Left to look, it found Xcode's
  clang on macOS and none in the Linux sandbox, so the same header gave
  different bindings. `CLANG_PATH` names the clang that belongs to the
  pinned libclang, and Android builds pass the NDK's sysroot, the headers
  their C is compiled against.
- **The C compiler.** nixpkgs' clang is a separate build per host platform
  and emitted different code on each. Linux and Windows targets compile C
  with zig's bundled clang instead, whose output is the same everywhere,
  told never to sanitize: at `-O0` it would add UBSan checks whose records
  name its headers by store path;
  for the MSVC ABI it runs as clang-cl, since build scripts that target it
  assume cl.exe's flag syntax, and for the GNU ABI it links with zig's
  MinGW-w64 runtime, the PE timestamp taken from `SOURCE_DATE_EPOCH` and
  no PDB. zig asks clang for CodeView on Windows, so each object names
  itself in a record even at `-g0`, which no prefix map reaches; the
  wrappers leave the name empty rather than the temporary under the build
  directory that zig compiled into. Android uses the NDK's clang with
  debug info and compiler identification off, which is where its host
  dependence lived.
- **The NDK's crt objects.** Google compiles each NDK host package's
  `crtbegin` objects with that package's own clang, and the darwin and Linux
  packages differ. Every host links the Linux package's objects.

Apple targets embed the SDK version, so they cannot be built in the sandbox.
They are built outside it with a pinned Xcode, inside the flake's `apple`
shell, with the same vendored crates, rustc wrapper, and path remaps, plus
the flags Mach-O needs (a location-independent install name with header
padding, no debug map from the linker, no post-link strip), under an
environment holding nothing from the caller's shell. The Xcode version is
pinned in `nix/defaults.nix` (`toolchains.xcode`, overridable in
`dnix.json`) and checked before building; `toolchains.xcodeBuild` pins the
build number as well, which tells a beta from the release.

## Environment and drivers

`nix/environment.nix` describes each target without reference to any build
tool: compiler, archiver, linker, flags, SDK directories, and a preparation
step. `nix/rust.nix` is the driver that reads those sets and runs cargo;
`nix/cxx.nix` reads the same sets and runs CMake, or a package's own build
script. A Go driver would do the same with its own tool; the parts that
took the effort to get right are shared.

## C++

A C++ library is compiled by the compilers a Rust library's C is: zig's
clang for Linux and Windows, the NDK's for Android, Xcode's for Apple. What
the C++ driver adds is what cargo used to take care of, or never met:

- **The inputs.** A C++ project has no lock file. Everything its source
  does not hold is listed in `cxx.sources` with a hash and fetched by Nix
  as a fixed-output derivation; the build has no network to fetch anything
  else with.
- **Flags a build cannot drop.** cargo's cc crate passes `CFLAGS` to every
  compile. A CMake project or a `configure` script may ignore them, replace
  them, or ask for debug information. So the flags that keep host details
  out (`-g0`, `-fno-ident`, the path remaps, the NDK's crt directory) are
  added by the compiler wrappers, after the build's own arguments, where
  the last one wins, and so is what every link needs. The wrappers read
  them from `DNIX_CC_ARGS` and will not run without it: a build that
  clears its environment fails, where it would otherwise go on and make a
  library that differs per host.
- **MSVC type names.** Clang hashes the source file name into the names
  of types in anonymous namespaces before applying `-ffile-prefix-map`.
  A random macOS sandbox path can therefore change a DLL's runtime type
  information even when `__FILE__` is stable. For MSVC targets on macOS,
  two Clang filesystem overlays let the driver open the original paths
  and give the compiler the same `/build` paths it sees on Linux. The
  fixture exercises this with `dynamic_cast` on anonymous namespace types.
- **The C++ runtime zig builds.** zig compiles libc++, libc++abi, and
  libunwind for the target the first time a link needs them, with debug
  information unless that link strips it, and their line tables name zig's
  headers by store path. Every link through the zig wrappers strips debug
  sections.
- **The C++ runtime in the library.** It is linked statically wherever the
  system has none, so a library is one file: zig's libc++ on Linux and GNU
  Windows, the NDK's `libc++_static` on Android with its symbols kept out
  of the exports, both by the wrappers, and Microsoft's static runtime
  (`/MT`) on MSVC Windows, by the CMake build dnix runs. Apple platforms
  have libc++ in the system, and a library there uses it.
- **The compiler for the build machine.** A build that compiles a program
  only to run it (a code generator, `protoc`, a table of constants) gets
  the pinned zig again, as `CC_FOR_BUILD`: on Linux linking statically
  against zig's musl, since the sandbox has no dynamic loader for the host,
  and without the sanitizer zig adds to unoptimised builds. The same
  generator is then built from the same compiler on every host. (An Apple
  target's build has Xcode's compiler for the Mac instead.)
- **What zig's cc does not compile.** zig's cc compiles files. A command
  with none it hands to clang as it stands: with zig's spelling of the
  target, glibc floor included, which clang rejects, and without the
  target's headers. Boost's build and libtool ask the compiler its version
  and search directories that way and take the failure for a broken
  compiler; a Makefile that lists a header's macros pipes the source in on
  standard input. In front of the zig compilers the C++ driver puts a
  script, `nix/zig-cc-front.sh`, that sends a query to zig without the
  floor and writes piped source to a file first, which the compiler
  records as `/stdin/stdin.c`. cargo's cc crate does neither, so the Rust
  driver's wrappers are unchanged.
- **`--exclude-libs`.** A library made of static libraries links with
  `-Wl,--exclude-libs,ALL` so that it exports its own functions and not its
  dependencies'. The NDK's linker takes the option; zig's cc reads linker
  options itself and refuses this one. The same script takes it off the
  command and, where the command links a shared library for Linux, passes
  a version script instead: the symbols the objects on the command define
  stay global and everything else, zig's C++ runtime included, becomes
  local, which is what the option means. A DLL whose code marks its
  exports (`__declspec(dllexport)`, or a `.def` file) exports nothing
  else, so there the option is dropped; a DLL that marks none would export
  every symbol, and the link fails saying so, as does `--exclude-libs` with
  a list of archives rather than `ALL`. A program exports nothing either
  way, so a `configure` test with the option in `LDFLAGS` links without it.
- **What a GNU Windows build expects of its compiler.** zig names an object
  it is given no name for `x.obj`, as Microsoft's compiler does; a
  `configure` script that finds it decides the host is not a GNU one, and
  libtool then refuses its own objects. The script names it `x.o`. It also
  drops `-mwin32`, which GCC takes to define the macros of a Windows target
  and zig does not know; the target defines them without it. Resources are
  compiled by LLVM's `windres` (`RC`, `WINDRES`), preprocessing with the
  target's compiler.
- **Warnings about dnix's own flags.** Clang warns about compile flags
  on a link and link flags on a compile. Under `-Werror` these warnings
  break the build. On Apple targets the wrapper exempts only its own
  `-fno-ident` from this check. On the other targets the wrappers disable
  the unused command-line argument warning for the whole command.
- **CMake.** The toolchain file names the wrappers, so CMake does not
  search the host for a compiler; the store paths in that file stay in the
  build tree. A build tree's run path is not written into the library
  (`CMAKE_BUILD_WITH_INSTALL_RPATH`), and zig's linker is not asked for a
  dependency file it does not write. nixpkgs' CMake also puts the build
  host's C library on the system paths that `find_library`, `find_path`
  and `find_package` search. A project that links `rt` when it finds it
  found glibc's on a Linux host and nothing on a Mac: a link error for
  another architecture, a dependency on `librt.so.1` in an x86_64 Android
  library. Finds for Linux, Android and Windows targets leave those paths
  out (`CMAKE_FIND_USE_CMAKE_SYSTEM_PATH`); Apple targets keep them, since
  the SDK is found there.

The build ends with a check, as the Rust driver's does: a library that
embeds a build directory other than the sandbox's `/build` fails the build.
The C++ driver also fails one that embeds a store path, since the
toolchains' paths differ per host system, and prints the paths it found;
on a Mac, where the toolchain is Xcode, it fails one that embeds Xcode's
location.

Two fixtures keep this working on every target: `fixtures/cxx`, which
CMake builds, and `fixtures/cxx-script`, whose build script reads neither
`CFLAGS` nor `LDFLAGS` and runs each of the commands above.
