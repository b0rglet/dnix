# Workflow

## The one rule

`dnix.lock` is a source file. Commit the expected hashes with the native
code. CI checks the hashes before publishing a release and never commits
changes to the lock.

## Changing native code

1. Change the native code, `dnix.json`, or `flake.lock`. Adding or removing
   a target is the same: edit `targets`.
2. Run `dart tool/update_lock.dart`. It builds every target, writes
   `dnix.lock`, and prints the new release name. On a Mac with Nix and the
   pinned Xcode this takes a few minutes once the toolchains are cached;
   the first run downloads a few gigabytes. Without a Mac, push the change:
   CI fails and prints the lock the source builds to, in the job summary.
   Paste it into `dnix.lock` once every host job is green; the check does
   not run while a host is missing.
3. Commit the lock with the change and open the pull request.

## How CI verifies native builds

The reusable workflow builds the library on Linux x86_64, Linux aarch64,
macOS with the pinned Xcode, and Linux inside WSL2 on Windows. Each
host builds each sandboxed target twice and Nix compares the outputs.
The macOS host also builds each Apple target in two fresh workspaces and
compares the hashes. Each host uploads checksums. The check
job requires every expected target on each host before comparing the hashes
with the committed `dnix.lock`. Missing or conflicting results fail the run
without suggesting a partial lock.

On WSL2 both passes run one local Nix build at a time. This avoids keeping
several temporary vendor copies and Cargo build trees on disk at once.
Cargo can still compile crates in parallel. For a stalled or interrupted
build, compare the Windows volumes (`/mnt/c` and the runner temp drive)
with `/nix` in the periodic resource samples. Free space inside the WSL
virtual disk does not guarantee space on the host. An increase in `oom_kill`
indicates a guest kernel OOM kill; exit 139 alone does not.

If a Mac job has no steps and GitHub reports that a hosted runner did not
acquire it, the build never started. Increasing `timeout-minutes` won't
help. Retry just that job and its dependents when capacity returns. Keep
`xcode-27` for Xcode 27.0: `macos-26` does not include that toolchain.

The workflow uses the repository's GitHub Actions cache for Rust, Cargo,
Rust standard library and Zig downloads. Nix computes the store path from
the contents of each restored archive. A cache miss falls back to the normal
Nix downloads. The cache excludes SDKs, build outputs and release assets.
No extra account or cache credentials are needed.

What that proves: Linux and Windows libraries are identical across three
Nix systems (the WSL2 host runs the same x86_64 Linux derivations as the
first), Android across two (aarch64 Linux has no NDK), and Apple libraries
across two builds on one Mac. Apple bytes are proven across Macs only when
the lock was written on a different Mac than CI's, or when someone runs
`verify_release` elsewhere. The Windows host also loads every x64 Windows
library the package lists, which runs its initialisation and resolves its
imports against Windows' own DLLs; nothing loads the arm64 ones, which an
x64 host cannot.

On a push to the default branch, if the lock names a release that does not
exist yet, a final job creates the GitHub release and tag `native-<release>`
on that commit. Only macOS builds every target, so it supplies the release
files. The job hashes each file again and checks it against the agreed lock
before publishing. Pull requests and manual runs upload checksums only.
To retry a release, rerun the push workflow on the default branch.

## Calling the workflow from a package

```yaml
on:
  push:
    branches: [main]   # your default branch
  pull_request:
permissions:
  contents: write
concurrency:
  group: native-${{ github.ref }}
  cancel-in-progress: ${{ github.ref != format('refs/heads/{0}', github.event.repository.default_branch) }}
jobs:
  native:
    uses: cypherstack/dnix/.github/workflows/native.yml@<commit>
    with:
      macos-runner: xcode-27   # the default
```

Use the full SHA of the commit that supplied your dnix release for
`<commit>`. For a release published from a merged pull request, follow
the merge event on GitHub to the commit on `main`. Check that its SHA
matches `nodes.dnix.locked.rev` in `flake.lock`. The check job runs
dnix's lock tools from that revision. Pinning the SHA also limits which
workflow code can run with your repository's write token.

Never cancel runs on the default branch: a release is created as a draft
and published last, and a cancelled publish would leave a draft behind that
is not downloadable. The workflow removes such a draft on its next run.

Inputs: `macos-runner` (the runner label; it decides which Xcode is
installed, so it goes with `toolchains.xcode`), `package-dir` (where
`dnix.json` lives, default `.`), `flake-dir` (default: the package dir; the
hook always uses the package dir, so keep the flake there unless only CI
builds), `attr-prefix` (for flakes that expose a package under a prefix),
`artifact-suffix` (give every call a distinct one when a run calls the
workflow more than once), `dart-sdk`. Reserve the artifact names `sums-*`
and `libraries<artifact-suffix>` for the workflow.

