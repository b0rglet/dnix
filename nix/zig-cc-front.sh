#!/usr/bin/env bash
# Stands in front of a zig compiler wrapper for the C++ driver, and takes
# the commands a build written for GCC runs that zig's cc does not.
#
#   zig-cc-front.sh <name> <compiler> <zig> <driver> <target> <extension> <format> <nm> -- [arguments...]
#
# <name> is the wrapper's own, for its messages. <compiler> is the
# environment's wrapper, which every compile and link goes on to. <zig> is
# the zig binary and <driver> its `cc` or `c++`. <target> is zig's name for
# the target without the glibc floor. <extension> is what a source file in
# the driver's language ends in (c, cpp). <format> is what the target links,
# elf or pe. <nm> reads the target's objects.
#
# zig's cc compiles files. A command with no file to compile it hands to
# clang as it stands, with zig's own spelling of the target, glibc floor
# and all, and without the target's headers; clang rejects the one and
# cannot do without the other. Build systems run two such commands. One
# only asks the compiler something (-dumpversion, -print-search-dirs), as
# Boost's build and libtool do: it goes to zig without the floor, which
# changes no answer. The other compiles what arrives on standard input, as
# a Makefile that lists a header's macros does: the input is written to a
# file, which zig compiles as any other. cargo's cc crate does neither, so
# the environment's wrappers stay as the Rust driver has them and this
# stands in front.
#
# zig's cc also reads the linker's options itself and refuses the ones it
# does not know, --exclude-libs among them: what a library made of static
# libraries passes so that only its own functions are exported. The option
# is taken off every command, and on the link of a shared library
# `--exclude-libs ALL` is done by other means. For ELF that is a version
# script naming what the objects on the command define and making
# everything else local, which is what the option does: whatever comes from
# an archive, zig's C++ runtime included, is kept out of the dynamic symbol
# table. A DLL whose code marks its exports exports nothing else to begin
# with, so there the option has nothing to do; one that marks none exports
# everything, which no option of zig's undoes, and the link fails saying
# so. So does naming single archives, which a version script cannot
# express. A program exports nothing either way, so a link that makes one,
# a configure test with the option in LDFLAGS, just goes without it.
set -u
name=$1 compiler=$2 zig=$3 driver=$4 target=$5 extension=$6 format=$7 nm=$8
shift 9

scratch=
# Runs a command in this script's place, or, when there is a scratch
# directory to remove afterwards, as its child.
run() {
  if [ -z "$scratch" ]; then exec "$@"; fi
  "$@"
  status=$?
  rm -rf "$scratch"
  exit "$status"
}
fail() {
  echo "$name: $1" >&2
  [ -z "$scratch" ] || rm -rf "$scratch"
  exit 1
}

excluded=()
case " $* " in
  *--exclude-libs*)
    arguments=()
    value=
    for argument in "$@"; do
      case "$argument" in
        -Wl,*)
          IFS=, read -r -a words <<< "${argument#-Wl,}"
          kept=()
          for word in "${words[@]}"; do
            if [ -n "$value" ]; then
              excluded+=("$word")
              value=
              continue
            fi
            case "$word" in
              --exclude-libs) value=1 ;;
              --exclude-libs=*) excluded+=("${word#--exclude-libs=}") ;;
              *) kept+=("$word") ;;
            esac
          done
          if [ "${#kept[@]}" -gt 0 ]; then
            arguments+=("-Wl,$(IFS=,; printf %s "${kept[*]}")")
          fi ;;
        *) arguments+=("$argument") ;;
      esac
    done
    set -- "${arguments[@]}" ;;
