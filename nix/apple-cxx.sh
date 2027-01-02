#!/usr/bin/env bash
# Builds the Apple targets of a C++ package with the pinned Xcode, from the
# same source and inputs, with the same flags and build commands as the pure
# derivations. Runs inside the flake's `apple` shell, which sets
# DNIX_SETTINGS, DNIX_SRC, DNIX_SOURCE_LINKS, DNIX_BUILD_SCRIPT, and
# DNIX_CC_WRAPPER:
#
#   nix develop .#apple --command dnix-apple-build <output-dir> [target...]
#
# Outputs land in <output-dir>/<target>/ with a SHA256SUMS.apple beside them.
set -euo pipefail

# Nothing from the caller's shell reaches the build: CFLAGS, CPATH, CMake's
# variables, and the like would change the bytes, and tools from Homebrew
# would make a build behave differently per Mac. Rerun under an environment
# holding only what the build needs: the shell's own store paths, then
# Xcode's tools. The store comes first, so the make, sed, perl, and bash a
# build runs are the pinned ones the sandboxed targets have and not the
# Mac's own, which are older and BSD's; Xcode's compilers and archiver are
# named by their paths below, and nothing in the shell is called cc or ar.
if [ -z "${DNIX_ISOLATED:-}" ]; then
  store_path=""
  while IFS= read -r -d : entry; do
    case "$entry" in /nix/store/*) store_path="$store_path$entry:" ;; esac
  done <<< "$PATH:"
  keep=(
    HOME="$HOME" PATH="$store_path/usr/bin:/bin" TMPDIR="${TMPDIR:-/tmp}"
    DNIX_SETTINGS="${DNIX_SETTINGS:?run inside the apple shell}" DNIX_SRC="$DNIX_SRC"
    DNIX_SOURCE_LINKS="$DNIX_SOURCE_LINKS" DNIX_BUILD_SCRIPT="$DNIX_BUILD_SCRIPT"
    DNIX_CC_WRAPPER="$DNIX_CC_WRAPPER"
  )
  if [ -n "${DEVELOPER_DIR:-}" ]; then keep+=(DEVELOPER_DIR="$DEVELOPER_DIR"); fi
  if [ -n "${DNIX_ANY_XCODE:-}" ]; then keep+=(DNIX_ANY_XCODE="$DNIX_ANY_XCODE"); fi
  exec env -i DNIX_ISOLATED=1 "${keep[@]}" bash "${BASH_SOURCE[0]}" "$@"
fi

out=${1:?usage: dnix-apple-build <output-dir> [target...]}
shift
settings=${DNIX_SETTINGS:?run inside the apple shell}
name=$(jq -r .name "$settings")
library=$(jq -r .library "$settings")

configured=()
while IFS= read -r target; do configured+=("$target"); done \
  < <(jq -r '.targets[] | select(contains("-apple-"))' "$settings")
targets=("$@")
if [ ${#targets[@]} -eq 0 ]; then targets=("${configured[@]}"); fi

# The SDK version is embedded in every Mach-O, so the Xcode version is part
# of the reference environment. DNIX_ANY_XCODE=1 builds with whatever
# xcode-select points at, Command Line Tools included; that output is not
# expected to match the reference. Otherwise the pinned Xcode is used: the
# one DEVELOPER_DIR or xcode-select names if it matches, else whichever
# bundle under /Applications reports the pinned version (and build, when
# toolchains.xcodeBuild pins one).
export DEVELOPER_DIR=${DEVELOPER_DIR:-$(/usr/bin/xcode-select -p)}
xcode_version() {
  DEVELOPER_DIR=$1 /usr/bin/xcodebuild -version 2>/dev/null | awk 'NR == 1 { print $2 }'
}
xcode_build() {
  DEVELOPER_DIR=$1 /usr/bin/xcodebuild -version 2>/dev/null | awk 'NR == 2 { print $3 }'
}
xcode_matches() {
  [ "$(xcode_version "$1")" = "$expected_xcode" ] \
    && { [ -z "$expected_build" ] || [ "$(xcode_build "$1")" = "$expected_build" ]; }
}
if [ "${DNIX_ANY_XCODE:-}" = 1 ]; then
  echo "$name: building with the toolchain at $DEVELOPER_DIR, not the pinned Xcode" >&2
else
  expected_xcode=$(jq -r .toolchains.xcode "$settings")
  expected_build=$(jq -r '.toolchains.xcodeBuild // ""' "$settings")
  if ! xcode_matches "$DEVELOPER_DIR"; then
    for candidate in /Applications/Xcode*.app; do
      [ -d "$candidate" ] || continue
      if xcode_matches "$candidate/Contents/Developer"; then
        export DEVELOPER_DIR=$candidate/Contents/Developer
        break
      fi
    done
  fi
  if ! xcode_matches "$DEVELOPER_DIR"; then
    echo "Xcode $expected_xcode${expected_build:+ ($expected_build)} is required and no bundle under /Applications has it; found '$(xcode_version "$DEVELOPER_DIR") ($(xcode_build "$DEVELOPER_DIR"))' at $DEVELOPER_DIR" >&2
    exit 1
  fi
  echo "$name: building with Xcode $(xcode_version "$DEVELOPER_DIR") ($(xcode_build "$DEVELOPER_DIR")) at $DEVELOPER_DIR" >&2
fi

work=$(cd "$(mktemp -d)" && pwd -P)
trap 'rm -rf "$work"' EXIT

macos_floor="$(jq -r .floors.macos "$settings").0"
ios_floor="$(jq -r .floors.ios "$settings").0"
workspace_prefix=$(jq -r .paths.workspace "$settings")

export SOURCE_DATE_EPOCH=0
# Apple's ar and ranlib stamp the time into an archive unless told not to.
export ZERO_AR_DATE=1
export CMAKE_GENERATOR=Ninja
export DNIX_LIBRARY=$library
export DNIX_LIBRARY_FILE=lib$library.dylib
DNIX_JOBS=$(/usr/sbin/sysctl -n hw.ncpu)
export DNIX_JOBS

for target in "${targets[@]}"; do
  # What clang calls the target, the SDK it is built against, and what
  # CMake calls the platform. Rust's x86_64-apple-ios is the simulator.
  case "$target" in
    aarch64-apple-darwin) triple=arm64-apple-macos$macos_floor sdk=macosx system=Darwin floor=$macos_floor ;;
    x86_64-apple-darwin) triple=x86_64-apple-macos$macos_floor sdk=macosx system=Darwin floor=$macos_floor ;;
    aarch64-apple-ios) triple=arm64-apple-ios$ios_floor sdk=iphoneos system=iOS floor=$ios_floor ;;
    aarch64-apple-ios-sim) triple=arm64-apple-ios$ios_floor-simulator sdk=iphonesimulator system=iOS floor=$ios_floor ;;
    x86_64-apple-ios) triple=x86_64-apple-ios$ios_floor-simulator sdk=iphonesimulator system=iOS floor=$ios_floor ;;
    *) echo "$target is not an Apple target" >&2; exit 1 ;;
  esac
  architecture=${triple%%-*}
  sysroot=$(/usr/bin/xcrun --sdk "$sdk" --show-sdk-path)

  # A build directory per target, laid out as the sandbox lays out a pure
  # build: the source beside the build's own files, all under one root.
  root=$work/$target
  mkdir -p "$root/bin" "$root/dnix-out" "$root/dnix-sources"
  # The flake already filtered the source (no .git).
  cp -RL "$DNIX_SRC" "$root/src"
  chmod -R u+w "$root/src"
  for source in "$DNIX_SOURCE_LINKS"/*; do
    [ -e "$source" ] || continue
    ln -s "$(readlink "$source")" "$root/dnix-sources/${source##*/}"
  done

  # Like the sandboxed targets, the compilers are wrappers invoked by a bare
  # name, so a build that records its compiler records the same name on
  # every Mac; see cc-wrapper.sh. They are Xcode's, whatever else is on
  # PATH, told the target and the SDK here since nothing else would. And
  # like the sandboxed targets' they will not run without DNIX_CC_ARGS,
  # which a build that clears its environment would lose unnoticed.
  for pair in "cc:/usr/bin/cc" "c++:/usr/bin/c++"; do
    wrapper=$root/bin/dnix-${pair%%:*}-$target
    {
      printf '#!/bin/bash\n'
      printf 'if [ -z "${DNIX_CC_ARGS:-}" ]; then\n'
      printf '  echo "%s: DNIX_CC_ARGS is not set. A build that clears its environment (env -i) must pass DNIX_CC_ARGS and DNIX_BUILD_ROOT on to the compilers." >&2\n' "${wrapper##*/}"
      printf '  exit 1\nfi\n'
      printf 'exec %q %q -target %q -isysroot %q -- "$@"\n' \
        "$DNIX_CC_WRAPPER" "${pair#*:}" "$triple" "$sysroot"
    } > "$wrapper"
    chmod +x "$wrapper"
  done

  export CMAKE_TOOLCHAIN_FILE=$root/dnix-toolchain.cmake
  cat > "$CMAKE_TOOLCHAIN_FILE" <<EOF
