#!/usr/bin/env bash
# Builds the fixture as a library with a build of its own is built: by hand,
# with the compilers dnix provides. It reads neither CFLAGS nor LDFLAGS, as
# such a build may not, and asks for debug information, so what keeps the
# library the same on every host has to come from the compilers themselves.
# On the way it runs the commands of builds written for GCC that a compiler
# has to be ready for, so each stays working on every target; see
# doc/reproducibility.md. The Microsoft targets are left to the CMake
# fixture: their compiler's command line is not a GCC one.
set -euo pipefail

source=$PWD/src
include=$PWD/include
library=$DNIX_OUT/$DNIX_LIBRARY_FILE
work=$TMPDIR/fixture
mkdir -p "$work"
cd "$work"

fail() {
  echo "fixture: $1" >&2
  exit 1
}

case "$DNIX_TARGET" in
  *-apple-*) os=apple ;;
  *-windows-*) os=windows ;;
  *-android*) os=android ;;
  *) os=linux ;;
esac
flags=(-O2 -g -I"$work" -I"$include")
case "$os" in
  # What GCC is told to make it define a Windows target's macros.
  windows) flags+=(-mwin32) ;;
  *) flags+=(-fPIC) ;;
esac

# A compiler asked about itself, as Boost's build and libtool ask.
[ -n "$("$CC" -dumpversion)" ] || fail "$CC -dumpversion says nothing"
"$CXX" -print-search-dirs > /dev/null || fail "$CXX -print-search-dirs fails"

# A program for the machine that builds, run to write a header.
"$CC_FOR_BUILD" -o generate "$source/generate.c"
./generate > table.h

# An object named as a GNU compiler names one it is given no name for.
"$CC" "${flags[@]}" -c "$source/helper.c"
[ -f helper.o ] || fail "$CC -c helper.c left no helper.o: $(ls | tr '\n' ' ')"

# Source on standard input, and output on standard output.
printf 'const char *dnix_script_piped_file(void) { return __FILE__; }\n' \
  | "$CC" "${flags[@]}" -x c -c - -o piped.o
"$CC" -E "$source/helper.c" -o - | grep -q dnix_script_helper_add \
  || fail "$CC -E -o - wrote nothing to standard output"

"$AR" rc libhelper.a helper.o piped.o
"$RANLIB" libhelper.a

# A compiler that has lost the flags dnix gives it must not go on.
if env -u DNIX_CC_ARGS "$CC" -c "$source/helper.c" -o unflagged.o 2> /dev/null; then
  fail "$CC compiled without DNIX_CC_ARGS"
fi

"$CXX" "${flags[@]}" -std=c++17 -fvisibility=hidden -fvisibility-inlines-hidden \
  -c "$source/library.cpp" -o library.o
objects=(library.o)
if [ "$os" = windows ]; then
  "$WINDRES" -O coff -o version.o "$source/version.rc"
  objects+=(version.o)
fi

if [ "$os" = apple ]; then
  # Apple's linker has no --exclude-libs. The install name must not be the
  # path the library was written to, and LDFLAGS leaves room to change it.
  # shellcheck disable=SC2086
  "$CXX" -dynamiclib -o "$library" "${objects[@]}" libhelper.a \
    $LDFLAGS "-Wl,-install_name,@rpath/$DNIX_LIBRARY_FILE"
else
  # A configure script tests the compiler with the link's options, which
  # here means compiling and linking a program with this one among them.
  printf 'int main(void) { return 0; }\n' > conftest.c
  "$CC" -Wl,--exclude-libs,ALL conftest.c -o conftest \
    || fail "$CC cannot link a program with --exclude-libs in its flags"
  "$CXX" -shared -o "$library" "${objects[@]}" libhelper.a -Wl,--exclude-libs,ALL
fi

# The scratch directory standard input was compiled in has a random name.
if grep -a -q -F dnix-stdin. "$library"; then
  fail "the library records where standard input was compiled"
fi
case "$os" in
  linux|android)
    exported=$("$NM" -D --defined-only --format=just-symbols "$library" | LC_ALL=C sort | tr '\n' ' ')
    [ "$exported" = "dnix_cxx_script_fixture_describe dnix_cxx_script_fixture_square " ] \
      || fail "the library exports more than its own two functions: $exported" ;;
esac
if [ "$os" = android ] && grep -a -q -F libc++_shared "$library"; then
  fail "the library needs libc++_shared.so beside it"
fi