esac
if [ "${#excluded[@]}" -gt 0 ]; then
  # What the command names, a response file's contents included.
  inputs=()
  for argument in "$@"; do
    case "$argument" in
      @*)
        if [ -f "${argument#@}" ]; then
          while IFS= read -r word; do inputs+=("$word"); done \
            < <(xargs printf '%s\n' < "${argument#@}")
        fi ;;
      *) inputs+=("$argument") ;;
    esac
  done
  links=1
  shared=
  scripted=
  marked=
  objects=()
  archives=()
  compiled=
  output=
  for input in "${inputs[@]}"; do
    if [ -n "$output" ]; then output=; continue; fi
    case "$input" in
      -o) output=1 ;;
      -shared) shared=1 ;;
      -c|-E|-S|-M|-MM|-fsyntax-only) links= ;;
      -Wl,*--version-script*|-Wl,*--dynamic-list*) scripted=1 ;;
      # A module definition file says what a DLL exports, as marks do.
      *.def) [ ! -f "$input" ] || marked=1 ;;
      *.o|*.obj) [ ! -f "$input" ] || objects+=("$input") ;;
      *.a|*.lib) [ ! -f "$input" ] || archives+=("$input") ;;
      *.c|*.cc|*.cpp|*.cxx|*.c++|*.C|*.m|*.mm|*.s|*.S) [ ! -f "$input" ] || compiled=$input ;;
    esac
  done
  if [ -n "$links" ] && [ -n "$shared" ]; then
    for library in "${excluded[@]}"; do
      [ "$library" = ALL ] || fail "--exclude-libs $library: zig's linker takes no --exclude-libs, and dnix stands in for --exclude-libs ALL only"
    done
    if [ -n "$compiled" ]; then
      fail "--exclude-libs on a command that compiles $compiled and links it: compile it first, so that what it defines can be told from what the libraries do"
    fi
    if [ "$format" = pe ]; then
      if [ -z "$marked" ]; then
        for input in "${objects[@]}" "${archives[@]}"; do
          if grep -a -q -i -e '-export:' -e '/export:' "$input"; then marked=1; break; fi
        done
      fi
      [ -n "$marked" ] || fail "--exclude-libs ALL: nothing linked marks an export (__declspec(dllexport)), so the DLL exports every symbol, the libraries' too"
    elif [ -z "$scripted" ]; then
      # (A version script of the build's own already says what is
      # exported.)
      scratch=$(mktemp -d "${TMPDIR:-/tmp}/dnix-exports.XXXXXX")
      : > "$scratch/defined"
      if [ "${#objects[@]}" -gt 0 ]; then
        "$nm" --defined-only --extern-only --format=just-symbols "${objects[@]}" > "$scratch/defined" \
          || fail "--exclude-libs ALL: llvm-nm could not read the objects to list what they define"
      fi
      {
        echo "{"
        sed -n -e '/:$/d' -e '/^$/d' -e 's/.*/"&";/p' "$scratch/defined" | LC_ALL=C sort -u > "$scratch/names"
        if [ -s "$scratch/names" ]; then
          echo "global:"
          cat "$scratch/names"
        fi
        echo "local: *;"
        echo "};"
      } > "$scratch/exports.map"
      set -- "$@" "-Wl,--version-script,$scratch/exports.map"
    fi
  fi
fi

if [ "$format" = pe ]; then
  # zig names an object it is given no name for the way Microsoft's
  # compiler does, x.obj. A GNU compiler writes x.o, and a configure script
  # that finds the other concludes things about the host that libtool then
  # acts on.
  compiles=
  named=
  source=
  count=0
  for argument in "$@"; do
    case "$argument" in
      -c) compiles=1 ;;
      -o*) named=1 ;;
      -*) ;;
      *.c|*.cc|*.cpp|*.cxx|*.c++|*.C|*.m|*.mm|*.s|*.S|*.i|*.ii)
        source=$argument
        count=$((count + 1)) ;;
    esac
  done
  if [ -n "$compiles" ] && [ -z "$named" ] && [ "$count" = 1 ]; then
    source=${source##*/}
    set -- "$@" -o "${source%.*}.o"
  fi
  # -mwin32 tells GCC to define the macros of a Windows target, which this
  # one has defined already; zig does not know it.
  arguments=()
  for argument in "$@"; do
    [ "$argument" = -mwin32 ] || arguments+=("$argument")
  done
  set -- "${arguments[@]}"
fi

# A lone `-` is standard input, unless it is where the output goes.
piped=
value=
for argument in "$@"; do
  if [ -n "$value" ]; then value=; continue; fi
  case "$argument" in
    -o|-MF) value=1 ;;
    -dumpversion|-dumpfullversion|-dumpmachine|-print-*|--print-*)
      run "$zig" "$driver" -target "$target" "$@" ;;
    -) piped=1 ;;
  esac
done
[ -n "$piped" ] || run "$compiler" "$@"

# The language is the one -x names, or the driver's own.
arguments=()
places=()
language=
value=
for argument in "$@"; do
  if [ -n "$value" ]; then
    value=
    arguments+=("$argument")
    continue
  fi
  if [ -n "$language" ]; then
    language=
    case "$argument" in
      c) extension=c ;;
      c++) extension=cpp ;;
      assembler) extension=s ;;
      assembler-with-cpp) extension=S ;;
      *) arguments+=(-x "$argument") ;;
    esac
    continue
  fi
  case "$argument" in
    -o|-MF) value=1; arguments+=("$argument") ;;
    -x) language=1 ;;
    -xc) extension=c ;;
    -xc++) extension=cpp ;;
    -) places+=("${#arguments[@]}"); arguments+=("$argument") ;;
    *) arguments+=("$argument") ;;
  esac
done
[ -n "$scratch" ] || scratch=$(mktemp -d "${TMPDIR:-/tmp}/dnix-stdin.XXXXXX")
mkdir "$scratch/stdin"
cat > "$scratch/stdin/stdin.$extension"
for place in "${places[@]}"; do
  arguments[place]=$scratch/stdin/stdin.$extension
done
# The scratch directory's name is random. Its remap goes after the build
# directory's, where it is the one that holds (see cc-wrapper.sh), so the
# file is /stdin/stdin.<extension> in anything the compiler records.
DNIX_CC_ARGS=${DNIX_CC_ARGS:-}$'\n'-ffile-prefix-map=$scratch/stdin=/stdin
export DNIX_CC_ARGS
run "$compiler" "${arguments[@]}"
