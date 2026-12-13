# macOS raylib archive

This universal archive (`x86_64` + `arm64`) matches `lib/libraylib.a` from the
official [raylib 6.2 macOS release asset](https://github.com/raysan5/raylib/releases/download/6.2/raylib-6.2_macos.tar.gz)
byte for byte, with no local patches.

Both fixes previously backported or tracked on raylib 6.0 are upstream in 6.2:

- Initial macOS window size synchronization (`cba8f4286d5b42ed5e999ba543ca6ebb22d99572`).
- GLFW 3.5.1 `performKeyEquivalent:` support so Ctrl+Tab, Ctrl+Escape, and
  Cmd+Period reach the window (`raysan5/raylib#6051`).

Follow the [linker-input publication workflow](../../../dependencies/link-inputs/README.md)
to adopt an updated archive in ordinary builds and releases.
