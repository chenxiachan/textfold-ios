import CryptoKit
import Foundation
import TextFoldAnnotations
import TextFoldNativeBlocks

struct NativeReadingState: Codable, Equatable, Sendable {
    var unitID: String?
    var level: ReadingLevel = .full
    var scale: Double = 1
    var language: String?
    var sentence: Int?
}

struct NativeEntry: Codable, Identifiable, Hashable, Sendable {
    let id: UUID
    let title: String
    let documentID: String
    var originalDocumentID: String?
    let importedAt: Date
    let digest: String
    var savedID: String?
    var name: String?
    var originalName: String?
    var isExample: Bool?

    var displayTitle: String { name ?? title }

    func matches(paperID: String) -> Bool {
        documentID == paperID || originalDocumentID == paperID
    }
}

struct OpenDocument: Sendable {
    let entry: NativeEntry
    let document: NativeDocument
    let richBlocks: TextFoldNativeDocument
    let directory: URL
    let original: URL?
    var state: NativeReadingState
    var notes: NotesStore {
        let accepted = Set([document.meta.id, document.meta.originalID, entry.originalDocumentID].compactMap { $0 })
        return NotesStore(documentDirectory: directory, paper: document.paper, acceptedPaperIDs: accepted)
    }
}

actor NativeLibrary {
    let root: URL

    init(root: URL) throws {
        self.root = root
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    static func applicationSupport() throws -> NativeLibrary {
        let support = try FileManager.default.url(for: .applicationSupportDirectory, in: .userDomainMask,
                                                  appropriateFor: nil, create: true)
        return try NativeLibrary(root: support.appendingPathComponent("TextFold Native", isDirectory: true))
    }

    func entries(inTrash: Bool = false) throws -> [NativeEntry] {
        let directories = try FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil,
                                                                       options: .skipsHiddenFiles)
        return try directories.filter { folder in
            UUID(uuidString: folder.lastPathComponent) != nil &&
            FileManager.default.fileExists(atPath: folder.appendingPathComponent(".trashed").path) == inTrash
        }.map { url in
            try read(NativeEntry.self, from: url.appendingPathComponent("entry.json"))
        }.sorted { $0.importedAt > $1.importedAt }
    }

    func setTrashed(_ id: UUID, _ trashed: Bool) throws {
        let marker = directory(id).appendingPathComponent(".trashed")
        guard FileManager.default.fileExists(atPath: directory(id).appendingPathComponent("entry.json").path) else {
            throw NativeError.missingDocument
        }
        if trashed {
            try Data().write(to: marker, options: .atomic)
        } else if FileManager.default.fileExists(atPath: marker.path) {
            try FileManager.default.removeItem(at: marker)
        }
    }

    func example() throws -> NativeEntry {
        if let hidden = try entries(inTrash: true).first(where: { $0.isExample == true }) { return hidden }
        if let example = try entries().first(where: { $0.isExample == true }) { return example }
        guard let rich = Bundle.main.url(forResource: "example-rich", withExtension: "json"),
              let source = Bundle.main.url(forResource: "example", withExtension: "md") else {
            throw NativeError.missingExample
        }
        return try install(rich: Data(contentsOf: rich), example: true, original: (source.lastPathComponent, source))
    }

    func importFile(_ url: URL, fileName: String? = nil) throws -> [NativeEntry] {
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        let isDirectory = try url.resourceValues(forKeys: [.isDirectoryKey]).isDirectory == true
        guard !isDirectory else { throw NativeError.invalidDocument }
        let name = fileName ?? url.lastPathComponent
        let bytes = try coordinatedRead(url)
        switch URL(fileURLWithPath: name).pathExtension.lowercased() {
        case "json":
            let raw = try PortableTextFoldDocument.convert(bytes) ?? bytes
            let cleaned = try PaperDataSanitizer.sanitize(raw, requireSaved: false)
            return [try install(rich: cleaned.json, savedID: cleaned.savedID,
                                originalDocumentID: cleaned.originalDocumentID, senderName: cleaned.senderName)]
        case "html", "htm", "xhtml":
            guard let embedded = NativeDocument.embeddedJSON(bytes) else { throw NativeError.invalidDocument }
            let cleaned = try PaperDataSanitizer.sanitize(embedded, requireSaved: true)
            return [try install(rich: cleaned.json, savedID: cleaned.savedID,
                                originalDocumentID: cleaned.originalDocumentID, senderName: cleaned.senderName)]
        default:
            throw NativeError.invalidDocument
        }
    }

    func importSharedHTML(_ html: Data, shareLink: URL? = nil) throws -> NativeEntry {
        guard let embedded = NativeDocument.embeddedJSON(html) else { throw NativeError.invalidDocument }
        let cleaned = try PaperDataSanitizer.sanitize(embedded, shareLink: shareLink, requireSaved: true)
        return try install(rich: cleaned.json, savedID: cleaned.savedID,
                           originalDocumentID: cleaned.originalDocumentID, senderName: cleaned.senderName)
    }

    func open(_ id: UUID) throws -> OpenDocument {
        let folder = directory(id)
        let entry = try read(NativeEntry.self, from: folder.appendingPathComponent("entry.json"))
        let bytes = try Data(contentsOf: folder.appendingPathComponent("document.json"))
        let document = try NativeDocument(bytes: bytes)
        let richBlocks = try TextFoldNativeDocument(data: bytes)
        let state: NativeReadingState
        do {
            state = try read(NativeReadingState.self, from: folder.appendingPathComponent("position.json"))
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile {
            state = NativeReadingState()
        }
        let original = entry.originalName.map { folder.appendingPathComponent("source", isDirectory: true).appendingPathComponent($0) }
        return OpenDocument(entry: entry, document: document, richBlocks: richBlocks, directory: folder, original: original, state: state)
    }

    func rename(_ id: UUID, to name: String) throws {
        let url = directory(id).appendingPathComponent("entry.json")
        var entry = try read(NativeEntry.self, from: url)
        let value = name.trimmingCharacters(in: .whitespacesAndNewlines)
        entry.name = value.isEmpty ? nil : value
        try JSONEncoder().encode(entry).write(to: url, options: .atomic)
    }

    func save(_ state: NativeReadingState, for id: UUID) throws {
        guard FileManager.default.fileExists(atPath: directory(id).path) else { throw NativeError.missingDocument }
        let url = directory(id).appendingPathComponent("position.json")
        try JSONEncoder().encode(state).write(to: url, options: .atomic)
    }

    func richExport(_ id: UUID) async throws -> Data {
        let open = try open(id)
        let bytes = try Data(contentsOf: open.directory.appendingPathComponent("document.json"))
        guard var payload = try JSONSerialization.jsonObject(with: bytes) as? [String: Any] else {
            throw NativeError.invalidDocument
        }
        let annotations = try await open.notes.load().notes
        payload["notes"] = try JSONSerialization.jsonObject(with: JSONEncoder().encode(annotations))
        return try JSONSerialization.data(withJSONObject: payload, options: [.prettyPrinted, .sortedKeys])
    }

    private func install(
        rich: Data, example: Bool = false, original: (String, URL)? = nil,
        savedID: String? = nil, originalDocumentID: String? = nil, senderName: String? = nil
    ) throws -> NativeEntry {
        let document = try NativeDocument(bytes: rich)
        let digest = SHA256.hash(data: rich).map { String(format: "%02x", $0) }.joined()
        func findExisting(in list: [NativeEntry]) -> NativeEntry? {
            if let savedID, let match = list.first(where: { entry in
                entry.savedID == savedID || entry.documentID == "shared-\(savedID)"
            }) {
                return match
            }
            return list.first(where: { entry in
                entry.digest == digest && (!example || entry.isExample == true)
            })
        }
        if let existing = findExisting(in: try entries(inTrash: false)) {
            return existing
        }
        if !example, let trashed = findExisting(in: try entries(inTrash: true)) {
            try setTrashed(trashed.id, false)
            return trashed
        }

        let originalName = original.map { URL(fileURLWithPath: $0.0).lastPathComponent }
        let entry = NativeEntry(
            id: UUID(),
            title: document.meta.title,
            documentID: document.meta.id,
            originalDocumentID: originalDocumentID ?? document.meta.originalID,
            importedAt: .now,
            digest: digest,
            savedID: savedID,
            name: senderName,
            originalName: originalName,
            isExample: example
        )
        let stage = root.appendingPathComponent("." + entry.id.uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: stage, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: stage) }
        try rich.write(to: stage.appendingPathComponent("document.json"))
        let initial = try document.embeddedNotes()
        try initial.json().write(to: stage.appendingPathComponent("notes.json"))
        try JSONEncoder().encode(entry).write(to: stage.appendingPathComponent("entry.json"))
        if let originalName, let original {
            let sourceDirectory = stage.appendingPathComponent("source", isDirectory: true)
            try FileManager.default.createDirectory(at: sourceDirectory, withIntermediateDirectories: false)
            try FileManager.default.copyItem(at: original.1, to: sourceDirectory.appendingPathComponent(originalName))
        } else if let pdf = document.pdf,
                  pdf.utf8.count <= (ShareLinkImporter.maxFileBytes * 4) / 3 + 4,
                  let data = Data(base64Encoded: pdf),
                  data.starts(with: Data("%PDF-".utf8)) {
            let sourceDirectory = stage.appendingPathComponent("source", isDirectory: true)
            try FileManager.default.createDirectory(at: sourceDirectory, withIntermediateDirectories: false)
            try data.write(to: sourceDirectory.appendingPathComponent("original.pdf"))
            var withPDF = entry
            withPDF.originalName = "original.pdf"
            try JSONEncoder().encode(withPDF).write(to: stage.appendingPathComponent("entry.json"), options: .atomic)
            try FileManager.default.moveItem(at: stage, to: directory(entry.id))
            return withPDF
        }
        try FileManager.default.moveItem(at: stage, to: directory(entry.id))
        return entry
    }

    private func coordinatedRead(_ url: URL) throws -> Data {
        let limit = ShareLinkImporter.maxFileBytes
        var failure: NSError?
        var data: Result<Data, Error>?
        NSFileCoordinator().coordinate(readingItemAt: url, options: [], error: &failure) { coordinated in
            data = Result {
                if let size = try? coordinated.resourceValues(forKeys: [.fileSizeKey]).fileSize, size > limit {
                    throw ShareLinkError.tooBig
                }
                let handle = try FileHandle(forReadingFrom: coordinated)
                defer { try? handle.close() }
                let bytes = try handle.read(upToCount: limit + 1) ?? Data()
                if bytes.count > limit { throw ShareLinkError.tooBig }
                return bytes
            }
        }
        if let failure { throw failure }
        guard let data else { throw NativeError.missingDocument }
        return try data.get()
    }

    private func directory(_ id: UUID) -> URL { root.appendingPathComponent(id.uuidString, isDirectory: true) }

    private func read<T: Decodable>(_ type: T.Type, from url: URL) throws -> T {
        try JSONDecoder().decode(type, from: Data(contentsOf: url))
    }
}

enum NativeTokens {
    private static let tokenPattern = try! NSRegularExpression(pattern: #"\s+|\$[^\s$][^$\r\n]*\$|[\p{L}\p{M}\p{N}]+(?:['’-][\p{L}\p{M}\p{N}]+)*|\X"#)

    static func tokenize(_ text: String) -> [[String: Any]] {
        var tokens: [[String: Any]] = []
        tokenPattern.enumerateMatches(in: text, range: NSRange(text.startIndex..., in: text)) { match, _, _ in
            guard let match, let range = Range(match.range, in: text) else { return }
            let piece = text[range]
            if piece.allSatisfy(\.isWhitespace) {
                if !tokens.isEmpty { tokens[tokens.count - 1]["s"] = 1 }
            } else if piece.count > 2, piece.first == "$", piece.last == "$" {
                tokens.append(["x": String(piece.dropFirst().dropLast())])
            } else {
                tokens.append(["t": String(piece)])
            }
        }
        return tokens
    }
}
