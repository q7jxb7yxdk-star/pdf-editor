# Third-Party Notices

The complete distribution notice is bundled as
`PDF Editor/THIRD_PARTY_NOTICES.txt` and is exposed through **All tools →
About → Acknowledgements**. It contains the following license and notice text.

- PDFium `chromium/8206` at `9469fd74d12d2ed03cbbf600962d95cb032bf7b9`.
- PDFium's compiled dependencies Abseil, Brotli, dragonbox, fast_float,
  HarfBuzz, Highway, ICU, libjpeg-turbo, libyuv, llvm-libc, and zlib.
- Noto Sans CJK Traditional Chinese under SIL Open Font License 1.1.
- Swift ASN.1 1.7.6, Swift Certificates 1.22.0, and Swift Crypto 5.2.0,
  including their upstream notices and the BoringSSL license.

The generated app resource is 168,596 bytes and has SHA-256
`7f31e6472d5292ab6794eb031b958e337363aeec903edb4e3aa2aa711bbdd911`.

## PDFium generation record

The PDFium portion was generated from the patched source tree using Chromium
`tools/licenses/licenses.py` at `fc23766f31fa155d6acabf7623e3460b780eb78f`.
That Chromium revision pins the same PDFium commit. The checks used
`depot_tools` at `d0eecf0083822e749af55b64cdb0cd18e4c85520` and the exact
GN versions and shipping arguments recorded in
`Packages/PDFiumBridge/Vendor/Fork/README.md`.

The generator inspected `//:pdfium` for macOS arm64/x86_64, iOS device arm64,
iOS Simulator arm64/x86_64, and Mac Catalyst arm64/x86_64. All seven graphs
passed `scan --enable-warnings` and produced the same 13 notice sections,
including two source license files for dragonbox. The unadapted SHA-256 was
`559544beafaeddfce25d97bdb35f9e9b94e43726bfb21b73b97bfd294d478699`. The bundled
text uses `PDFium` for the root heading.

| Patch | SHA-256 |
| --- | --- |
| `shared_library.patch` | `0fbc6207a5c9da8528914418598a494a3ed358ccb8ee91c8b3f8c1f95ab84057` |
| `public_headers.patch` | `50dfb2a601087ad923ab843fcaaaceef64f41fcfa2a9c2706bd4354752db46a8` |
| `ios/pdfium.patch` | `3ebee9dbdfc134c844c60ea600343c5ecd60ab8b3f2cdb16641fc2713255ee00` |
| `mac/build.patch` | `10293bdd32b9f989e2eaa8eea91647e2121dc6baad814dd524e8ffe2bbdbf5e2` |
| `pdfium-clang-rt-pinned.patch` | `1938936eede444b5ff91c895c3eed82750633b24d1f7a488830e5183536fc002` |
| `pdfium-form-xobject-cow.patch` | `04fb777c18d5793eafc280dcbf8a51177d6addfec1f1a40b0a4a16a14f029ffa` |
| `pdfium-phase3-object-editing.patch` | `e2bb0f76aab93521a506202752a4271c9391f0585ec33831eee677536d67ed63` |
| `pdfium-page-content-preservation.patch` | `0eb0a7521fafa61315efe9646e1c3eb6e83a72fd8a529f71826c08febaab35f1` |

The pinned clang runtime patch matches the upstream patch with one blank
context line normalized. The three PDFium source patches apply unchanged.

## Other exact inputs

- Noto license source in `PDF Editor/NotoSansTC-LICENSE.txt`.
- Swift package revisions in
  `PDF Editor.xcodeproj/project.xcworkspace/xcshareddata/swiftpm/Package.resolved`.
- Swift package texts from each pinned checkout's root `NOTICE.txt` and
  `LICENSE.txt`.
- BoringSSL `LICENSE` from `0226f30467f540a3f62ef48d453f93927da199b6`, the
  revision recorded in Swift Crypto's `Sources/CCryptoBoringSSL/hash.txt`.

This notice file documents third-party terms. It does not grant a license for
the PDF Editor application source itself; no project-wide source license is
declared.
