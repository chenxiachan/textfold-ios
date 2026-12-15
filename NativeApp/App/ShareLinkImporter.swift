import Foundation
import TextFoldNativeBlocks
import zlib

enum ShareLinkError: LocalizedError, Equatable {
    case invalidLink
    case gone
    case tooBig
    case offline

    var errorDescription: String? {
        switch self {
        case .invalidLink:
            "Enter a TextFold share link (https://textfold-share.openshelf-pub.workers.dev/s/…)."
        case .gone:
            "This shared link has expired or was removed."
        case .tooBig:
            "This shared document is too large to import."
        case .offline:
            "Couldn’t reach the TextFold share server. Check your connection and try again."
        }
    }
}

enum TextFoldURL: Equatable {
    case importShare(URL)
    case open(NativeReaderLink)

    private static let shareLinkPattern = try! NSRegularExpression(pattern: #"^https?://[^\s/?#@]+/s/[A-Za-z0-9]{16}$"#)

    init?(_ url: URL) {
        guard let parts = URLComponents(url: url, resolvingAgainstBaseURL: false),
              let scheme = parts.scheme?.lowercased(),
              parts.user == nil, parts.password == nil, parts.port == nil,
              ["", "/"].contains(parts.path) else { return nil }

        if scheme == "textfold", parts.host?.lowercased() == "import" {
            let links = (parts.queryItems ?? []).filter { $0.name == "link" }
            guard links.count == 1, let raw = links.first?.value,
                  Self.shareLinkPattern.firstMatch(in: raw, range: NSRange(raw.startIndex..., in: raw)) != nil,
                  let shareURL = URL(string: raw) else { return nil }
            self = .importShare(shareURL)
            return
        }

        if let openLink = NativeReaderLink(url) {
            self = .open(openLink)
            return
        }

        return nil
    }
}

struct ShareLinkImporter {
    typealias Loader = @Sendable (URLRequest, Int) async throws -> (Data, Int)

    static let defaultServer = "https://textfold-share.openshelf-pub.workers.dev"
    static let maxFileBytes = 25 * 1024 * 1024
    private static let sharePathPattern = try! NSRegularExpression(pattern: #"^/s/([A-Za-z0-9]{16})(?:/(?:file|view))?/?$"#)

    let server: String
    private let loader: Loader

    init(server: String = Self.defaultServer, loader: Loader? = nil) {
        self.server = server.hasSuffix("/") ? String(server.dropLast()) : server
        self.loader = loader ?? { try await Self.defaultLoad($0, maxBytes: $1) }
    }

    static func canonicalURL(for input: String, server: String = defaultServer) -> URL? {
        let base = server.hasSuffix("/") ? String(server.dropLast()) : server
        let trimmed = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.hasPrefix(base + "/s/") else { return nil }
        let suffix = String(trimmed.dropFirst(base.count))
        guard let match = sharePathPattern.firstMatch(in: suffix, range: NSRange(suffix.startIndex..., in: suffix)),
              let idRange = Range(match.range(at: 1), in: suffix) else { return nil }
        return URL(string: "\(base)/s/\(suffix[idRange])")
    }

    func fetch(_ input: String) async throws -> (html: Data, canonicalLink: URL) {
        guard let canonical = Self.canonicalURL(for: input, server: server),
              let fileURL = URL(string: canonical.absoluteString + "/file") else {
            throw ShareLinkError.invalidLink
        }
        var request = URLRequest(url: fileURL, timeoutInterval: 60)
        request.setValue("TextFold-iOS/0.1.0", forHTTPHeaderField: "User-Agent")
        request.setValue("gzip", forHTTPHeaderField: "Accept-Encoding")

        let (raw, status) = try await loader(request, Self.maxFileBytes)
        if status == 404 || status == 410 { throw ShareLinkError.gone }
        if status == 413 { throw ShareLinkError.tooBig }
        guard (200...299).contains(status) else { throw ShareLinkError.offline }

        let body = try Self.inflateIfGzip(raw, maxBytes: Self.maxFileBytes)
        guard body.count <= Self.maxFileBytes else { throw ShareLinkError.tooBig }
        return (body, canonical)
    }

    private static func defaultLoad(_ request: URLRequest, maxBytes: Int) async throws -> (Data, Int) {
        let delegate = SameOriginRedirectDelegate(expectedURL: request.url)
        let session = URLSession(configuration: .ephemeral, delegate: delegate, delegateQueue: nil)
        defer { session.invalidateAndCancel() }
        do {
            let (stream, response) = try await session.bytes(for: request)
            defer { stream.task.cancel() }
            guard let http = response as? HTTPURLResponse else { throw ShareLinkError.offline }
            if http.statusCode == 404 || http.statusCode == 410 { return (Data(), http.statusCode) }
            if http.statusCode == 413 { throw ShareLinkError.tooBig }
            guard (200...299).contains(http.statusCode) else { return (Data(), http.statusCode) }
            if response.expectedContentLength > Int64(maxBytes) { throw ShareLinkError.tooBig }
            var data = Data()
            if response.expectedContentLength > 0 {
                data.reserveCapacity(min(Int(response.expectedContentLength), maxBytes))
            }
            for try await byte in stream {
                if data.count >= maxBytes { throw ShareLinkError.tooBig }
                data.append(byte)
            }
            return (data, http.statusCode)
        } catch let error as ShareLinkError {
            throw error
        } catch {
            throw ShareLinkError.offline
        }
    }

    static func inflateIfGzip(_ data: Data, maxBytes: Int) throws -> Data {
        guard data.count >= 2, data[data.startIndex] == 0x1f, data[data.index(after: data.startIndex)] == 0x8b else {
            return data
        }
        var stream = z_stream()
        guard inflateInit2_(&stream, 16 + MAX_WBITS, ZLIB_VERSION, Int32(MemoryLayout<z_stream>.size)) == Z_OK else {
            throw ShareLinkError.offline
        }
        defer { inflateEnd(&stream) }

        var output = Data()
        let chunkSize = 64 * 1024
        var buffer = [UInt8](repeating: 0, count: chunkSize)
        var status: Int32 = Z_OK
        try data.withUnsafeBytes { rawInput in
            guard let baseAddress = rawInput.bindMemory(to: Bytef.self).baseAddress else { return }
            stream.next_in = UnsafeMutablePointer(mutating: baseAddress)
            stream.avail_in = uInt(data.count)
            while status == Z_OK {
                let produced: Int = buffer.withUnsafeMutableBytes { rawOut in
                    guard let outPtr = rawOut.bindMemory(to: Bytef.self).baseAddress else { return 0 }
                    stream.next_out = outPtr
                    stream.avail_out = uInt(chunkSize)
                    status = inflate(&stream, Z_NO_FLUSH)
                    return chunkSize - Int(stream.avail_out)
                }
                if produced > 0 {
                    if output.count + produced > maxBytes { throw ShareLinkError.tooBig }
                    output.append(buffer, count: produced)
                }
            }
        }
        guard status == Z_STREAM_END else { throw ShareLinkError.offline }
        return output
    }

    private final class SameOriginRedirectDelegate: NSObject, URLSessionTaskDelegate, Sendable {
        let scheme: String?
        let host: String?
        let port: Int?

        init(expectedURL: URL?) {
            scheme = expectedURL?.scheme?.lowercased()
            host = expectedURL?.host?.lowercased()
            port = expectedURL?.port
        }

        func urlSession(
            _ session: URLSession, task: URLSessionTask,
            willPerformHTTPRedirection response: HTTPURLResponse,
            newRequest request: URLRequest
        ) async -> URLRequest? {
            guard let next = request.url,
                  next.scheme?.lowercased() == scheme,
                  next.host?.lowercased() == host,
                  next.port == port else { return nil }
            return request
        }
    }
}

enum PaperDataSanitizer {
    struct Result {
        let json: Data
        let savedID: String?
        let originalDocumentID: String?
        let senderName: String?
    }

