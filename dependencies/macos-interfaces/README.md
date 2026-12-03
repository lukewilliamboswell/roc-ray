# Generated macOS linker interfaces

RocRay generates the minimal text-based linker interfaces needed to connect its
compiled host and native libraries to libraries supplied by macOS. The generated
`.tbd` files are our own output. They are produced from the reviewed
[`interfaces.json`](interfaces.json)
catalog and [`PROVENANCE.md`](PROVENANCE.md), not extracted from macOS or Xcode.

## Generation inputs

The generator reads the committed catalog and provenance statement. It reads no
Apple SDK headers, TBDs, framework binaries, dylibs, object files, symbol tables,
generated SDK metadata, or other installed macOS software. None of those
materials supplies symbols, library ownership, install names, reexports, or
availability information to the catalog.

Permitted evidence is deliberately separated:

- Apple's publicly available developer documentation may establish the exact
  spelling and public declaration of an interface.
- Identified public open-source source code may establish runtime ABI or library
  ownership when its repository, revision, file, and declaration are recorded.
- Community-maintained FFI bindings and raylib/GLFW source may explain why the host
  references an interface, but do not by themselves prove which system library
  owns it.
- The project-built macOS archives may be inspected only to inventory their unresolved
  references. It does not establish library ownership, reachability after dead
  stripping, public API status, weak-link behavior, or inclusion in the catalog.

Installed macOS tools may execute the final link and application for validation.
That validation tests our independently generated interfaces against the runtime
provided by the operating system; it does not derive or amend the interfaces
from installed Apple software.

## Reviewed catalog and generation

Every selected symbol record identifies its owning interface and evidence. Every
library record identifies its install path and supporting public or open-source
evidence. Ownership is reviewed symbol by symbol. Prefix matching,
framework-name guessing, and archive-wide collection do not establish ownership.
Dependency call sites are requirement context only. A catalog entry must also
carry an authoritative declaration or ABI source from public Apple documentation,
Apple OSS, or a pinned public compiler/runtime implementation. Catalog validation
rejects raylib or community bindings as the sole evidence for an interface.

`blueprint run audit-macos-archives` inventories unresolved references in the
project-built host, raylib, GIF, VP8, and SQLite archives. The final link can
discard archive members, and the inventory can miss dynamically looked-up
Objective-C names. Audit output is evidence for what needs investigation, never an
automatic input to `interfaces.json`.
The validation workflow additionally checks that every reference in each
architecture's conservative archive inventory is classified as a reviewed system
interface, one of the six explicit Roc application callbacks, or a compiler
selector stub resolved through the reviewed `_objc_msgSend` interface. Selector
stub spellings are not copied into the generated system interfaces.

`blueprint run build-macos-interfaces` writes TAPI v4 YAML from the reviewed
catalog offline, without reading an SDK or installed system interfaces. Its
manifest binds the catalog, generator, provenance, target, and generated-file
hashes. Pass `--output DIRECTORY` after `--` to package the release archive.
Pass `--tree DIRECTORY` to write a fresh sysroot for local builds. The
interface release archive's identity covers those generated files and their
inputs.

The TAPI text format is openly implemented by
[LLVM's TextAPI reader and writer](https://www.llvm.org/docs/doxygen/TextStub_8cpp_source.html).
The generated files contain only targets, install names, required reexports,
and selected symbol names needed for linking. macOS supplies all
implementations at runtime.

## Reviewing a catalog change

1. Build RocRay's macOS archives solely from RocRay and its reviewed open-source inputs.
2. Inventory unresolved references with `blueprint run audit-macos-archives --`.
   Pass `--llvm-nm "$(xcrun --find llvm-nm)"` and the five archive paths in
   host, raylib, GIF, VP8, and SQLite order. The audit records the reader version.
3. Compare the inventory with the catalog. For each proposed addition, establish
   its exact declaration and owning library from permitted public or open-source
   evidence. Record precise URLs and pinned revisions.
4. Review the change to `interfaces.json` manually. Catalog entries do not come
   from symbol prefixes, linker diagnostics, installed SDK contents, or
   the audit inventory.
5. Generate candidate interfaces offline and run
   `blueprint run test-macos-interfaces` and `blueprint run test-macos-archive-audit`.
6. Final-link every maintained RocRay application with the selected host and
   candidate interfaces, then run the headless suite on both supported macOS
   architectures. Graphical validation remains a real-Mac check because hosted
   macOS runners do not provide a usable OpenGL pixel format.

A missing symbol requires gathering and reviewing evidence rather than copying
the system stub or bulk-adding archive references. An unexplained symbol remains
unselected until ownership evidence is available.

## Release and consumer admission

The macOS interfaces are an independently versioned external dependency. Their
producer builds the deterministic archive from committed reviewed inputs, tests
it against a compatible host, records validation identities, creates a signed
build-provenance attestation, and publishes a content-addressed release whose
tag and asset names producer policy never reuses. Host validation does not turn
the host archive into a generator input.

Consumers admit the exact release recorded in the dependency lock and verify its
repository, signer workflow, source revision, size, digest, manifest, and target.
The final platform bundle validates the same bytes through native final links,
semantic specifications, and runtime smoke tests before publishing them without
rebuilding.
