# PDFium binary provenance

- PDFium branch: `chromium/8206`
- PDFium revision: `9469fd74d12d2ed03cbbf600962d95cb032bf7b9`
- Full build date: 2026-12-14
- Build tooling: Xcode 27.2 (27B52) with the macOS, iOS, and iOS Simulator
  27.2 SDKs, `depot_tools` revision
  `d0eecf0083822e749af55b64cdb0cd18e4c85520`, and
  `bblanchon/pdfium-binaries` revision
  `eef255536b8752cbf8f71ea48e038a9e6d9e36f7`
- Pinned build patch: `Fork/pdfium-clang-rt-pinned.patch`
- Local PDFium source patches, in application order:
  `Fork/pdfium-form-xobject-cow.patch`,
  `Fork/pdfium-phase3-object-editing.patch`,
  `Fork/pdfium-page-content-preservation.patch`
- Reproduction notes: `Fork/README.md`
- Upstream engine: <https://pdfium.googlesource.com/pdfium/>

Framework binary SHA-256 values after universal-slice assembly and signing:

- iOS device: `cdb29799da6e7da3a174eca93e399c82fe38095d54fcc58513552eaa8c10b011`
- iOS Simulator: `f0c819750419c46527dfc4f74ee1adb2b131acb14941b5b985f441bebe323c30`
- Mac Catalyst: `5ba415e079b69bd8784a08dc93c7f5169ecf4de768567eec9382667349d07b6b`
- macOS: `2c85c7b5ef1958c505dba0835aaba4b2080fc44514b9a901934e6725391cdba8`

Each framework slice uses the three-component bundle build version
`161.0.8206` and includes a `PrivacyInfo.xcprivacy` file declaring no tracking
or data collection. The manifest records the bundled library's file-metadata
API category for app-container and user-selected files. All four frameworks
were locally ad-hoc signed and verified with `codesign --verify --strict`.

The iOS device build uses full DWARF information. The macOS universal build
uses line-table debug information. Both XCFramework entries include
`DebugSymbolsPath = dSYMs`, and every architecture's UUID matches its
bundled `PDFium.framework.dSYM`. DWARF file SHA-256 values:

- iOS device: `9b2593df16b98b223fa7b465120e7a690fe0f6cedfa0aeeb367574157b749fab`
- macOS: `c145ffb2b8ce5ee0504c59d038eec49ccd896aeb83cb0ca04ce7324668030086`

PDFium's top-level BSD-style license and the generated notices for the
eleven compiled dependencies in the shipping `//:pdfium` graph are included
in `PDF Editor/THIRD_PARTY_NOTICES.txt`. Generation inputs, tool revision,
cross-slice comparison, adaptations, and output hash are recorded in the root
`THIRD_PARTY_NOTICES.md`. Updating this fork requires regenerated notices plus
checksum, exported-symbol, platform, build, and corpus verification.
