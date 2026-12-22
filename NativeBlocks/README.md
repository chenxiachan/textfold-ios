# TextFoldNativeBlocks

Add `NativeBlocks` as a local Swift package and link its `TextFoldNativeBlocks` library. It supports iOS 17 and macOS 13.

Pass assembled reader JSON, such as `#paper-data` from a downloaded TextFold HTML export or `example-rich.json`. The public `textfold/doc` projection does not include the rich block data.

```swift
import TextFoldNativeBlocks

let document = try TextFoldNativeDocument(data: assembledJSON)
TextFoldNativeBlocksView(document: document)
```

The document view handles scroll navigation. To embed individual blocks in an existing reader, iterate `document.blocks` and use `TextFoldNativeBlockView(block:document:tokens:asset:onNavigate:)`. Attach `block.anchor` as the scroll ID and scroll to the ID received by `onNavigate`. For a different reading level or language, pass the selected `TextFoldNativeDocument.Token` values for the unit. The view uses the original tokens by default. It renders captions with their figures. Use `block.captionUnitID` to identify captions already displayed.

Return local image bytes for the original `src` string in the optional `asset` callback. Keep that lookup inside the opened document's attachments. Inline raster data URLs work without the callback. The package shows a still image for animated formats and preserves the supplied description if image bytes are unavailable. External links open through the system. Images do not start network requests.

### Rendering

```mermaid
flowchart LR
  desktop[Desktop emitter] -->|assembled JSON| model[Native document]
  importer[Swift importer] -->|assembled JSON| model
  model -->|tokens and parsed blocks| views[SwiftUI block views]
```

Tables retain cell text, links, merged cells, and captions in a horizontally scrollable grid. Math uses Core Text and Core Graphics for fractions, subscript and superscript placement, and roots. The renderer reads a subset of MathML and TeX. Formulas outside that subset appear as source. The flowchart renderer supports Mermaid `graph` and `flowchart` directions, basic node shapes, and labeled arrows. Other Mermaid diagrams and SVG drawings provide a source disclosure. Code and fallback source stay selectable when the host enables text selection.

The views use system Unicode text shaping and Dynamic Type. Headings and table headers expose accessibility traits, images use their alt text, and formulas and flowcharts provide descriptions. The package uses system frameworks and libxml2.

### Verify

Run `swift test --package-path NativeBlocks` from the repository root. The tests use the checked-in assembled JSON fixtures (`example-rich.json`, `native-rich.json`, and `capture-ar.json`) and render the desktop fixture into offscreen SwiftUI images at phone and tablet widths.
