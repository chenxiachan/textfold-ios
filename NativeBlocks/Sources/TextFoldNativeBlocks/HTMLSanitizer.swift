import Foundation
import libxml2

/// Swift port of TextFold's `textfold/latexml_safe.py` (`make_safe`).
///
/// Strips dangerous elements (`script`, `style`, `iframe`, `object`, `embed`, `form`, `base`,
/// `meta`, `link`, `frame`, `frameset`, `applet`), SVG SMIL `<animate>`/`<set>` targeting `href`/`src`,
/// `on*` event handler attributes, `javascript:`/`vbscript:` attribute values, non-image/non-plain-text
/// `data:` URLs in `href`/`xlink:href`/`src`, and risky CSS `style` declarations.
///
/// If nothing is removed or modified, returns the input string unchanged byte-for-byte.
public enum TextFoldHTMLSanitizer {
    private static let removedTags: Set<String> = [
        "script", "style", "iframe", "object", "embed", "form",
        "base", "meta", "link", "frame", "frameset", "applet",
    ]
    private static let urlAttrs: Set<String> = ["href", "xlink:href", "src"]
    private static let smilTags: Set<String> = ["animate", "set"]
    private static let voidTags: Set<String> = [
        "area", "base", "br", "col", "embed", "hr", "img", "input",
        "link", "meta", "param", "source", "track", "wbr",
    ]

    public static func sanitize(_ input: String) -> String {
        guard containsHTMLTag(input) else { return input }

        let bytes = Array(("<html><body>" + input + "</body></html>").utf8)
        let options = HTML_PARSE_NONET.rawValue | HTML_PARSE_NOERROR.rawValue
            | HTML_PARSE_NOWARNING.rawValue | HTML_PARSE_RECOVER.rawValue
        guard let count = Int32(exactly: bytes.count),
              let doc = bytes.withUnsafeBytes({
                  htmlReadMemory($0.baseAddress?.assumingMemoryBound(to: CChar.self), count, nil, "UTF-8", Int32(options))
              }) else {
            return input
        }
        defer { xmlFreeDoc(doc) }

        guard let root = xmlDocGetRootElement(doc),
              let body = findChild(named: "body", in: root) else {
            return input
        }

        var changed = false
        let serialized = serializeChildren(of: body, changed: &changed)
        return changed ? serialized : input
    }

    private static func containsHTMLTag(_ text: String) -> Bool {
        var sawLessThan = false
        for scalar in text.unicodeScalars {
            if sawLessThan {
                if (scalar >= "A" && scalar <= "Z") || (scalar >= "a" && scalar <= "z")
                    || scalar == "!" || scalar == "/" || scalar == "?" {
                    return true
                }
                sawLessThan = scalar == "<"
            } else if scalar == "<" {
                sawLessThan = true
            }
        }
        return false
    }

    private static func findChild(named target: String, in parent: xmlNodePtr) -> xmlNodePtr? {
        var child = parent.pointee.children
        while let node = child {
            if node.pointee.type == XML_ELEMENT_NODE,
               let name = node.pointee.name,
               String(cString: name).lowercased() == target {
                return node
            }
            child = node.pointee.next
        }
        return nil
    }

    private static func serializeChildren(of parent: xmlNodePtr, changed: inout Bool) -> String {
        var out = ""
        var child = parent.pointee.children
        while let node = child {
            serialize(node, into: &out, changed: &changed)
            child = node.pointee.next
        }
        return out
    }

    private static func serialize(_ node: xmlNodePtr, into out: inout String, changed: inout Bool) {
        switch node.pointee.type {
        case XML_TEXT_NODE, XML_CDATA_SECTION_NODE:
            if let content = node.pointee.content {
                out += escapeText(String(cString: content))
            }
        case XML_COMMENT_NODE:
            if let content = node.pointee.content {
                out += "<!--" + String(cString: content) + "-->"
            }
        case XML_ELEMENT_NODE:
            guard let rawName = node.pointee.name else { return }
            let tag = String(cString: rawName)
            let lowerTag = tag.lowercased()

            if removedTags.contains(lowerTag) {
                changed = true
                return
            }

            var attrs: [(name: String, value: String)] = []
            var prop = node.pointee.properties
            while let attr = prop {
                defer { prop = attr.pointee.next }
                guard let attrNamePtr = attr.pointee.name else { continue }
                let localName = String(cString: attrNamePtr)
                let qualifiedName: String
                if let ns = attr.pointee.ns, let prefix = ns.pointee.prefix {
                    qualifiedName = String(cString: prefix) + ":" + localName
                } else {
                    qualifiedName = localName
                }
                let rawValue: String
                if let valuePtr = xmlNodeListGetString(node.pointee.doc, attr.pointee.children, 1) {
                    rawValue = String(cString: valuePtr)
                    xmlFree(valuePtr)
                } else {
                    rawValue = ""
                }
                attrs.append((qualifiedName, rawValue))
            }

            if smilTags.contains(lowerTag),
               let targetAttr = attrs.first(where: { $0.name.lowercased() == "attributename" }) {
                let target = flatten(targetAttr.value).split(separator: ":").last.map(String.init) ?? ""
                if target == "href" || target == "src" {
                    changed = true
                    return
                }
            }

            var keptAttrs: [(name: String, value: String)] = []
            for (name, value) in attrs {
                let low = name.lowercased()
                let flat = flatten(value)
                if low.hasPrefix("on") {
                    changed = true
                    continue
                }
                if low == "style" {
                    let cleaned = cleanStyle(value)
                    if cleaned == nil {
                        changed = true
                        continue
                    }
                    if let cleaned, cleaned != value {
                        changed = true
                        keptAttrs.append((name, cleaned))
                    } else {
                        keptAttrs.append((name, value))
                    }
                    continue
                }
                if flat.hasPrefix("javascript:") || flat.hasPrefix("vbscript:") {
                    changed = true
                    continue
                }
                if urlAttrs.contains(low), flat.hasPrefix("data:"), !isSafeDataURI(flat) {
                    changed = true
                    continue
                }
                keptAttrs.append((name, value))
            }

            out += "<" + tag
            for (name, value) in keptAttrs {
                out += " \(name)=\"\(escapeAttribute(value))\""
            }
            out += ">"
            if !voidTags.contains(lowerTag) {
                out += serializeChildren(of: node, changed: &changed)
                out += "</\(tag)>"
            }
        default:
            changed = true
        }
    }

