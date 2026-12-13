# Platform linker inputs

Every file named in the `targets` blocks of `platform/main.roc` and
`platform/main-wayland.roc` is a linker input, except the host archive
(`libhost.a`/`host.lib`) and the Roc app. That means raylib, msf_gif, libvpx,
SQLite, the Linux CRT objects and link stubs, and the Windows import libraries.
They change far less often than the host, so they are released on their own,
and `link-inputs.lock.json` selects exact bytes for them.

## Why production and consumption are separate

- **Cost.** An ordinary build, CI job, nightly check, or release compiles only
  the host. It restores the locked archives from a cache, or downloads them on
  a miss, and never rebuilds libvpx, SQLite, or the stubs for every target.
- **Reviewable identity.** The lock names one immutable, content-addressed
  release and each archive's SHA-256 and size. A lock change shows exactly
  which linker bytes changed. The cache is transport only: every use rehashes
  the archive against the lock, a cache hit included.
- **Authority.** The producer workflow can run PR code, so it has no
  permission to publish. The publisher has release and branch-write
  permission, so it runs only the pinned roc-automation controller from `main`
  and never executes PR code.
- **No silent substitution.** A missing, stale, or mismatched input fails the
  build with a pointer to this page. It never falls back to a local rebuild,
  which would link unreviewed bytes that depend on the runner.

## Profiles

| Profile | Installs into | Serves |
| --- | --- | --- |
| `x64mac` | `targets/x64mac/` | `platform/main.roc` |
| `arm64mac` | `targets/arm64mac/` | `platform/main.roc` |
| `x64v1glibc-x11` | `targets/x64v1glibc/` | `platform/main.roc` |
| `x64v1glibc-wayland` | `targets/x64v1glibc/` | `platform/main-wayland.roc` |
| `x64win` | `targets/x64win/` | `platform/main.roc` (COFF, `host.lib` contract) |

X11 and Wayland share Roc's `x64v1glibc` target but not their bytes. Each has
its own archive, and each archive's manifest names its profile. The consumer
rejects an archive installed under the wrong profile, and it refuses to
install both profiles into one tree.

Each archive's inventory is derived from the platform header, so it must match
that header's `targets` list exactly, plus the libvpx licence notices.
Undeclared or missing files, links, special files, duplicate or escaping paths,
and wrong profile manifests are rejected before anything is copied into place.

The macOS SDK interfaces (`macos-sysroot`) are a separate dependency with a
separate lock, `dependencies.lock.json`. See `dependencies/macos-interfaces/`.

## Consuming (everyone)

`zig build` installs the locked default-profile inputs and builds the host
from the checkout. The install step runs
`roc-stable scripts/install_link_inputs.roc install-checkout` on each native
host. `blueprint run bundle-platform-roc` installs the locked profiles into a
fresh staging directory. The Wayland package uses its own profile.

Archives are cached under `.cache/roc-ray/link-inputs` in the user's home
directory. Set `ROC_RAY_LINK_INPUT_CACHE` to use a different directory. CI keys
its cache by the digest of `link-inputs.lock.json`. Before assembling the release
bundles, CI runs the Blueprint `verify-link-input-attestations` task with the
checkout, lock, and cache paths. The task checks GitHub build provenance for
the manifest and every profile archive against the source commit, ref, and
producer workflow in the lock.

## Vendored binary provenance

### raylib 6.0