    // Matches textfold/received.py ADDRESS, WEB, PICTURE, saved ID, and textfold/store.py valid_id checks.
    static let addressKeys: Set<String> = [
        "abs_url", "html_url", "pdf_url", "url", "license", "href", "src", "link", "open", "pdfOpen"
    ]
    private static let savedPattern = try! NSRegularExpression(pattern: #"^[0-9a-f]{12}$"#)
    private static let arxivIDPattern = try! NSRegularExpression(pattern: #"^\d{4}\.\d{4,5}$"#)
    private static let importedIDPattern = try! NSRegularExpression(
        pattern: #"^(?:md-[a-z0-9]+(?:-[a-z0-9]+)*|pmc\d{4,9}|ppr\d{4,9}|(?:biorxiv|medrxiv)-[0-9.]{3,40}|wiki-[a-z][a-z-]{1,15}-\d{1,10}|gh-[a-z0-9-]{1,39}--[a-z0-9._-]{1,100}|(?:pdf|doc)-[0-9a-f]{16}|web-[a-z0-9-]{1,40}-[0-9a-f]{12}|shared-[0-9a-f]{12})$"#
    )
    private static let webPattern = try! NSRegularExpression(pattern: #"^https?://\S+$"#, options: .caseInsensitive)
    private static let picturePattern = try! NSRegularExpression(
        pattern: #"^data:image/(?:png|jpe?g|gif|webp|svg\+xml)[;,]"#,
        options: .caseInsensitive
    )

    static func isValidSavedID(_ value: String) -> Bool {
        savedPattern.firstMatch(in: value, range: NSRange(value.startIndex..., in: value)) != nil
    }

    static func isValidDocumentID(_ value: String) -> Bool {
        guard !value.isEmpty else { return false }
        let range = NSRange(value.startIndex..., in: value)
        if arxivIDPattern.firstMatch(in: value, range: range) != nil { return true }
        return value.count <= 80 && importedIDPattern.firstMatch(in: value, range: range) != nil
    }

    static func isWebAddress(_ value: String) -> Bool {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard webPattern.firstMatch(in: trimmed, range: NSRange(trimmed.startIndex..., in: trimmed)) != nil,
              let url = URL(string: trimmed),
              let scheme = url.scheme?.lowercased(), ["http", "https"].contains(scheme),
              let host = url.host, !host.isEmpty else { return false }
        return true
    }

    static func isPictureDataURI(_ value: String) -> Bool {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        return picturePattern.firstMatch(in: trimmed, range: NSRange(trimmed.startIndex..., in: trimmed)) != nil
    }

    static func sanitize(_ data: Data, shareLink: URL? = nil, requireSaved: Bool = false) throws -> Result {
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              (root["app"] as? Bool) != true,
              let meta = root["meta"] as? [String: Any],
              let title = meta["title"] as? String, !title.isEmpty,
              let rawID = meta["id"] as? String, !rawID.isEmpty,
              let units = root["units"] as? [String: Any],
              units.values.allSatisfy({ $0 is [String: Any] }),
              root["atoms"] is [String: Any],
              let chunks = root["chunks"] as? [[String: Any]],
              chunks.allSatisfy({ $0["id"] is String }),
              let blocks = root["blocks"] as? [Any], !blocks.isEmpty else {
            throw NativeError.invalidDocument
        }
        if let edges = root["edges"], !(edges is [Any]) { throw NativeError.invalidDocument }
        if let alias = root["alias"], !(alias is [String: Any]) { throw NativeError.invalidDocument }

        let savedID: String?
        if let rawSaved = root["saved"] as? String, !rawSaved.isEmpty {
            guard isValidSavedID(rawSaved) else { throw NativeError.invalidDocument }
            savedID = rawSaved
        } else if requireSaved {
            throw NativeError.invalidDocument
        } else {
            guard isValidDocumentID(rawID) else { throw NativeError.invalidDocument }
            savedID = nil
        }

        var cleaned: [String: Any] = [:]
        let sanitizeKeys = ["meta", "atoms", "units", "chunks", "blocks", "bib", "edges", "alias", "notes", "gone"]
        for key in sanitizeKeys {
            if let value = root[key] {
                cleaned[key] = sanitizeValue(value, key: key)
            }
        }
        if let savedID { cleaned["saved"] = savedID }
        if let pdf = root["pdf"] as? String, pdf.utf8.count <= (ShareLinkImporter.maxFileBytes * 4) / 3 + 4 {
            cleaned["pdf"] = pdf
        }
        if let pdfmap = root["pdfmap"] as? [String: Any] {
            cleaned["pdfmap"] = pdfmap
        }

        if let notes = cleaned["notes"] as? [Any] {
            cleaned["notes"] = notes.compactMap { item -> [String: Any]? in
                guard let dict = item as? [String: Any],
                      let id = dict["id"] as? String, id.hasPrefix("n-"),
                      dict["anchor"] is [String: Any] else { return nil }
                return dict
            }
        }

        var cleanMeta = cleaned["meta"] as? [String: Any] ?? [:]
        let senderName = (cleanMeta["name"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
        var originalDocumentID: String?
        if let savedID {
            let sharedID = "shared-\(savedID)"
            let previousShared = cleanMeta["shared"] as? [String: Any]
            let originalID: String
            if rawID.hasPrefix("shared-"),
               let previous = previousShared?["id"] as? String,
               isValidDocumentID(previous) {
                originalID = previous
            } else {
                originalID = rawID
            }
            if originalID != sharedID { originalDocumentID = originalID }
            cleanMeta["id"] = sharedID
            var sharedInfo: [String: Any] = ["id": originalID]
            if let shareLink, isWebAddress(shareLink.absoluteString) {
                sharedInfo["link"] = shareLink.absoluteString
            }
            cleanMeta["shared"] = sharedInfo
        } else if let previous = (cleanMeta["shared"] as? [String: Any])?["id"] as? String,
                  !previous.isEmpty, previous != rawID {
            originalDocumentID = previous
        }
        cleaned["meta"] = cleanMeta

        let encoded = try JSONSerialization.data(withJSONObject: cleaned, options: [.sortedKeys])
        return Result(
            json: encoded,
            savedID: savedID,
            originalDocumentID: originalDocumentID,
            senderName: senderName?.isEmpty == false ? senderName : nil
        )
    }

    private static func sanitizeValue(_ value: Any, key: String) -> Any {
        if let dict = value as? [String: Any] {
            var result: [String: Any] = [:]
            result.reserveCapacity(dict.count)
            for (childKey, childValue) in dict {
                result[childKey] = sanitizeValue(childValue, key: childKey)
            }
            return result
        }
        if let array = value as? [Any] {
            return array.map { sanitizeValue($0, key: key) }
        }
        if let text = value as? String {
            if addressKeys.contains(key), !text.isEmpty {
                let allowed = isWebAddress(text) || (key == "src" && isPictureDataURI(text))
                return allowed ? text.trimmingCharacters(in: .whitespacesAndNewlines) : ""
            }
            return TextFoldHTMLSanitizer.sanitize(text)
        }
        return value
    }
}
