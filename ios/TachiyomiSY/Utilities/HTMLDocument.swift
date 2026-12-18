import Foundation

/// Minimal HTML DOM used by the HTML-scraping sources (a Swift stand-in for
/// Jsoup in the Android extensions). It parses tags into a tree and supports the
/// simple descendant queries the sources need.
final class HTMLNode {
    let tag: String
    var attributes: [String: String]
    var children: [HTMLNode] = []
    var ownText: [String] = []

    init(tag: String, attributes: [String: String] = [:]) {
        self.tag = tag
        self.attributes = attributes
    }

    var classes: [String] {
        (attributes["class"] ?? "").split(whereSeparator: \.isWhitespace).map(String.init)
    }

    func attr(_ name: String) -> String? {
        attributes[name]
    }

    var textContent: String {
        Self.collapse((ownText + children.map(\.textContent)).joined(separator: " "))
    }

    /// Text directly inside this element, excluding child elements.
    var ownTextContent: String {
        Self.collapse(ownText.joined(separator: " "))
    }

    /// Finds descendants matching the given criteria (self is not included,
    /// mirroring `Element.select`).
    func findAll(
        tag: String? = nil,
        id: String? = nil,
        classes: [String] = [],
        attribute: String? = nil,
        attributeValue: String? = nil
    ) -> [HTMLNode] {
        var results: [HTMLNode] = []
        for child in children {
            if child.matches(tag: tag, id: id, classes: classes, attribute: attribute, attributeValue: attributeValue) {
                results.append(child)
            }
            results.append(contentsOf: child.findAll(tag: tag, id: id, classes: classes, attribute: attribute, attributeValue: attributeValue))
        }
        return results
    }

    func first(
        tag: String? = nil,
        id: String? = nil,
        classes: [String] = [],
        attribute: String? = nil,
        attributeValue: String? = nil
    ) -> HTMLNode? {
        findAll(tag: tag, id: id, classes: classes, attribute: attribute, attributeValue: attributeValue).first
    }

    private func matches(
        tag: String?,
        id: String?,
        classes: [String],
        attribute: String?,
        attributeValue: String?
    ) -> Bool {
        if let tag, self.tag != tag { return false }
        if let id, attributes["id"] != id { return false }
        for expected in classes where !self.classes.contains(expected) { return false }
        if let attribute, attributes[attribute] == nil { return false }
        if let attribute, let attributeValue, attributes[attribute] != attributeValue { return false }
        return true
    }

    private static func collapse(_ text: String) -> String {
        text.decodedHTMLEntities
            .components(separatedBy: .whitespacesAndNewlines)
            .filter { !$0.isEmpty }
            .joined(separator: " ")
    }
}

enum HTMLDocument {
    private static let voidTags: Set<String> = [
        "area", "base", "br", "col", "embed", "hr", "img", "input",
        "link", "meta", "param", "source", "track", "wbr",
    ]

    private static let tagRegex = try! NSRegularExpression(
        pattern: #"<([a-zA-Z][a-zA-Z0-9-]*)((?:\s+[^<>]*?)?)\s*(/?)>"#,
        options: []
    )
    private static let closeRegex = try! NSRegularExpression(
        pattern: #"</\s*([a-zA-Z][a-zA-Z0-9-]*)\s*>"#,
        options: []
    )
    private static let attributeRegex = try! NSRegularExpression(
        pattern: #"([a-zA-Z_:][-a-zA-Z0-9_:.]*)(?:\s*=\s*(?:"([^"]*)"|'([^']*)'|([^\s"'=<>`]+)))?"#,
        options: []
    )

    static func parse(_ html: String) -> HTMLNode {
        let root = HTMLNode(tag: "#document")
        var stack: [HTMLNode] = [root]
        let ns = html as NSString
        var position = 0

        while position < ns.length {
            let searchRange = NSRange(location: position, length: ns.length - position)
            let openMatch = tagRegex.firstMatch(in: html, options: [], range: searchRange)?.range
            let closeMatch = closeRegex.firstMatch(in: html, options: [], range: searchRange)?.range

            let next: (range: NSRange, closing: Bool)?
            if let open = openMatch, let close = closeMatch {
                next = open.location <= close.location ? (open, false) : (close, true)
            } else if let open = openMatch {
                next = (open, false)
            } else if let close = closeMatch {
                next = (close, true)
            } else {
                next = nil
            }
            guard let next else {
                appendText(ns.substring(from: position), to: stack.last)
                break
            }

            if next.range.location > position {
                appendText(ns.substring(with: NSRange(location: position, length: next.range.location - position)), to: stack.last)
            }

            if next.closing {
                let match = closeRegex.firstMatch(in: html, options: [], range: next.range)!
                let tag = ns.substring(with: match.range(at: 1)).lowercased()
                if let index = stack.lastIndex(where: { $0.tag == tag }), index > 0 {
                    stack.removeSubrange(index...)
                }
                position = next.range.location + next.range.length
                continue
            }

            let match = tagRegex.firstMatch(in: html, options: [], range: next.range)!
            let tag = ns.substring(with: match.range(at: 1)).lowercased()
            let attributes = parseAttributes(ns.substring(with: match.range(at: 2)))
            let selfClosing = ns.substring(with: match.range(at: 3)) == "/"

            // Skip comments/doctype/scripts' raw contents.
            if tag == "script" || tag == "style" {
                let closing = "</\(tag)"
                let afterOpen = next.range.location + next.range.length
                let remaining = NSRange(location: afterOpen, length: ns.length - afterOpen)
                let closingRange = ns.range(of: closing, options: .caseInsensitive, range: remaining)
                if closingRange.location != NSNotFound {
                    let afterClose = closingRange.location + closingRange.length
                    let gt = ns.range(of: ">", options: [], range: NSRange(location: afterClose, length: ns.length - afterClose))
                    position = gt.location != NSNotFound ? gt.location + gt.length : ns.length
                } else {
                    position = ns.length
                }
                continue
            }

            let node = HTMLNode(tag: tag, attributes: attributes)
            stack.last?.children.append(node)
            if !selfClosing && !voidTags.contains(tag) {
                stack.append(node)
            }
            position = next.range.location + next.range.length
        }
        return root
    }

    private static func appendText(_ text: String, to node: HTMLNode?) {
        guard let node, !text.isEmpty else { return }
        node.ownText.append(text)
    }

    private static func parseAttributes(_ raw: String) -> [String: String] {
        var attributes: [String: String] = [:]
        let ns = raw as NSString
        for match in attributeRegex.matches(in: raw, options: [], range: NSRange(location: 0, length: ns.length)) {
            let name = ns.substring(with: match.range(at: 1)).lowercased()
            for group in 2 ... 4 where match.range(at: group).location != NSNotFound {
                attributes[name] = ns.substring(with: match.range(at: group))
                break
            }
            if attributes[name] == nil { attributes[name] = "" }
        }
        return attributes
    }
}

extension String {
    var decodedHTMLEntities: String {
        var result = self
        let entities = ["&amp;": "&", "&lt;": "<", "&gt;": ">", "&quot;": "\"", "&#39;": "'", "&apos;": "'", "&nbsp;": " "]
        for (entity, replacement) in entities {
            result = result.replacingOccurrences(of: entity, with: replacement, options: .caseInsensitive)
        }
        return result
    }
}
