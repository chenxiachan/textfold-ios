# TextFold iOS

Native SwiftUI reader for [TextFold](https://github.com/chenxiachan/textfold) documents on iPhone, iPad, and folding displays.

Desktop TextFold folds documents into five reading levels; this app opens downloaded HTML exports, TextFold share links (`textfold://import?link=…`), and `textfold get --json` exports for offline reading and note-taking.

## Layout

- `NativeApp/` — SwiftUI iOS reader app (`TextFoldNative.xcodeproj`, generated from `NativeApp/project.yml`)
- `NativeBlocks/` — Rich block rendering (headings, inline/display math, tables, flowcharts, images, bibliography)
- `Annotations/` — Anchored highlights, notes, Obsidian export, and desktop-compatible notes JSON storage
- `DuoLayout/` — Adaptive single-pane and dual-pane layout for iPhone, iPad, and folding displays

Experimental on-device AI, local source import, Zotero, and folder transfer packages are kept on the `on-device-import` branch.

## Build & test

```sh
swift test --package-path Annotations
swift test --package-path DuoLayout
swift test --package-path NativeBlocks
xcodegen generate --spec NativeApp/project.yml --project NativeApp
xcodebuild -project NativeApp/TextFoldNative.xcodeproj -scheme TextFoldNative \
  -destination 'platform=iOS Simulator,name=iPhone 17,OS=27.2' \
  -parallel-testing-enabled NO CODE_SIGNING_ALLOWED=NO test
```