When several packages share a flake, set `flake-dir` and pass `packages`
as a JSON array. Give each package its repository-relative directory and
a unique flake attribute prefix. For example, dnix uses these inputs
to build its four fixtures in one Nix installation per host.

```yaml
with:
  flake-dir: .
  packages: |
    [
      {"dir":"fixtures/rust", "prefix":"fixture-"},
      {"dir":"fixtures/host-library", "prefix":"host-library-"},
      {"dir":"fixtures/cxx", "prefix":"cxx-"},
      {"dir":"fixtures/cxx-script", "prefix":"cxx-script-"}
    ]
```

In dnix itself, `test-wsl: true` also runs the Windows Dart tests on that
same WSL2 host. CI tests both supported ends of the `code_assets` range
before starting native work. Changes confined to `README.md`, `CHANGELOG.md`
and `doc/` run the Dart checks alone. A manual run exercises all hosts.

Old releases stay. A published pub version keeps downloading the release its
lock names, so never delete a `native-*` release.

## Testing the package before its first release

Until the first lock reaches the default branch there is no release to
download, so the package's own tests must build from source. Decide the
mode in the test workflow by asking GitHub whether the release exists:

```sh
repository=$(jq -r .repository dnix.json | sed 's/\.git$//; s#/$##')
tag=native-$(jq -r .release dnix.lock)
if curl -fsSLI -o /dev/null "$repository/releases/tag/$tag"; then
  echo prebuilt > .dnix-build
else
  echo source > .dnix-build
fi
```

Windows runners without WSL2 and Nix can only use `prebuilt`, so skip the
tests there until the release exists. Configured runners can use `source`
through the native Windows hook's WSL handoff.

## Before publishing to pub.dev

The lock in the published package must name a release that exists, or
prebuilt mode fails for every user. Publish from the default branch after the
release workflow has run for the commit.

Users who choose `source` or `dev` mode build from the pub copy of the
package, so `dnix.json`, `dnix.lock`, `flake.nix`, `flake.lock`, and the
whole Rust workspace with its `Cargo.lock`, or the `cxx.source` directory,
must be in the archive. Do not `.pubignore` the native source.

pub leaves out every file and directory whose name starts with a dot, so
the pub copy has no `.cargo/config.toml` even when the checkout does. A
build must not depend on one: a library that build scripts link belongs in
`rust.hostLibraries`, not in a `.cargo` link override.

pub refuses packages with git dependencies, so a published package depends
on dnix from pub.dev. Keep `flake.lock` and the workflow's `uses:` at the
dnix commit that version was published from. The libraries themselves are
never in the pub archive: the hook downloads them from the release, or from
the app's mirror, and checks them against the lock.

## Checking a release yourself

```
dart tool/verify_release.dart linux    # or android, windows, macos, ios, or a triple
```

Rebuilds that platform with Nix and compares each library with the lock.
The Apple targets use the Xcode bundle under `/Applications` that reports
the pinned version, whatever `xcode-select` points at. On Windows the tool
invokes Nix in the default WSL2 distribution for non-Apple targets.

## Bumping dnix, Rust, or nixpkgs

The bytes depend on dnix's toolchain pins in `nix/defaults.nix`, on the
nixpkgs and overlay revisions in the package's `flake.lock`, and on
`dnix.json`: `toolchains.rust`, `toolchains.xcode`, the floors, and the
`name`, `rust.workspace`, and `library` that set embedded paths and file
names. Any of them changing means a new lock and a new release, even with
unchanged source. When the `xcode-27` runner image moves to a newer Xcode,
the macOS job fails until `toolchains.xcode` is bumped the same way.

The consumer's `flake.lock` has one direct input, `dnix`; nixpkgs and the
overlays are nested under it, so they are addressed as `dnix/<input>`:

- **dnix**: Update the hosted dependency in `pubspec.yaml` and run
  `dart pub get`. Set the release commit SHA in both `inputs.dnix.url` in
  `flake.nix` and the workflow's `uses:`. Run `nix flake lock` to record
  that revision and its nested inputs in `flake.lock`.
- **Rust**: change `toolchains.rust`. The version must exist in the
  rust-overlay revision `flake.lock` pins; `nix flake update
  dnix/rust-overlay` brings newer ones. The Nix build ignores
  `rust-toolchain.toml`.
- **nixpkgs**: `nix flake update dnix/nixpkgs`, on purpose, since lld, the
  Android NDK packaging, and cargo-zigbuild come from it.

Then `dart tool/update_lock.dart` and commit the lock with the bump.
