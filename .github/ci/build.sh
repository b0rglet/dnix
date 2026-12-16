#!/usr/bin/env bash
# Run both passes in the same Nix store, with a separate result per package.
# On Windows this script runs inside WSL on its Linux file system.
set -eo pipefail

scratch=$(mktemp -d)
trap 'rm -rf "$scratch"' EXIT

workspace=$GITHUB_WORKSPACE
if [[ $DNIX_HOST == windows-wsl2 ]]; then
  # shellcheck disable=SC1091
  . /nix/var/nix/profiles/default/etc/profile.d/nix-daemon.sh
  # A copy would carry the Windows checkout's line endings and permissions.
  checkout=$scratch/checkout
  git clone -q "$workspace" "$checkout"
  cd "$checkout"
else
  cd "$workspace"
fi
set -u
repo=$PWD
cd "$DNIX_FLAKE"

# Only source archives for the pinned compilers and Rust target libraries
# go into the cache. Nix computes their store paths from their bytes again.
# Even a wrong archive cannot satisfy a different fixed-output hash.
cache=$RUNNER_TEMP/dnix-inputs
shopt -s nullglob
for archive in "$cache"/*.tar.xz; do
  [[ -f $archive && ! -L $archive ]] || continue
  name=${archive##*/}
  case $name in rustc-*|rust-std-*|cargo-*|zig-*) ;; *) continue ;; esac
  # The overlay appends a query string, which Windows filenames cannot hold.
  if [[ $name == zig-* ]]; then name+='?source=nix-zig-overlay'; fi
  nix store add --mode flat --name "$name" "$archive" >/dev/null ||
    echo "::warning::Could not reuse $name. Nix can fetch it normally."
done

# Evaluate the flake once per pass, even for a package with many targets.
# --rebuild must receive each target, not the 'all' derivation that copies it.
build() {
  local log=$scratch/build.log
  nix build -L "$@" 2>&1 | tee "$log" || {
    echo "::error::$(grep -v '^warning:' "$log" | tail -c 1500 | tr '\n' ' ')"
    exit 1
  }
}

packages=$(jq -ce --arg default "${DNIX_PREFIX:-}" '
  if type != "array" or length == 0 then error("expected a package list") else . end
  | map(.prefix //= $default)
  | if (map(if .prefix == "" then "default" else .prefix end) | unique | length) != length
    then error("duplicate flake prefix") else . end
  | .[] | if .prefix | test("^[a-zA-Z0-9_-]*$") then . else error("invalid flake prefix") end
' <<< "$DNIX_PACKAGES")

while IFS= read -r package; do
  prefix=$(jq -r .prefix <<< "$package")
  echo "::group::Build ${prefix}all on $DNIX_HOST"
  result=$scratch/${prefix}result
  out=$RUNNER_TEMP/dnix-out/${prefix:-default}
  build ".#${prefix}all" --out-link "$result"
  targets=()
  for dir in "$result"/*/; do
    targets+=(".#${prefix}$(basename "$dir")")
  done
  if (( ${#targets[@]} )); then
    build --rebuild --no-link "${targets[@]}"
  fi
  sums=$RUNNER_TEMP/dnix-sums/${prefix:-default}
  mkdir -p "$sums"
  cp "$result/SHA256SUMS" "$sums/"
  # Linux only uploads checksums. Windows also needs the DLLs for loading.
  if [[ $DNIX_HOST == windows-wsl2 || $DNIX_HOST == macos-arm64 ]]; then
    mkdir -p "$out"
    cp -RL "$result/." "$out/"
  fi
  if [[ $DNIX_HOST == macos-arm64 ]]; then
    dir=$(jq -r --arg dir "$DNIX_PACKAGE_DIR" '.dir // $dir' <<< "$package")
    if jq -e 'any(.targets[]; contains("-apple-"))' "$repo/$dir/dnix.json" >/dev/null; then
      # Resolve the shell once. Each invocation creates a fresh workspace.
      # shellcheck disable=SC2016
      nix develop ".#${prefix}apple" --command bash -ec '
        dnix-apple-build "$1"
        dnix-apple-build "$2"
      ' bash "$out" "$scratch/again"
      diff "$out/SHA256SUMS.apple" "$scratch/again/SHA256SUMS.apple"
      cp "$out/SHA256SUMS.apple" "$sums/"
      rm -rf "$scratch/again"
    fi
  fi
  echo "::endgroup::"
done <<< "$packages"

if [[ ${DNIX_CACHE_HIT:-false} != true ]]; then
  mkdir -p "$cache"
  for archive in /nix/store/*-{rustc,rust-std,cargo}-[0-9]*.tar.xz \
                 /nix/store/*-zig-*.tar.xz\?source=nix-zig-overlay; do
    [[ -f $archive ]] || continue
    name=${archive##*/}
    name=${name#*-}
    cp "$archive" "$cache/${name%%\?*}" || echo "::warning::Could not cache $name"
  done
fi
