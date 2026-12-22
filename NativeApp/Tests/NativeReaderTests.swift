import CryptoKit
import SwiftUI
import XCTest
import UIKit
import zlib
@testable import TextFoldNative
import TextFoldAnnotations
import TextFoldNativeBlocks

final class NativeReaderTests: XCTestCase {
    func testPortableImportPreservesAllFiveLevelsAndEvidence() async throws {
        let url = try XCTUnwrap(Bundle.main.url(forResource: "example", withExtension: "json"))
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let library = try NativeLibrary(root: root)
        let entries = try await library.importFile(url)
        let entry = try XCTUnwrap(entries.first)
        let opened = try await library.open(entry.id)
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
        let sections = try XCTUnwrap(json["sections"] as? [[String: Any]])
        for section in sections {
            for raw in try XCTUnwrap(section["units"] as? [[String: Any]]) {
                let id = try XCTUnwrap(raw["id"] as? String)
                let unit = try XCTUnwrap(opened.document.units[id])
                XCTAssertEqual(unit.chunk, section["id"] as? String)
                XCTAssertEqual(opened.document.evidence(unit), raw["evidence"] as? [Int])
                for level in ReadingLevel.allCases {
                    let expected = level == .brief ? (raw["brief"] as? [String])?.joined(separator: " ") : raw[level.label.lowercased()] as? String
                    XCTAssertEqual(opened.document.text(opened.document.tokens(unit, at: level)), expected, "\(id) at \(level)")
                }
            }
        }
    }

    func testTextFoldURLParsesImportAndOpenLinksSafely() throws {
        let share = "https://textfold-share.openshelf-pub.workers.dev/s/AbCd1234EfGh5678"
        let encoded = try XCTUnwrap(share.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed))
        let importURL = try XCTUnwrap(URL(string: "textfold://import?link=\(encoded)"))
        XCTAssertEqual(TextFoldURL(importURL), .importShare(try XCTUnwrap(URL(string: share))))

        XCTAssertNil(TextFoldURL(try XCTUnwrap(URL(string: "textfold://import?link=javascript:alert(1)"))))
        XCTAssertNil(TextFoldURL(try XCTUnwrap(URL(string: "textfold://import?link=https://example.com/s/short"))))
        XCTAssertNil(TextFoldURL(try XCTUnwrap(URL(string: "textfold://import/extra?link=\(encoded)"))))
        XCTAssertNil(TextFoldURL(try XCTUnwrap(URL(string: "textfold://user@import?link=\(encoded)"))))