    private static func flatten(_ value: String) -> String {
        var result = ""
        result.reserveCapacity(value.count)
        for scalar in value.unicodeScalars {
            if scalar.value <= 0x20 || scalar.value == 0x7f { continue }
            result.unicodeScalars.append(scalar)
        }
        return result.lowercased()
    }

    private static func isSafeDataURI(_ flat: String) -> Bool {
        if flat.hasPrefix("data:image/") { return true }
        if flat.hasPrefix("data:text/plain;") || flat.hasPrefix("data:text/plain,") { return true }
        return false
    }

    static func cleanStyle(_ style: String) -> String? {
        var kept: [String] = []
        var dropped = false
        for decl in splitDeclarations(style) {
            let trimmed = decl.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.isEmpty { continue }
            let probe = unescapeCSS(stripCSSComments(trimmed))
            let flat = flatten(probe)
            if hasRiskyCSS(flat) || linksOut(flat) {
                dropped = true
            } else {
                kept.append(trimmed)
            }
        }
        if !dropped { return style }
        return kept.isEmpty ? nil : kept.joined(separator: "; ")
    }

    private static func splitDeclarations(_ style: String) -> [String] {
        var parts: [String] = []
        var current = ""
        var parenDepth = 0
        var quote: Character?
        var escaped = false
        for ch in style {
            if escaped {
                current.append(ch)
                escaped = false
                continue
            }
            if ch == "\\" {
                current.append(ch)
                escaped = true
                continue
            }
            if let q = quote {
                current.append(ch)
                if ch == q { quote = nil }
                continue
            }
            if ch == "\"" || ch == "'" {
                quote = ch
                current.append(ch)
            } else if ch == "(" {
                parenDepth += 1
                current.append(ch)
            } else if ch == ")" {
                parenDepth = max(0, parenDepth - 1)
                current.append(ch)
            } else if ch == ";", parenDepth == 0 {
                parts.append(current)
                current = ""
            } else {
                current.append(ch)
            }
        }
        parts.append(current)
        return parts
    }

    private static func stripCSSComments(_ text: String) -> String {
        var result = ""
        var i = text.startIndex
        while i < text.endIndex {
            let next = text.index(after: i)
            if text[i] == "/", next < text.endIndex, text[next] == "*" {
                if let close = text.range(of: "*/", range: text.index(after: next)..<text.endIndex) {
                    i = close.upperBound
                    continue
                } else {
                    break
                }
            }
            result.append(text[i])
            i = next
        }
        return result
    }

    private static func unescapeCSS(_ text: String) -> String {
        var result = ""
        var i = text.startIndex
        while i < text.endIndex {
            if text[i] == "\\" {
                let next = text.index(after: i)
                guard next < text.endIndex else {
                    result.append("\\")
                    break
                }
                if text[next].isHexDigit {
                    var end = next
                    var count = 0
                    while end < text.endIndex, count < 6, text[end].isHexDigit {
                        end = text.index(after: end)
                        count += 1
                    }
                    if let code = UInt32(text[next..<end], radix: 16),
                       code > 0, let scalar = UnicodeScalar(code) {
                        result.unicodeScalars.append(scalar)
                    }
                    if end < text.endIndex, text[end].isWhitespace {
                        i = text.index(after: end)
                    } else {
                        i = end
                    }
                } else {
                    result.append(text[next])
                    i = text.index(after: next)
                }
            } else {
                result.append(text[i])
                i = text.index(after: i)
            }
        }
        return result
    }

    private static func hasRiskyCSS(_ flat: String) -> Bool {
        flat.contains("expression(")
            || flat.contains("@import")
            || flat.contains("behavior:")
            || flat.contains("-moz-binding")
            || flat.contains("javascript:")
            || flat.contains("vbscript:")
    }

    private static func linksOut(_ flat: String) -> Bool {
        var searchStart = flat.startIndex
        while let match = flat.range(of: "url(", range: searchStart..<flat.endIndex) {
            var cursor = match.upperBound
            while cursor < flat.endIndex, flat[cursor] == "\"" || flat[cursor] == "'" {
                cursor = flat.index(after: cursor)
            }
            if cursor >= flat.endIndex || flat[cursor] != "#" {
                return true
            }
            searchStart = match.upperBound
        }
        return false
    }

    private static func escapeText(_ text: String) -> String {
        text.replacingOccurrences(of: "&", with: "&amp;")
            .replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;")
    }

    private static func escapeAttribute(_ text: String) -> String {
        escapeText(text).replacingOccurrences(of: "\"", with: "&quot;")
    }
}
