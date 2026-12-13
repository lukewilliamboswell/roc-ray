# macOS raylib archive

This universal archive is raylib 6.0 with two upstream fixes backported:

- The [initial macOS window size fix](https://github.com/raysan5/raylib/commit/cba8f4286d5b42ed5e999ba543ca6ebb22d99572),
  applied as `initial-window-size.patch`. The fix records the logical size
  from GLFW after AppKit has sized the window and before raylib calculates
  its initial render dimensions.
- GLFW's [key equivalents fix](https://github.com/glfw/glfw/commit/567b1ec2442d59525e24c19e8d413df6baf02496)
  for [glfw/glfw#2278](https://github.com/glfw/glfw/issues/2278), applied as
  `key-equivalents.patch`. AppKit consumes Control+Tab, Control+Escape and
  Command+Period as key equivalents before they reach `keyDown:`, so GLFW
  never reported them. The fix claims those three chords in
  `performKeyEquivalent:` and passes every other key equivalent on. raylib
  6.0's copy of GLFW names the Cocoa key translation `translateKeyCocoa`, so
  the patch calls it by that name; otherwise it is the upstream change.

Only `rcore.o` and `rglfw.o` are rebuilt in each architecture slice. The
other objects come from `lib/libraylib.a` in the upstream
[raylib 6.0 macOS archive](https://github.com/raysan5/raylib/releases/download/6.0/raylib-6.0_macos.tar.gz).
The unpatched `libraylib.a` has SHA-256
`0f1b656b22083ec666ae5401b1610025f8f0830f64e0ae6bd406e19fb48e838d`.

Extract a fresh [raylib 6.0 source archive](https://codeload.github.com/raysan5/raylib/tar.gz/refs/tags/6.0)
(SHA-256 `2b3ee1e2120c7a0796b33062c7e9a694dd8a8caa56a96319ac8c8ecf54a90d0b`).
Set `raylib_source` and `base_archive` to the absolute paths of the extracted
source tree and the unpatched static archive. Run these commands from
this directory with Xcode or the Command Line Tools selected. The committed
objects were compiled with Apple clang 17.0.0 (clang-1700.6.4.2) and macOS
SDK 26.2: `rcore.o` from Xcode 26.3 and `rglfw.o` from the Command Line
Tools 26.3, which ship the same compiler and SDK.
The target versions match upstream's macOS 6.0 build.

```sh
git -C "$raylib_source" apply "$PWD/initial-window-size.patch"
git -C "$raylib_source" apply "$PWD/key-equivalents.patch"
slice_dir=$(mktemp -d /tmp/raylib-slices.XXXXXX)
for target in x86_64-apple-macos10.12 arm64-apple-macos11; do
    arch=${target%%-*}
    mkdir "$slice_dir/$arch"
    xcrun lipo "$base_archive" -thin "$arch" -output "$slice_dir/$arch/libraylib.a"
    make -C "$raylib_source/src" -B rcore.o rglfw.o PLATFORM=PLATFORM_DESKTOP RAYLIB_LIBTYPE=STATIC \
        CUSTOM_CFLAGS="-target $target -DGL_SILENCE_DEPRECATION"
    cp "$raylib_source/src/rcore.o" "$raylib_source/src/rglfw.o" "$slice_dir/$arch/"
    (cd "$slice_dir/$arch" && ZERO_AR_DATE=1 xcrun ar -r libraylib.a rcore.o rglfw.o)
done
xcrun lipo -create "$slice_dir/x86_64/libraylib.a" "$slice_dir/arm64/libraylib.a" \
    -output libraylib.a
```

`ar` writes the user and group IDs of each object it adds into the archive.
A new file under `/tmp` takes group 0, so the slices are assembled there.
The committed archive was built this way as user 501, the first account on
a Mac, and has SHA-256
`66f8941d114e742bd4179ac8db739fe7f441fdde4688cff3b4f59974da668528`.

Follow the [linker-input publication workflow](../../../dependencies/link-inputs/README.md)
to adopt the rebuilt archive in ordinary builds and releases.