        let openURL = try XCTUnwrap(URL(string: "textfold://open?paper=shared-a1b2c3d4e5f6&u=p-1&n=n-123&level=key&lang=es"))
        guard case .open(let readerLink) = TextFoldURL(openURL) else { return XCTFail("Expected open link") }
        XCTAssertEqual(readerLink.paper, "shared-a1b2c3d4e5f6")
        XCTAssertEqual(readerLink.unit, "p-1")
        XCTAssertEqual(readerLink.note, "n-123")
        XCTAssertEqual(readerLink.level, .key)
        XCTAssertEqual(readerLink.language, "es")
    }

    func testShareLinkImporterFetchesFileEndpointInflatesGzipAndChecksErrors() async throws {
        let id = "AbCd1234EfGh5678"
        let base = ShareLinkImporter.defaultServer
        XCTAssertEqual(ShareLinkImporter.canonicalURL(for: "\(base)/s/\(id)/view")?.absoluteString, "\(base)/s/\(id)")
        XCTAssertEqual(ShareLinkImporter.canonicalURL(for: "\(base)/s/\(id)/file")?.absoluteString, "\(base)/s/\(id)")
        XCTAssertNil(ShareLinkImporter.canonicalURL(for: "https://evil.example/s/\(id)"))
        XCTAssertNil(ShareLinkImporter.canonicalURL(for: "\(base)/s/too-short"))

        let html = Data("<!doctype html><script type=\"application/json\" id=\"paper-data\">{\"ok\":true}</script>".utf8)
        let gzipped = try gzipCompress(html)
        final class Box: @unchecked Sendable { var url: URL? }
        let captured = Box()
        let importer = ShareLinkImporter { request, _ in
            captured.url = request.url
            return (gzipped, 200)
        }
        let fetched = try await importer.fetch("\(base)/s/\(id)")
        XCTAssertEqual(captured.url?.absoluteString, "\(base)/s/\(id)/file")
        XCTAssertEqual(fetched.canonicalLink.absoluteString, "\(base)/s/\(id)")
        XCTAssertEqual(fetched.html, html)

        let expired = ShareLinkImporter { _, _ in (Data(), 410) }
        do {
            _ = try await expired.fetch("\(base)/s/\(id)")
            XCTFail("Expected gone error")
        } catch let error as ShareLinkError {
            XCTAssertEqual(error, .gone)
        }
    }

    func testSharedHTMLSanitizesAddressesDeduplicatesSavedIDAndExtractsPDF() async throws {
        let root = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let library = try NativeLibrary(root: root)

        var payload = try XCTUnwrap(JSONSerialization.jsonObject(with: richFixture()) as? [String: Any])
        var meta = try XCTUnwrap(payload["meta"] as? [String: Any])
        meta["html_url"] = "javascript:alert(1)"
        meta["abs_url"] = "https://arxiv.org/abs/2512.23916"
        meta["license"] = "file:///etc/passwd"
        meta["name"] = "River Study"
        payload["meta"] = meta
        payload["saved"] = "a1b2c3d4e5f6"
        payload["atoms"] = [
            "img-ok": ["kind": "image", "src": "data:image/png;base64,iVBORw0KGgo=", "href": "https://example.org/ok"],
            "img-bad": [
                "kind": "image",
                "src": "data:text/html;base64,PHNjcmlwdD4=",
                "href": "javascript:void(0)",
                "html": #"<span onclick="alert(1)">ok</span><script>evil()</script>"#
            ]
        ]
        let fakePDF = Data("%PDF-1.4\n%test\n".utf8)
        payload["pdf"] = fakePDF.base64EncodedString()
        let jsonText = String(decoding: try JSONSerialization.data(withJSONObject: payload), as: UTF8.self)
            .replacingOccurrences(of: "</", with: #"<\/"#)
        let html = Data("""
        <!doctype html><html><body>
        <script>throw new Error("never runs");</script>
        <script type="application/json" id="paper-data">\(jsonText)</script>
        </body></html>
        """.utf8)

        let shareLink = try XCTUnwrap(URL(string: "\(ShareLinkImporter.defaultServer)/s/AbCd1234EfGh5678"))
        let first = try await library.importSharedHTML(html, shareLink: shareLink)
        XCTAssertEqual(first.documentID, "shared-a1b2c3d4e5f6")
        XCTAssertEqual(first.originalDocumentID, "md-reading-the-river-362dc972")
        XCTAssertTrue(first.matches(paperID: "shared-a1b2c3d4e5f6"))
        XCTAssertTrue(first.matches(paperID: "md-reading-the-river-362dc972"))
        XCTAssertFalse(first.matches(paperID: "2512.23916"))
        XCTAssertEqual(first.savedID, "a1b2c3d4e5f6")
        XCTAssertEqual(first.displayTitle, "River Study")

        let opened = try await library.open(first.id)
        XCTAssertEqual(opened.document.meta.id, "shared-a1b2c3d4e5f6")
        XCTAssertEqual(opened.document.meta.originalID, "md-reading-the-river-362dc972")
        XCTAssertEqual(opened.document.meta.html_url, "")
        XCTAssertEqual(opened.document.meta.abs_url, "https://arxiv.org/abs/2512.23916")
        XCTAssertEqual(opened.document.meta.url?.absoluteString, "https://arxiv.org/abs/2512.23916")
        XCTAssertEqual(try Data(contentsOf: XCTUnwrap(opened.original)), fakePDF)

        let storedJSON = try XCTUnwrap(
            JSONSerialization.jsonObject(with: Data(contentsOf: opened.directory.appendingPathComponent("document.json"))) as? [String: Any]
        )
        let atoms = try XCTUnwrap(storedJSON["atoms"] as? [String: [String: Any]])
        XCTAssertEqual(atoms["img-ok"]?["src"] as? String, "data:image/png;base64,iVBORw0KGgo=")
        XCTAssertEqual(atoms["img-ok"]?["href"] as? String, "https://example.org/ok")
        XCTAssertEqual(atoms["img-bad"]?["src"] as? String, "")
        XCTAssertEqual(atoms["img-bad"]?["href"] as? String, "")
        let badHTML = try XCTUnwrap(atoms["img-bad"]?["html"] as? String)
        XCTAssertFalse(badHTML.contains("<script"))
        XCTAssertFalse(badHTML.contains("onclick"))
        XCTAssertTrue(badHTML.contains("<span>ok</span>"))

        // Importing desktop notes JSON addressed to the original paper ID succeeds; an unrelated paper still fails.
        let desktopNotes = Data("""
        {"format":"textfold/notes","version":1,"paper":{"id":"md-reading-the-river-362dc972","title":"Reading the River"},"notes":[{"id":"n-desktop1","kind":"note","text":"From desktop.","anchor":{"unit":"p-dec59901","lang":"en","level":4,"quote":{"exact":"River"}}}]}
        """.utf8)
        _ = try await opened.notes.importJSON(desktopNotes)
        let mergedNotes = try await opened.notes.load().notes
        XCTAssertTrue(mergedNotes.contains(where: { $0.id == "n-desktop1" && $0.text == "From desktop." }))

        let wrongNotes = Data("""
        {"format":"textfold/notes","version":1,"paper":{"id":"2512.99999","title":"Other"},"notes":[]}
        """.utf8)
        do {
            _ = try await opened.notes.importJSON(wrongNotes)
            XCTFail("Notes from another paper should be rejected")
        } catch let error as NotesError {
            XCTAssertEqual(error, .wrongPaper)
        }

        // Add a local note, move the entry to Trash, then re-import via downloaded HTML: must restore the same entry and keep notes.
        let unitID = try XCTUnwrap(opened.document.unitOrder.first)
        let unit = try XCTUnwrap(opened.document.units[unitID])
        let anchor = opened.document.anchor(unit, level: .full, sentence: 0, language: "en", displayed: "")
        let note = Annotation(kind: .note, anchor: anchor, text: "Keep this note.")
        _ = try await opened.notes.put(note)
        try await library.setTrashed(first.id, true)
        let activeBeforeRestore = try await library.entries()
        XCTAssertTrue(activeBeforeRestore.isEmpty)

        let downloadedFile = root.appendingPathComponent("river.html")
        try html.write(to: downloadedFile)
        let reimported = try await library.importFile(downloadedFile)
        XCTAssertEqual(reimported.first?.id, first.id)
        let allEntries = try await library.entries()
        XCTAssertEqual(allEntries.count, 1)
        let trashedEntries = try await library.entries(inTrash: true)
        XCTAssertTrue(trashedEntries.isEmpty)
        let reopened = try await library.open(first.id)
        let reloadedNotes = try await reopened.notes.load().notes
        XCTAssertTrue(reloadedNotes.contains(where: { $0.text == "Keep this note." }))
    }

    func testEmbeddedJSONExtractionIsLinearAndValidatesHTMLSavedAndJSONIDsAndFileSizeAndPDFLinks() async throws {
        // Adversarial input that used to trigger regex backtracking in payloadPattern.
        let adversarial = Data(("<script" + String(repeating: " ", count: 200_000) + ">").utf8)
        let start = ContinuousClock.now
        XCTAssertNil(NativeDocument.embeddedJSON(adversarial))
        XCTAssertLessThan(start.duration(to: .now), .seconds(1))

        let root = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let library = try NativeLibrary(root: root.appendingPathComponent("lib"))

        // HTML without a valid `saved` ID must be rejected.
        let htmlNoSaved = root.appendingPathComponent("nosaved.html")
        let bytes = try richFixture()
        let content = String(decoding: bytes, as: UTF8.self).replacingOccurrences(of: "</", with: #"<\/"#)
        try Data(#"<html><script type="application/json" id="paper-data">\#(content)</script></html>"#.utf8).write(to: htmlNoSaved)
        do {
            _ = try await library.importFile(htmlNoSaved)
            XCTFail("HTML without saved ID should be rejected")
        } catch {}

        // JSON without `saved` must have a valid TextFold document ID.
        var badJSON = try XCTUnwrap(JSONSerialization.jsonObject(with: bytes) as? [String: Any])
        var badMeta = try XCTUnwrap(badJSON["meta"] as? [String: Any])
        badMeta["id"] = "../evil-id"
        badJSON["meta"] = badMeta
        let badJSONURL = root.appendingPathComponent("badid.json")
        try JSONSerialization.data(withJSONObject: badJSON).write(to: badJSONURL)
        do {
            _ = try await library.importFile(badJSONURL)
            XCTFail("JSON with invalid meta.id should be rejected")
        } catch {}

        // Files larger than 25 MiB are rejected.
        let huge = root.appendingPathComponent("huge.json")
        FileManager.default.createFile(atPath: huge.path, contents: nil)
        let handle = try FileHandle(forWritingTo: huge)
        try handle.truncate(atOffset: UInt64(ShareLinkImporter.maxFileBytes + 1))
        try handle.close()
        do {
            _ = try await library.importFile(huge)
            XCTFail("Oversized file import should fail")
        } catch let error as ShareLinkError {
            XCTAssertEqual(error, .tooBig)
        }

        // PDFView link filter allows only http(s) URLs.
        XCTAssertNotNil(OriginalDocumentView.allowedPDFLink(try XCTUnwrap(URL(string: "https://arxiv.org/abs/2512.23916"))))
        XCTAssertNotNil(OriginalDocumentView.allowedPDFLink(try XCTUnwrap(URL(string: "http://example.org/doc"))))
        XCTAssertNil(OriginalDocumentView.allowedPDFLink(try XCTUnwrap(URL(string: "file:///etc/passwd"))))
        XCTAssertNil(OriginalDocumentView.allowedPDFLink(try XCTUnwrap(URL(string: "javascript:alert(1)"))))
        XCTAssertNil(OriginalDocumentView.allowedPDFLink(try XCTUnwrap(URL(string: "tel:+15551234567"))))
    }

    func testMotionTextRetainsPlainAndFormattedDecisionsUntilInvalidated() {
        let cache = MotionTextCache()
        var calls = 0
        for _ in 0..<4 {
            XCTAssertEqual(cache.text("river", at: .key) { calls += 1; return "river" }, "river")
            XCTAssertNil(cache.text("river", at: .full) { calls += 1; return nil })
        }
        XCTAssertEqual(calls, 2)
        cache.clear()
        XCTAssertEqual(cache.text("river", at: .full) { "translated" }, "translated")
    }

    func testReversingMotionContinuesFromTheVisibleFraction() {
        let motion = NativeLevelMotion(from: .key, to: .full, initial: 0, final: 1, duration: 1)
        let halfway = motion.start.addingTimeInterval(0.5)
        let reverse = NativeLevelMotion(from: .key, to: .full, initial: motion.progress(at: halfway),
                                        final: 0, duration: 0.3, start: halfway)
        XCTAssertEqual(reverse.progress(at: halfway), 0.5, accuracy: 0.0001)
        XCTAssertLessThan(reverse.progress(at: halfway.addingTimeInterval(0.1)), 0.5)
        XCTAssertEqual(reverse.progress(at: halfway.addingTimeInterval(1)), 0)
    }

    func testLevelIndicatorSettlesFromTheLastPinchPosition() {
        let pinch = NativeReadingPinch(from: .brief, magnification: 0.69)
        for target in [0.0, 1.0] {
            let settle = NativeLevelMotion(from: pinch.lower, to: pinch.upper, initial: pinch.fraction,
                                           final: target, duration: 0.32)
            let start = settle.levelPosition(at: settle.start)
            let mid = settle.levelPosition(at: settle.start.addingTimeInterval(0.16))
            let end = settle.levelPosition(at: settle.start.addingTimeInterval(0.33))
            XCTAssertEqual(start, pinch.depth, accuracy: 0.0001)
            XCTAssertEqual(end, Double(pinch.lower.rawValue) + target, accuracy: 0.0001)
            XCTAssertGreaterThan(mid, min(start, end))
            XCTAssertLessThan(mid, max(start, end))
        }
    }

    func testCondensedPassageBadgesShareTopicRoles() {
        for level in [ReadingLevel.takeaway, .key, .brief] {
            XCTAssertEqual(NativePassageRole.badge("result", level: level), NativePassageRole("result"))
            XCTAssertEqual(NativePassageRole.badge(nil, level: level)?.label, "Context")
        }
        XCTAssertEqual(NativePassageRole("limitation").label, "Limitation")
        XCTAssertEqual(NativePassageRole("unknown"), .context)
        XCTAssertNil(NativePassageRole.badge("result", level: .topic))
        XCTAssertNil(NativePassageRole.badge("result", level: .full))
    }

    func testReaderSpacingPresetsRoundTripInDisplayOrder() {
        let options = NativeReaderSpacing.allCases
        XCTAssertEqual(options.compactMap { NativeReaderSpacing(rawValue: $0.rawValue) }, options)
        XCTAssertEqual(options.map(\.margin), [12, 22, 32])
        XCTAssertEqual(options.map(\.lineSpacing), [2, 5, 9])
    }

    @MainActor
    func testFormattedPassageInlineMathUsesReaderTextSize() throws {
        let document = try TextFoldNativeDocument(data: richFixture())
        let block = try XCTUnwrap(document.blocks.first { $0.unitID == "p-a58ec398" })
        let tokens = [TextFoldNativeDocument.Token(text: nil, atomID: nil, tex: "x^2", font: nil, spaceAfter: false)]

        func renderHeight(textSize: CGFloat) throws -> Int {
            let view = TextFoldNativeBlockView(block: block, document: document, tokens: tokens, textSize: textSize)
                .font(.system(size: 18))
            return try XCTUnwrap(ImageRenderer(content: view).cgImage).height
        }

        XCTAssertGreaterThan(try renderHeight(textSize: 30), try renderHeight(textSize: 14))
    }

    @MainActor
    func testNativeHighlightDrawsTextAndInlineMath() throws {
        let document = try TextFoldNativeDocument(data: richFixture())
        let block = try XCTUnwrap(document.blocks.first { $0.unitID == "p-a58ec398" })
        let unitID = try XCTUnwrap(block.unitID)
        let tokens = try XCTUnwrap(fixture().units[unitID]).toks
        let math = try XCTUnwrap(tokens.firstIndex { $0.x != nil || $0.a != nil })
        let style = TextFoldHighlight(tone: .source, shade: 2)

        func yellowPixels(_ highlights: [(range: ClosedRange<Int>, style: TextFoldHighlight)]) throws -> Int {
            let view = TextFoldNativeBlockView(block: block, document: document, highlights: highlights)
                .foregroundStyle(.black)
                .background(.white)
                .environment(\.colorScheme, .light)
            let image = try XCTUnwrap(ImageRenderer(content: view).cgImage)
            var pixels = [UInt8](repeating: 0, count: image.width * image.height * 4)
            return try pixels.withUnsafeMutableBytes { bytes in
                let context = try XCTUnwrap(CGContext(
                    data: bytes.baseAddress, width: image.width, height: image.height, bitsPerComponent: 8,
                    bytesPerRow: image.width * 4, space: CGColorSpaceCreateDeviceRGB(),
                    bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
                ))
                context.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
                return stride(from: 0, to: bytes.count, by: 4).count { i in
                    Int(bytes[i]) - Int(bytes[i + 2]) > 60 && bytes[i + 1] > 160
                }
            }
        }

        XCTAssertEqual(try yellowPixels([]), 0)
        XCTAssertGreaterThan(try yellowPixels([(0...0, style)]), 0)
        XCTAssertGreaterThan(try yellowPixels([(math...math, style)]), 0)
    }

    func testNativeHighlightResolvesLocalizedQuotesAndRepeats() throws {
        let payload = """
        {
          "meta":{"id":"sample","title":"Sample","lang":"en"},
          "units":{"p":{"id":"p","toks":[{"t":"source"}],"sents":[[0,1]],"lad":{"ev":[1]},
            "tr":{"es":{"toks":[{"t":"un","s":1},{"t":"eco"},{"t":".","s":1},{"t":"dos","s":1},{"t":"eco"}],
              "sents":[[0,3],[3,5]],"lad":{"brief":[{"t":"eco","s":1,"f":"ltx_font_italic"},{"x":"v"}],"tn":1}}}}},
          "chunks":[],"blocks":[{"k":"u","u":"p"}],"atoms":{}
        }
        """
        let document = try NativeDocument(bytes: Data(payload.utf8))
        let unit = try XCTUnwrap(document.units["p"])
        func match(_ note: Annotation, _ level: ReadingLevel, _ language: String = "es") -> ClosedRange<Int>? {
            document.highlightTokens(note, in: unit, at: level, language: language,
                                     visible: document.tokens(unit, at: level, language: language))
        }
        func source(_ quote: NoteQuote, tokens: ClosedRange<Int>? = nil, level: Int = 4) -> Annotation {
            Annotation(kind: .highlight, anchor: NoteAnchor(unit: "p", language: "es", level: level,
                                                            tokens: tokens, quote: quote))
        }
        let second = source(NoteQuote(exact: "eco", prefix: "dos "), tokens: 1...1)
        XCTAssertEqual(match(second, .full), 4...4)
        XCTAssertEqual(match(second, .brief), 1...1)
        XCTAssertNil(match(second, .full, "en"))
        XCTAssertNil(match(source(NoteQuote(exact: "eco"), level: 3), .brief))
        XCTAssertEqual(match(source(NoteQuote(exact: "eco"), tokens: 1...1), .full), 1...1)
        XCTAssertNil(match(source(NoteQuote(exact: "eco"), tokens: 1...1), .brief))

        var key = Annotation(kind: .highlight, anchor: NoteAnchor(unit: "p", language: "es", level: 2,
            quote: NoteQuote(exact: "source"), shown: NoteShown(words: 0...1, exact: "eco $v$")))
        key.shade = 3
        XCTAssertEqual(match(key, .key), 0...1)
        XCTAssertNil(match(key, .takeaway))
        XCTAssertNil(match(key, .full))
        XCTAssertEqual(key.passageHighlight?.tone, .key)
        XCTAssertEqual(key.passageHighlight?.shade, 3)
    }

    func testBundledRichExampleUsesStableUnitsAtAllFiveLevels() throws {
        let example = try fixture()
        XCTAssertEqual(example.meta.title, "Reading the River")
        XCTAssertEqual(example.unitOrder, ["p-dec59901", "p-a58ec398", "p-d970ef14"])
        XCTAssertEqual(example.blocks.map(\.k), ["h", "u", "h", "u", "eq", "fig", "raw", "u"])
        let unit = try XCTUnwrap(example.units["p-a58ec398"])
        let expected = ["Water speed is", "Water speed is written as $v$", "Water speed is written as $v$.",
                        "Water speed is written as $v$.", "Water speed is written as $v$. The cross-sectional area is written as $A$. Multiplying the two gives the estimated flow:"]
        XCTAssertEqual(ReadingLevel.allCases.map { example.text(example.tokens(unit, at: $0)) }, expected)
        XCTAssertEqual(example.evidence(unit), [0])
        XCTAssertEqual(example.sentences(unit)[0].protectedText, ["$v$"])
        XCTAssertEqual(example.search("côte du pin", language: "en").map(\.id), ["p-dec59901"])
        XCTAssertEqual(example.notes?.first?.anchor.tokens, 0...2)
        XCTAssertNotNil(Bundle.main.url(forResource: "example", withExtension: "json"))
    }

    func testTopicsKeepSectionHierarchyAndTypedLinkDirection() throws {
        var raw = try XCTUnwrap(JSONSerialization.jsonObject(with: richFixture()) as? [String: Any])
        let first = "p-dec59901", second = "p-a58ec398", third = "p-d970ef14"
        raw["chunks"] = [
            ["id": "lead", "title": "", "units": [first]],
            ["id": "method", "num": "1", "title": "Method", "level": 2, "units": [second]],
            ["id": "results", "title": "Results", "level": 3, "units": [third, second, "missing"]],
            ["id": "conclusion", "title": "Conclusion", "level": 2, "units": []]
        ]
        var units = try XCTUnwrap(raw["units"] as? [String: [String: Any]])
        var ladder = try XCTUnwrap(units[second]?["lad"] as? [String: Any])
        ladder["role"] = "method"
        units[second]?["lad"] = ladder
        raw["units"] = units
        raw["edges"] = [
            ["f": second, "t": third, "tk": "unit", "rel": "supports"],
            ["f": second, "t": "flow", "tk": "eq", "rel": "ref"],
            ["f": second, "t": "missing", "tk": "unit", "rel": "qualifies"],
            ["f": second, "t": first, "tk": "chunk", "rel": "ref"]
        ]
        let document = try NativeDocument(bytes: JSONSerialization.data(withJSONObject: raw))
        let topics = NativeTopics(document: document, anchors: ["eq:flow"]) { $0.id }

        XCTAssertEqual(topics.nodes[.root]?.children, [.passage(first), .section("method"), .section("conclusion")])
        XCTAssertEqual(topics.nodes[.section("method")]?.title, "1 Method")
        XCTAssertEqual(topics.nodes[.section("method")]?.children, [.passage(second), .section("results")])
        XCTAssertEqual(topics.nodes[.section("results")]?.children, [.passage(third)])
        XCTAssertEqual(topics.ancestors(of: .passage(third)), [.root, .section("method"), .section("results")])
        XCTAssertEqual(topics.nodes[.passage(second)]?.role, "method")
        XCTAssertEqual(topics.links[second]?.map(\.target), [third, "eq:flow"])
        XCTAssertEqual(topics.links[second]?.map(\.relation), ["supports", "ref"])
        XCTAssertEqual(topics.links[third], [.init(target: second, title: second, relation: "supports", incoming: true)])
    }

    func testSavedHTMLPersistsNotesReadingStateAndRichExportAndRejectsUnsupportedFiles() async throws {
        let root = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let workspace = root.appending(path: "library")
        let library = try NativeLibrary(root: workspace)
        let html = root.appendingPathComponent("saved.html")
        var payload = try XCTUnwrap(JSONSerialization.jsonObject(with: richFixture()) as? [String: Any])
        payload["saved"] = "0123456789ab"
        let bytes = try JSONSerialization.data(withJSONObject: payload)
        let content = String(decoding: bytes, as: UTF8.self).replacingOccurrences(of: "<", with: #"\u003c"#)
        let sample = """
        <html><script>throw new Error("this code is never evaluated");</script>
        <script type="application/json" id="paper-data">\(content)</script></html>
        """
        try Data(sample.utf8).write(to: html)
        let imported = try await library.importFile(html)
        let entry = try XCTUnwrap(imported.first)
        XCTAssertEqual(entry.title, "Reading the River")

        let opened = try await library.open(entry.id)
        let unitID = try XCTUnwrap(opened.document.unitOrder.first)
        let unit = try XCTUnwrap(opened.document.units[unitID])
        let anchor = opened.document.anchor(unit, level: .full, sentence: 0, language: "en", displayed: "")
        let annotation = Annotation(kind: .note, anchor: anchor, text: "Check the original.")
        _ = try await opened.notes.put(annotation)
        _ = try await opened.notes.updateNote(id: annotation.id) { $0.text = "Checked." }
        let state = NativeReadingState(unitID: unitID, level: .brief, scale: 1.3, language: "en", sentence: 0)
        try await library.save(state, for: entry.id)

        let reopenedLibrary = try NativeLibrary(root: workspace)
        let reopened = try await reopenedLibrary.open(entry.id)
        XCTAssertEqual(reopened.state, state)
        let savedNotes = try await reopened.notes.load().notes
        XCTAssertTrue(savedNotes.contains(where: { $0.text == "Checked." }))
        let exported = try await reopenedLibrary.richExport(entry.id)
        let decoded = try NativeDocument(bytes: exported)
        XCTAssertTrue(decoded.notes?.contains(where: { $0.id == annotation.id }) == true)

        let plain = root.appendingPathComponent("blank.txt")
        try Data("hello".utf8).write(to: plain)
        do {
            _ = try await library.importFile(plain)
            XCTFail("Unsupported plain text input should fail")
        } catch {}
        let finalEntries = try await library.entries()
        XCTAssertEqual(finalEntries.count, 1)
    }

    func testAnnotationNavigationResolvesRenderedRowsAndValidSourceSentences() throws {
        let document = try fixture()
        let unit = try XCTUnwrap(document.units["p-a58ec398"])
        let section = try XCTUnwrap(unit.chunk)
        let equations: Set<String> = ["equation"]
        func resolve(_ anchor: NoteAnchor) -> NativeReader.AnnotationDestination? {
            NativeReader.destination(for: anchor, in: document, equationIDs: equations, sectionIDs: [section])
        }

        XCTAssertEqual(resolve(.paper(language: "en", level: 4)),
                       .init(row: NativeReader.paperAnchor, unit: nil))
        XCTAssertEqual(resolve(.init(section: section, language: "en")), .init(row: section, unit: unit.id))
        XCTAssertEqual(resolve(.init(unit: unit.id, language: "en", sentences: [99, 1], equation: "equation")),
                       .init(row: "equation", unit: unit.id, sentence: 1))
        XCTAssertEqual(resolve(.init(unit: unit.id, language: "en", sentences: [99], equation: "missing")),
                       .init(row: unit.id, unit: unit.id))
        XCTAssertNil(resolve(.init(unit: "missing", language: "en")))

        let lost = NoteAnchor(fields: ["unit": .string(unit.id), "sents": .array([.number(1)]),
                                      "eq": .string("equation"), "lost": .object(["unit": .string("old")])])
        XCTAssertEqual(resolve(lost), .init(row: unit.id, unit: unit.id))
    }

    func testAnnotationMarksDescribeNotesHighlightsAndSavedQuestions() throws {
        let document = try fixture()
        let embedded = try XCTUnwrap(document.notes?.first)
        XCTAssertTrue(NativeReader.annotationDescription(embedded).contains(embedded.text))

        let highlight = Annotation(kind: .highlight,
                                   anchor: .init(language: "en", quote: .init(exact: "Selected words")))
        XCTAssertEqual(NativeReader.annotationDescription(highlight), "Highlight. Selected words")
        let ask = Annotation(kind: .ask, anchor: .paper(language: "en", level: 4),
                             turns: [.init(fields: ["q": .string("What changed?")])])
        XCTAssertEqual(NativeReader.annotationDescription(ask), "Saved question. What changed?")
    }

    func testPinchBlendsAdjacentLevelsAndCanReverseFromTheSameStart() {
        for start in ReadingLevel.allCases {
            for scale in [0.01, 0.5, 0.65, 0.8, 1, 1.25, 1.55, 2, 100] {
                let pinch = NativeReadingPinch(from: start, magnification: scale)
                XCTAssertLessThanOrEqual(abs(pinch.lower.rawValue - start.rawValue), 1)
                XCTAssertLessThanOrEqual(abs(pinch.upper.rawValue - start.rawValue), 1)
            }
        }
        let opening = NativeReadingPinch(from: .key, magnification: 1.55)
        let reversing = NativeReadingPinch(from: .key, magnification: 1 / 1.55)
        XCTAssertEqual(opening.nearest, .brief)
        XCTAssertEqual(reversing.nearest, .takeaway)
        XCTAssertEqual(opening.fraction, 1 - reversing.fraction, accuracy: 0.000001)
    }

    func testTwoFingerDriftAndDirectionReversalAtTopicBoundary() {
        for start in ReadingLevel.allCases {
            for scale in [0.92, 0.98, 1.0, 1.02, 1.09] {
                let pinch = NativeReadingPinch(from: start, magnification: scale)
                XCTAssertEqual(pinch.lower, start)
                XCTAssertEqual(pinch.upper, start)
            }
        }
        let inward = NativeReadingPinch(from: .takeaway, magnification: 0.65)
        XCTAssertEqual(inward.passageLevel, .takeaway)
        XCTAssertEqual(inward.nearest, .topic)
        let reversed = NativeReadingPinch(from: .takeaway, magnification: 1.55)
        XCTAssertEqual(reversed.nearest, .key)
        XCTAssertEqual(NativeReadingPinch(from: .topic, magnification: 0.5).nearest, .topic)
    }

    func testSmallPinchPreviewsWithoutChangingLevel() {
        let opening = NativeReadingPinch(from: .takeaway, magnification: 1.18)
        XCTAssertEqual(opening.lower, .takeaway)
        XCTAssertEqual(opening.upper, .key)
        XCTAssertGreaterThan(opening.fraction, 0)
        XCTAssertEqual(opening.nearest, .takeaway)
        XCTAssertEqual(NativeReadingPinch(from: .takeaway, magnification: 1.35).nearest, .takeaway)
    }

    func testPinchFollowsTheSecondPassageThroughPrecedingReflow() throws {
        let frames = [
            "first": CGRect(x: 22, y: 60, width: 350, height: 80),
            "second": CGRect(x: 22, y: 160, width: 350, height: 40)
        ]
        let anchor = try XCTUnwrap(NativePinchAnchor(at: CGPoint(x: 190, y: 170), frames: frames, fallback: "first"))
        XCTAssertEqual(anchor.id, "second")
        XCTAssertEqual(anchor.displacement(top: 160, height: 40), 0)
        XCTAssertEqual(anchor.displacement(top: 225, height: 80), 75)
        XCTAssertEqual(anchor.displacement(top: 125, height: 20), -40)
    }

    func testTopicCardsOnTheSameRowUseTheHorizontalFocalPoint() throws {
        let frames = [
            "first": CGRect(x: 22, y: 80, width: 150, height: 44),
            "second": CGRect(x: 180, y: 80, width: 150, height: 44)
        ]
        let anchor = try XCTUnwrap(NativePinchAnchor(at: CGPoint(x: 240, y: 102), frames: frames, fallback: "first"))
        XCTAssertEqual(anchor.id, "second")
        XCTAssertEqual(anchor.displacement(top: 200, height: 84), 140)
    }

    @MainActor
    func testRepeatedViewportMeasurementsCannotDoubleApplyPinchReflow() {
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 320, height: 480))
        let scroll = UIScrollView(frame: window.bounds)
        window.addSubview(scroll)
        scroll.contentSize = CGSize(width: 320, height: 1200)
        scroll.contentOffset.y = 200
        let coordinator = NativePinchScroll()
        coordinator.passage = scroll
        func layout(viewportY: CGFloat, contentY: CGFloat) {
            let rect = CGRect(x: 0, y: viewportY, width: 320, height: 40)
            coordinator.update(["row": NativePinchFrame(viewport: rect, contentY: contentY)], topic: false)
        }

        layout(viewportY: 100, contentY: 300)
        // Touch down in the margin just above the row.
        coordinator.begin(at: CGPoint(x: 100, y: 94), fallback: nil, topic: false)
        layout(viewportY: 100, contentY: 300)
        XCTAssertEqual(scroll.contentOffset.y, 200)
        layout(viewportY: 155, contentY: 355)
        XCTAssertEqual(scroll.contentOffset.y, 255)
        layout(viewportY: 155, contentY: 355)
        XCTAssertEqual(scroll.contentOffset.y, 255)
        layout(viewportY: 45, contentY: 300)
        XCTAssertEqual(scroll.contentOffset.y, 200)
        layout(viewportY: 45, contentY: 300)
        XCTAssertEqual(scroll.contentOffset.y, 200)
    }

    @MainActor
    func testRenderedSecondPassageStaysUnderFocalPointDuringReflowAndReversal() async throws {
        let coordinator = NativePinchScroll()
        let fixture = PinchLayoutFixture()
        let initial = expectation(description: "Initial passage layout")
        let expanded = expectation(description: "Expanded passage layout aligned")
        let reversed = expectation(description: "Reversed passage layout aligned")
        var frames: [String: CGRect] = [:]
        var expectedY: CGFloat?
        var expectedFraction: CGFloat = 0
        var stage = 0
        let view = PinchLayoutView(fixture: fixture, coordinator: coordinator) { updated in
            frames = updated
            guard let first = updated["first"], let second = updated["second"] else { return }
            if stage == 0 {
                stage = 1
                initial.fulfill()
            } else if let expectedY, abs(second.minY + expectedFraction * second.height - expectedY) < 1 {
                if stage == 1, abs(first.height - 180) < 0.000001, abs(second.height - 70) < 0.000001 {
                    stage = 2
                    expanded.fulfill()
                } else if stage == 2, abs(first.height - 80) < 0.000001, abs(second.height - 40) < 0.000001 {
                    stage = 3
                    reversed.fulfill()
                }
            }
        }

        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let previousWindow = scene.keyWindow
        let window = UIWindow(windowScene: scene)
        window.rootViewController = UIHostingController(rootView: view)
        window.makeKeyAndVisible()
        defer {
            window.isHidden = true
            previousWindow?.makeKey()
        }

        await fulfillment(of: [initial], timeout: 2)
        let scroll = try XCTUnwrap(coordinator.passage)
        let second = try XCTUnwrap(frames["second"])
        expectedFraction = 0.25
        let focalY = second.minY + second.height * expectedFraction
        expectedY = focalY
        coordinator.begin(at: CGPoint(x: second.midX, y: focalY), fallback: "first", topic: false)
        XCTAssertEqual(coordinator.anchor?.id, "second")
        let initialOffset = scroll.contentOffset.y

        fixture.progress = 1
        await fulfillment(of: [expanded], timeout: 2)
        let expandedSecond = try XCTUnwrap(frames["second"])
        let expandedOffset = scroll.contentOffset.y
        XCTAssertEqual(expandedOffset - initialOffset, 107.5, accuracy: 1)
        print("Pinch geometry: second passage \(second) → \(expandedSecond), offset \(initialOffset) → \(expandedOffset), focal y \(focalY)")

        fixture.progress = 0
        await fulfillment(of: [reversed], timeout: 2)
        XCTAssertEqual(scroll.contentOffset.y, initialOffset, accuracy: 1)
    }

    @MainActor
    private final class PinchLayoutFixture: ObservableObject {
        @Published var progress: Double = 0
    }

    private struct PinchLayoutView: View {
        @ObservedObject var fixture: PinchLayoutFixture
        let coordinator: NativePinchScroll
        let observe: ([String: CGRect]) -> Void
        @State private var position = ScrollPosition(idType: String.self)

        var body: some View {
            ScrollView {
                LazyVStack(spacing: 20) {
                    row("first", collapsed: 80, expanded: 180).id("first")
                    row("second", collapsed: 40, expanded: 70).id("second")
                    Color.clear.frame(height: 1000)
                }
                .scrollTargetLayout()
                .padding(20)
                .coordinateSpace(name: NativePinchFrames.contentSpace)
                .background(NativePinchScrollProbe(attach: { coordinator.passage = $0 }))
            }
            .scrollPosition($position, anchor: .top)
            .onPreferenceChange(NativePinchFrames.self) {
                coordinator.update($0, topic: false)
                observe($0.mapValues(\.viewport))
            }
            .coordinateSpace(name: NativePinchFrames.space)
        }

        private func row(_ id: String, collapsed: CGFloat, expanded: CGFloat) -> some View {
            ReadingLevelBlend(progress: fixture.progress) {
                Color.blue.frame(height: collapsed)
                Color.green.frame(height: expanded)
            }
            .nativePinchFrame(id)
        }
    }

    func testPinchPreviewClampsAndIgnoresInvalidMagnification() {
        let minimum = NativeReadingPinch(from: .key, magnification: 0.001)
        XCTAssertEqual(minimum.lower, .takeaway)
        XCTAssertEqual(minimum.upper, .takeaway)
        XCTAssertEqual(minimum.nearest, .takeaway)
        let maximum = NativeReadingPinch(from: .key, magnification: 100)
        XCTAssertEqual(maximum.lower, .brief)
        XCTAssertEqual(maximum.upper, .brief)
        XCTAssertEqual(maximum.nearest, .brief)

        for magnification in [0, -1, .infinity, .nan] {
            let invalid = NativeReadingPinch(from: .key, magnification: magnification)
            XCTAssertEqual(invalid.lower, .key)
            XCTAssertEqual(invalid.upper, .key)
            XCTAssertEqual(invalid.nearest, .key)
        }
    }

    private func fixture() throws -> NativeDocument { try NativeDocument(bytes: richFixture()) }

    private func richFixture() throws -> Data {
        try Data(contentsOf: XCTUnwrap(Bundle.main.url(forResource: "example-rich", withExtension: "json")))
    }

    private func temporaryDirectory() throws -> URL {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        return directory
    }

    private func gzipCompress(_ input: Data) throws -> Data {
        var stream = z_stream()
        guard deflateInit2_(&stream, Z_DEFAULT_COMPRESSION, Z_DEFLATED, 16 + MAX_WBITS, 8, Z_DEFAULT_STRATEGY,
                            ZLIB_VERSION, Int32(MemoryLayout<z_stream>.size)) == Z_OK else {
            throw ShareLinkError.offline
        }
        defer { deflateEnd(&stream) }
        var output = Data()
        let chunkSize = 16 * 1024
        var buffer = [UInt8](repeating: 0, count: chunkSize)
        var status: Int32 = Z_OK
        input.withUnsafeBytes { rawIn in
            guard let inPtr = rawIn.bindMemory(to: Bytef.self).baseAddress else { return }
            stream.next_in = UnsafeMutablePointer(mutating: inPtr)
            stream.avail_in = uInt(input.count)
            while status != Z_STREAM_END {
                let produced: Int = buffer.withUnsafeMutableBytes { rawOut in
                    guard let outPtr = rawOut.bindMemory(to: Bytef.self).baseAddress else { return 0 }
                    stream.next_out = outPtr
                    stream.avail_out = uInt(chunkSize)
                    status = deflate(&stream, Z_FINISH)
                    return chunkSize - Int(stream.avail_out)
                }
                if produced > 0 { output.append(buffer, count: produced) }
            }
        }
        return output
    }
}