The Linux X11 and Windows static libraries match the official raylib 6.0
release assets byte for byte. The macOS archive uses that release as a base
and replaces `rcore.o` and `rglfw.o` in both slices with source builds of the
window-size and key-equivalents backports.
Every other object matches the upstream base. Rebuilding the four objects
and reassembling the slices with the documented toolchain reproduces
the checked-in archive byte for byte.
[raylib 6.0 release](https://github.com/raysan5/raylib/releases/tag/6.0) ·
[macOS patch and build commands](../../vendor/raylib/macos/README.md)

The upstream license is zlib/libpng. Linux, macOS, and Windows ship the same
license terms. The repository's copy includes a raylib attribution header.
[License notice](../../vendor/raylib/LICENSE)

| Checked-in archive under `vendor/raylib/` | SHA-256 |
| --- | --- |
| `linux-x64/libraylib.a` | `1199fb5be52a663c099ed42eae5eabba83754ca9a8d7f82e1514ae4d6623874b` |
| `macos/libraylib.a` (patched) | `66f8941d114e742bd4179ac8db739fe7f441fdde4688cff3b4f59974da668528` |
| `windows-x64/raylib.lib` (MSVC static) | `e979fda995ea6b4ac0162156c6bc5d44c1ef6d995941f648a4f05ee19f3e00cb` |

| Upstream release asset | Asset SHA-256 |
| --- | --- |
| [`raylib-6.0_linux_amd64.tar.gz`](https://github.com/raysan5/raylib/releases/download/6.0/raylib-6.0_linux_amd64.tar.gz) | `b64ba618a19e7da9e9c0e09bb398ecfd477a77d2d7231901bafc8739d27c08d2` |
| [`raylib-6.0_macos.tar.gz`](https://github.com/raysan5/raylib/releases/download/6.0/raylib-6.0_macos.tar.gz) | `6ae5947fbd36aee4c280e3a2b3e1893316c433e292bda6e94e0f2b037498ad70` |
| [`raylib-6.0_win64_msvc16.zip`](https://github.com/raysan5/raylib/releases/download/6.0/raylib-6.0_win64_msvc16.zip) | `c93c7dc74576e00e3ee57fa2bd5fd109fbfc5aca87e12046dd7ec2c2268b3f78` |

The unpatched macOS `lib/libraylib.a` inside the release asset has SHA-256
`0f1b656b22083ec666ae5401b1610025f8f0830f64e0ae6bd406e19fb48e838d`.

### Linux glibc startup objects

The three x86-64 startup objects under `platform/targets/x64v1glibc/`
match the files under `usr/lib/x86_64-linux-gnu/` in Ubuntu 24.04 (Noble)
`libc6-dev_2.39-0ubuntu8.6_amd64.deb` byte for byte. The package's SHA-256
from the 2025-11-08 snapshot is
`a595353fc0dfb52872e5a61b09513ca928ea5be74b888883fda9696b7549f3ab`.
[Ubuntu binary package](https://snapshot.ubuntu.com/ubuntu/20251108T231340Z/pool/main/g/glibc/libc6-dev_2.39-0ubuntu8.6_amd64.deb) ·
[Ubuntu package index](https://snapshot.ubuntu.com/ubuntu/20251108T231340Z/dists/noble-updates/main/binary-amd64/Packages.xz)

| Startup object | SHA-256 |
| --- | --- |
| `Scrt1.o` | `9438d15c4bac893a0e3aad2c2c86ccbceb59d5872bd07101949f237ee1c92a8b` |
| `crti.o` | `077ccb6c68db1794da3ee262c4a16a3c6f8e902845dd0829110ad4b7065e5aa3` |
| `crtn.o` | `a2266079f95b84ccc2162ebbf279bcd78858a748aa1882e0bdb912316c76a58f` |

The same Git blobs appear in Roc's Linux test platform and the Zig platform
template. RocRay tracked them in `277823cb`, immediately after the Zig
template migration, and renamed the target directory in `1fdd71b7`.
[Roc commit](https://github.com/roc-lang/roc/commit/c98499358f663939bab5a4ebe0f6fbf1fc5a6014) ·
[Zig platform template commit](https://github.com/lukewilliamboswell/roc-platform-template-zig/commit/ba12ee3b901d9c8a6e825f3d36d3e08b1d4ba0e4)

The upstream x86-64 startup assembly is LGPL-2.1-or-later with a special
exception for linking the compiled code into other programs. The exception
covers the resulting programs, and the source headers specify LGPL terms for
redistribution of standalone objects. The exact glibc source and Ubuntu
patches are available from the source package.
[Ubuntu glibc source package](https://launchpad.net/ubuntu/+source/glibc/2.39-0ubuntu8.6) ·
[glibc startup source](https://github.com/bminor/glibc/tree/glibc-2.39/sysdeps/x86_64) ·
[LGPL text in glibc 2.39](https://github.com/bminor/glibc/blob/glibc-2.39/COPYING.LIB)

## Changing a linker input (maintainers)

The legacy lock uses the Python producer's committed Git tree fingerprint.
Its inputs include the Zig recipes, four vendored input trees, Linux startup
objects and stubs, Windows definitions, Python composer and producer workflow.

The Roc producer uses the inventory in
[`producer-sources-v2.txt`](producer-sources-v2.txt), selected by a committed
`dependencies/link-inputs/fingerprint-v2` marker. The inventory includes the
marker, profile headers, composer and installer modules, toolchain inputs and
producer workflow. The digest covers the marker line without its newline,
one zero byte, and the exact recursive Git tree records of the selected
paths. Each path must be tracked and resolve to regular Git blobs. The check
refuses uncommitted edits to the selected sources. Ordinary builds reject a
stale lock until the newly attested release is adopted.

Build candidates on x86_64 Linux. The Wayland recipe downloads Raylib 6.0 at
its pinned source commit, checks the source archive's SHA-256, and compiles
the static library with bundled GLFW in Wayland mode. On Ubuntu 24.04,
install `build-essential`, `cmake`, `curl`, `pkg-config`, `libegl1-mesa-dev`,
`libgl1-mesa-dev`, `libwayland-dev`, `libxkbcommon-dev`, and
`wayland-protocols` alongside Zig, Blueprint and Python. Ordinary builds use the locked
release and need no Wayland build tools.

1. Make the change on a branch of this repository, not a fork, and open a PR.
   Iterate locally with the producer commands:

   ```bash
   blueprint run build-link-inputs            # every profile into zig-out/link-inputs/
   zig build libvpx-parity                    # SIMD kernels against their C references
   blueprint run compose-link-input-release -- --output /tmp/candidate
   blueprint run install-link-input-candidate -- . /tmp/candidate platform --targets-only
   ```

   The candidate step refuses uncommitted producer inputs.
2. `link-inputs.yml` runs on the PR. It builds every profile twice from clean
   state, requires identical bytes, and links and runs the examples against
   the exact candidate on every supported OS.
3. From `main`, run **Publish PR linker inputs** (`publish-link-inputs.yml`)
   with the PR number. It dispatches the producer at the PR's exact head with
   attestation enabled, admits the candidate, publishes the immutable release
   `link-inputs-sha256-<manifest digest>`, and pushes one signed commit that
   changes only `link-inputs.lock.json`. The release is never marked as the
   repository's latest, which stays a RocRay platform release. If a publish
   fails after its producer run succeeded, pass that run's id as
   `producer-run` to publish from it instead of producing again; it must be
   an attested run for the PR's current head.
4. Review the lock commit as a dependency change. Check the source SHA and ref,
   the producer run, the attestations, target coverage, and that routine CI on
   the new head consumed the release without rebuilding it.
5. Merge with a merge commit, so the attested producer commit and the signed
   lock commit stay in history. Never rebuild, retag, or replace the release.

Keep the Linux glibc baseline in mind. The vendored Linux raylib references
glibc 2.38's `__isoc23_*` aliases; the host defines them
(`src/isoc23_shims.s`), so apps run on older glibc only because they resolve
inside the app. `scripts/all_tests.py` fails if a built example leaves one for
the dynamic linker. A release must not claim broader compatibility than it has
been shown to have. Every archive an app links must also run at the
`x64v1glibc` CPU level, baseline x86-64 with SSE2 and nothing newer, unless a
code path is dispatched on a runtime CPU check.
