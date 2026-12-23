# PDFium object-editing fork

This XCFramework is built from PDFium `chromium/8206` at revision
`9469fd74d12d2ed03cbbf600962d95cb032bf7b9` (2026-12-04). The local patches
add copy-on-write Form XObject streams, isolated Image XObject replacement,
persistent drawing-order changes for pages and Forms, non-pattern color-space
conversion, Shading regeneration, and Pattern paint regeneration. Colored and
uncolored tiling patterns plus shading patterns retain their original resource
objects; uncolored operands are normalized through a Pattern/DeviceRGB color
space. The C bridge clones every Form ancestor before changing a descendant, so
separately placed references to a shared Form remain isolated.

## Reproduction inputs

- `depot_tools` revision `d0eecf0083822e749af55b64cdb0cd18e4c85520`
- `bblanchon/pdfium-binaries` tag `chromium/8206`, revision
  `eef255536b8752cbf8f71ea48e038a9e6d9e36f7`
- PDFium's `DEPS` pins Chromium `build` at
  `25b83e4e27227b1121cf83fd1cd89a7c81a59afd` and `simdutf` at
  `f7356eed293f8208c40b3c1b344a50bd70971983`.
- Xcode 27.2 (27B52), macOS 27.2, iOS 27.2, and iOS Simulator 27.2 SDKs
- GN for macOS from PDFium's `DEPS` at
  `98f6dd2be85d0eba8f31ee3ad1def5402383cff3`. For all iOS-family graphs
  use `gn/gn/mac-arm64` at `e04c7ff10dc0955050fbdbae6b46d856663d7d1f`,
  as pinned by the release's `steps/02-checkout.sh`. This GN supports the
  `{{framework_dirs}}` substitution in the iOS Swift tool definition.
- bblanchon patches for the PDFium checkout: `shared_library.patch`,
  `public_headers.patch`, and `ios/pdfium.patch`.
- bblanchon patches for the `build` checkout: `mac/build.patch` and
  `clang_rt.patch`. The local `pdfium-clang-rt-pinned.patch` is a copy of
  the latter with one empty context line normalized. Apply it only once.
- Local patches for the PDFium checkout, in this order:
  1. `pdfium-form-xobject-cow.patch`
  2. `pdfium-phase3-object-editing.patch`
  3. `pdfium-page-content-preservation.patch`

Fetch the pinned PDFium revision as an unmanaged checkout with `target_os`
set to `["mac", "ios"]` and `checkout_configuration` set to `"minimal"` in
the solution's `custom_vars`. Run `gclient sync --no-history --shallow --nohooks`.
Apply the above patches, then run the indicated platform's `gn gen` and
the checkout's `third_party/ninja/ninja -C <output> pdfium` for each build.

| Output | `target_os` | `target_environment` | `target_cpu` |
| --- | --- | --- | --- |
| macOS | `mac` | — | `arm64`, `x64` |
| iOS device | `ios` | `device` | `arm64` |
| iOS Simulator | `ios` | `simulator` | `arm64`, `x64` |
| Mac Catalyst | `ios` | `catalyst` | `arm64`, `x64` |

Common GN arguments:

```gn
clang_use_chrome_plugins = false
is_component_build = false
is_debug = false
pdf_enable_v8 = false
pdf_enable_xfa = false
pdf_is_standalone = false
pdf_use_partition_alloc = false
treat_warnings_as_errors = false
use_remoteexec = false
use_siso = false
```

macOS uses `mac_deployment_target = "10.15"` and `symbol_level = 1`.
iOS-family builds use `ios_deployment_target = "17.0"`,
`ios_enable_code_signing = false`, and `use_blink = true`. The device build
uses `symbol_level = 2`. Simulator and Catalyst use `symbol_level = 0`.
Catalyst arm64 additionally uses `use_lld = false` to link with Apple's linker.

Create universal macOS, Simulator, and Catalyst binaries with `lipo`. Keep
the existing framework layouts and privacy manifests, refresh all headers
from the patched `public` tree, and use `161.0.8206` for both bundle versions.
Set each install name to `@rpath/PDFium.framework/PDFium`. Run `dsymutil` for
the assembled iOS device and macOS binaries before `strip -S -x`. Locally
ad-hoc sign each framework with `codesign --force --sign - --timestamp=none`.
Package all four frameworks with `xcodebuild -create-xcframework`, passing
each matching `PDFium.framework.dSYM` using `-debug-symbols`. This produces
slice-local `dSYMs` directories and `DebugSymbolsPath` metadata.

## Required verification

- Each slice exports `_FPDFFormObj_CloneForEditing`,
  `_FPDFImageObj_SetBitmapIsolated`, `_FPDFPage_MoveObject`, and
  `_FPDFFormObj_MoveObject`.
- `lipo -info`, `otool -l`, and `codesign --verify --strict` match the intended
  platform and architecture.
- `swift test` passes nested text replacement, translation, deletion, z-order,
  shared page/Form image isolation, clipping and marked-content preservation,
  alpha bitmap, searchable CoreText overlay, ICC color, Shading, colored and
  uncolored tiling Pattern, and shading Pattern regressions.