set(CMAKE_SYSTEM_NAME $system)
set(CMAKE_SYSTEM_PROCESSOR $architecture)
set(CMAKE_OSX_ARCHITECTURES $architecture)
set(CMAKE_OSX_SYSROOT $sysroot)
set(CMAKE_OSX_DEPLOYMENT_TARGET $floor)
set(CMAKE_C_COMPILER $root/bin/dnix-cc-$target)
set(CMAKE_CXX_COMPILER $root/bin/dnix-c++-$target)
set(CMAKE_AR /usr/bin/ar)
set(CMAKE_RANLIB /usr/bin/ranlib)
EOF

  # The catch-all comes first: clang takes the last matching prefix. Xcode's
  # own location differs from one Mac to the next too, and a C++ header
  # that reports where it is would carry it.
  remaps=("$root=/build" "$root/src=$workspace_prefix" "$DEVELOPER_DIR=/Xcode.app/Contents/Developer")
  # Flags that name directories go to the compiler wrappers, not into CFLAGS.
  # No debug information whatever the build asks for: these come last.
  ccargs=()
  for remap in "${remaps[@]}"; do
    ccargs+=("-ffile-prefix-map=$remap")
  done
  # Clang has no use for -fno-ident when linking existing objects. Scope
  # the exemption to our flag so -Werror still catches unused project flags.
  ccargs+=(-g0 --start-no-unused-arguments -fno-ident --end-no-unused-arguments)
  export DNIX_BUILD_ROOT=$root
  DNIX_CC_ARGS=$(printf '%s\n' "${ccargs[@]}")
  export DNIX_CC_ARGS

  # The flags the package adds for this target, from dnix.json.
  cflags=$(jq -r --arg t "$target" '.cxx.cflags[$t] // [] | join(" ")' "$settings")
  export CFLAGS="-g0${cflags:+ $cflags}"
  export CXXFLAGS=$CFLAGS
  # Room for tools that rewrite the install name to an absolute path (dart
  # test does), and no debug map from the linker.
  export LDFLAGS="-Wl,-headerpad_max_install_names -Wl,-S"
  export DNIX_TARGET=$target
  export DNIX_OUT=$root/dnix-out
  export DNIX_SOURCES=$root/dnix-sources
  export CC=dnix-cc-$target CXX=dnix-c++-$target AR=/usr/bin/ar RANLIB=/usr/bin/ranlib
  # For programs a build makes only to run them, and for reading objects:
  # Xcode's own, for the Mac itself.
  export CC_FOR_BUILD=/usr/bin/cc CXX_FOR_BUILD=/usr/bin/c++
  export AR_FOR_BUILD=/usr/bin/ar RANLIB_FOR_BUILD=/usr/bin/ranlib
  export NM=/usr/bin/nm STRIP=/usr/bin/strip LD=/usr/bin/ld
  # The wrappers' -target fixes the platform and its floor for everything
  # compiled for the target. The variable that says the same is set for
  # macOS only: clang takes the iOS one for the platform to build for when
  # nothing else names one, so a program compiled with CC_FOR_BUILD, to run
  # on the Mac, would come out an iOS one.
  unset MACOSX_DEPLOYMENT_TARGET IPHONEOS_DEPLOYMENT_TARGET
  if [ "$system" = Darwin ]; then
    export MACOSX_DEPLOYMENT_TARGET=$floor
  fi
  # Variables the package adds, from dnix.json.
  while IFS= read -r assignment; do
    [ -n "$assignment" ] && export "$assignment"
  done < <(jq -r '.cxx.env // {} | to_entries[] | "\(.key)=\(.value)"' "$settings")

  # The build's own directory is its only temporary one, as in the sandbox.
  (
    cd "$root/src"
    PATH=$root/bin:$PATH TMPDIR=$root bash "$DNIX_BUILD_SCRIPT"
  )

  built=$root/dnix-out/lib$library.dylib
  if [ ! -f "$built" ]; then
    echo "The build left no lib$library.dylib in \$DNIX_OUT; it has: $(ls "$root/dnix-out" | tr '\n' ' ')" >&2
    exit 1
  fi
  # Remapping covers the paths a compiler records, not a string the build
  # makes of a directory itself. Xcode's own location is the third thing
  # that differs from one Mac to the next.
  if grep -a -q -F -e "$work" -e /nix/store/ -e "$DEVELOPER_DIR" "$built"; then
    echo "$built embeds the build directory, a store path, or Xcode's location, which no remap can fix:" >&2
    grep -a -o -E -e "($work|/nix/store/|$DEVELOPER_DIR)[^[:cntrl:]\"' ]*" "$built" | sort | uniq -c | head -n 20 >&2 || true
    exit 1
  fi
  mkdir -p "$out/$target"
  cp "$built" "$out/$target/"
  rm -rf "$root"
done

# Keep earlier single-target builds in the manifest without picking up
# unrelated files or libraries left in a reused output directory.
(
  cd "$out"
  printf './%s/\n' "${configured[@]}" "${targets[@]}" | LC_ALL=C sort -u |
    while IFS= read -r directory; do
      file=${directory}lib$library.dylib
      if [ -f "$file" ]; then shasum -a 256 "$file"; fi
    done > SHA256SUMS.apple
)
echo "Wrote $out/SHA256SUMS.apple"
