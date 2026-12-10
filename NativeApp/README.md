# TextFold Native

Open [TextFoldNative.xcodeproj](TextFoldNative.xcodeproj), select the **TextFoldNative** scheme and build for iOS 27 or later. The bundle identifier is `app.textfold.native`. Select a signing team in Xcode for a physical iPhone.

From the repository root, regenerate the project and run the app-hosted tests with:

```sh
xcodegen generate --spec NativeApp/project.yml --project NativeApp
xcodebuild -project NativeApp/TextFoldNative.xcodeproj -scheme TextFoldNative \
  -destination 'platform=iOS Simulator,name=iPhone 17,OS=27.2' \
  -parallel-testing-enabled NO CODE_SIGNING_ALLOWED=NO test
```

## Open a desktop document

TextFold folds documents on the desktop and the iOS app reads them:

- **Downloaded HTML:** Download a paper from TextFold desktop and open the `.html` file from Files, AirDrop, or **Import → Import HTML or JSON file**.
- **Share link:** Tap **Add to my TextFold** on a TextFold share page (`textfold://import?link=<share link>`) or paste the link into **Import → Import share link**.
- **Portable JSON:** Run `python3 -m textfold get <link-or-file> --json > document.json` on the desktop and import the `.json` file from Files.

To try the app offline, open the bundled *Reading the River* example from the library.

## Reader and library

- The library stores each imported document, its notes, and any embedded PDF in the app’s sandbox. Re-importing a shared page with the same `saved` ID opens the existing copy and keeps its notes.
- Use the level bar or pinch to move among Topic, Takeaway, Key, Brief and Full. Pinch over the passage you want to keep in place. Open Aa for text size, margins and line spacing. Colored badges identify passage roles at Brief, Key and Takeaway. Tap a passage or choose a search result to move the selection. The app saves the unit, level, text size and reading language per document.
- Open Evidence to select and quote a source sentence. Annotations can be created from a passage or a selected sentence, edited later, and reopened from their anchors. The panel menu makes the reader, evidence and annotations reachable on compact and folded layouts. Choose Original in Reader actions to view an embedded PDF (with page locations when available) or open the source link.
- The reader menu exports the assembled JSON with its annotations, portable notes JSON, Obsidian Markdown (`textfold://open?…` links), and the embedded original file. Open **Import annotations** in that menu to merge a notes JSON file into the current document.

Swipe left on a library item or hold it and choose **Move to Trash**. Open **Trash** in the library toolbar to restore it with its notes.
