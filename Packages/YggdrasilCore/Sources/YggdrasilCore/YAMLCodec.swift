import Foundation
import Yams

/// Parses and serializes the constrained YAML subset used by the `_heimdal/**`
/// note substrate: nested block mappings, block sequences, sequences of
/// mappings, flow scalars, and flow collections (`[a, b]` / `{a: 1}`).
///
/// This is intentionally not a general-purpose YAML engine. The note files it
/// reads are produced by Python's `yaml.safe_dump` (block style, 2-space
/// indent) or by this codec itself, so the subset below is sufficient and its
/// boundaries are known.
public enum YAMLCodec {
    public enum CodecError: Error, Equatable {
        case malformedLine(String)
        case unexpectedEnd
        case semanticMismatch
    }

    private struct Line {
        let indent: Int
        let content: String
    }

    // MARK: Parsing

    public static func parse(_ text: String) throws -> YAMLValue {
        let rawLines = text.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        var lines: [Line] = []
        for raw in rawLines {
            if raw.trimmingCharacters(in: .whitespaces).isEmpty { continue }
            let trimmedLeading = raw.drop { $0 == " " }
            let indent = raw.count - trimmedLeading.count
            let content = String(trimmedLeading)
            if content.hasPrefix("#") { continue }
            lines.append(Line(indent: indent, content: content))
        }
        guard !lines.isEmpty else { return .map(YAMLMap()) }
        var index = 0
        let (value, _) = try parseBlock(lines, &index, indent: lines[0].indent)
        guard index == lines.count else {
            throw CodecError.malformedLine(lines[index].content)
        }
        guard YAMLSemanticComparator.equivalent(text, serialize(value)) else {
            throw CodecError.semanticMismatch
        }
        return value
    }

    private static func parseBlock(_ lines: [Line], _ index: inout Int, indent: Int) throws -> (YAMLValue, Int) {
        guard index < lines.count else { return (.null, index) }
        if lines[index].content.hasPrefix("-") {
            return (try parseSequence(lines, &index, indent: indent), index)
        }
        return (try parseMapping(lines, &index, indent: indent), index)
    }

    private static func parseSequence(_ lines: [Line], _ index: inout Int, indent: Int) throws -> YAMLValue {
        var items: [YAMLValue] = []
        while index < lines.count, lines[index].indent == indent, isSequenceMarker(lines[index].content) {
            let content = lines[index].content
            let after = content == "-" ? "" : String(content.dropFirst(2))
            if after.isEmpty {
                index += 1
                guard index < lines.count, lines[index].indent > indent else {
                    items.append(.null)
                    continue
                }
                let (value, _) = try parseBlock(lines, &index, indent: lines[index].indent)
                items.append(value)
            } else if isMapEntry(after) {
                // "- key: value" starts a mapping item; continuation keys are
                // indented to align under the content following "- " (indent + 2).
                let itemIndent = indent + 2
                var synthetic: [Line] = [Line(indent: itemIndent, content: after)]
                index += 1
                while index < lines.count, lines[index].indent > indent {
                    synthetic.append(lines[index])
                    index += 1
                }
                var synthIndex = 0
                let map = try parseMapping(synthetic, &synthIndex, indent: itemIndent)
                guard synthIndex == synthetic.count else {
                    throw CodecError.malformedLine(synthetic[synthIndex].content)
                }
                items.append(map)
            } else {
                index += 1
                items.append(try parseScalar(continuation(of: after, lines, &index, indent: indent)))
            }
        }
        return .array(items)
    }

    private static func parseMapping(_ lines: [Line], _ index: inout Int, indent: Int) throws -> YAMLValue {
        var map = YAMLMap()
        while index < lines.count, lines[index].indent == indent, !lines[index].content.hasPrefix("-") {
            let content = lines[index].content
            guard let colon = topLevelColon(content) else {
                throw CodecError.malformedLine(content)
            }
            let key = unquote(String(content[content.startIndex..<colon]).trimmingCharacters(in: .whitespaces))
            guard map[key] == nil else {
                throw CodecError.malformedLine("duplicate key: \(key)")
            }
            let rest = String(content[content.index(after: colon)...]).trimmingCharacters(in: .whitespaces)
            if rest.isEmpty {
                index += 1
                if index < lines.count, lines[index].indent > indent {
                    let (value, _) = try parseBlock(lines, &index, indent: lines[index].indent)
                    map[key] = value
                } else if index < lines.count, lines[index].indent == indent,
                          isSequenceMarker(lines[index].content) {
                    // Python's `yaml.safe_dump` does not indent a list under its key.
                    map[key] = try parseSequence(lines, &index, indent: indent)
                } else {
                    map[key] = .null
                }
            } else {
                index += 1
                map[key] = try parseScalar(continuation(of: rest, lines, &index, indent: indent))
            }
        }
        return .map(map)
    }

    /// A scalar together with the more deeply indented lines that Python folds a long one onto.
    private static func continuation(
        of scalar: String, _ lines: [Line], _ index: inout Int, indent: Int
    ) -> String {
        let isBlockScalar = scalar.hasPrefix("|") || scalar.hasPrefix(">")
        var text = scalar
        while !isBlockScalar, index < lines.count, lines[index].indent > indent {
            text += "\n " + lines[index].content
            index += 1
        }
        return text
    }

    private static func isMapEntry(_ text: String) -> Bool {
        guard let colon = topLevelColon(text) else { return false }
        let valueStart = text.index(after: colon)
        return valueStart == text.endIndex || text[valueStart].isWhitespace
    }

    private static func isSequenceMarker(_ content: String) -> Bool {
        content == "-" || content.hasPrefix("- ")
    }

    /// Finds the ':' that separates a key from its value, ignoring colons
    /// inside quoted scalars.
    private static func topLevelColon(_ text: String) -> String.Index? {
        var inSingle = false
        var inDouble = false
        var index = text.startIndex
        while index < text.endIndex {
            let char = text[index]
            if char == "'" && !inDouble { inSingle.toggle() }
            if char == "\"" && !inSingle { inDouble.toggle() }
            if char == ":" && !inSingle && !inDouble {
                let nextIndex = text.index(after: index)
                if nextIndex == text.endIndex || text[nextIndex] == " " {
                    return index
                }
            }
            index = text.index(after: index)
        }
        return nil
    }

    private static func parseScalar(_ raw: String) throws -> YAMLValue {
        let text = raw.trimmingCharacters(in: .whitespaces)
        if text.hasPrefix("[") && text.hasSuffix("]") {
            let inner = String(text.dropFirst().dropLast())
            let parts = splitFlow(inner)
            return .array(try parts.map { try parseScalar($0) })
        }
        if text.hasPrefix("{") && text.hasSuffix("}") {
            let inner = String(text.dropFirst().dropLast())
            return try parseFlowMapping(inner)
        }
        if text.isEmpty || text == "~" || text == "null" || text == "Null" || text == "NULL" {
            return .null
        }
        if text == "true" || text == "True" || text == "TRUE" { return .bool(true) }
        if text == "false" || text == "False" || text == "FALSE" { return .bool(false) }
        if (text.hasPrefix("\"") && text.hasSuffix("\"")) || (text.hasPrefix("'") && text.hasSuffix("'")) {
            return .string(unquote(text))
        }
        if let numericValue = parseNumericScalar(text) { return numericValue }
        // A scalar YAML reads differently from its spelling (an inline comment, say) stays a
        // string, so the semantic comparison refuses the document instead of rewriting it.
        guard let scalar = resolvedScalar(text) else { return .string(text) }
        if text.contains("\n") { return .string(scalar.text) }
        guard scalar.text == text else { return .string(text) }
        return scalar.isString ? .string(text) : .plain(text)
    }

    private static func parseFlowMapping(_ text: String) throws -> YAMLValue {
        var map = YAMLMap()
        for part in splitFlow(text) {
            if let colon = topLevelColon(part) {
                let key = unquote(
                    String(part[part.startIndex..<colon]).trimmingCharacters(in: .whitespaces)
                )
                guard map[key] == nil else {
                    throw CodecError.malformedLine("duplicate key: \(key)")
                }
                let value = String(part[part.index(after: colon)...])
                    .trimmingCharacters(in: .whitespaces)
                map[key] = try parseScalar(value)
            } else {
                let key = unquote(part.trimmingCharacters(in: .whitespaces))
                guard !key.isEmpty, map[key] == nil else {
                    throw CodecError.malformedLine(part)
                }
                map[key] = .null
            }
        }
        return .map(map)
    }

    private static func parseNumericScalar(_ text: String) -> YAMLValue? {
        // Preserve a leading-zero scalar as text. Parsing it as an Int would
        // discard the spelling on write and can change a note field that this
        // client does not own.
        guard !hasLeadingZeroInteger(text) else { return nil }
        if let intValue = Int(text) { return .int(intValue) }
        // Python reads `1e3` as text, so a number without a decimal point keeps its spelling.
        if text.contains("."), let node = try? Yams.compose(yaml: text),
           node.tag.rawValue == Tag.Name.float.rawValue,
           let doubleValue = node.float {
            return .double(doubleValue)
        }
        return nil
    }

    private static func hasLeadingZeroInteger(_ text: String) -> Bool {
        guard text.count > 1, text.first == "0" else { return false }
        return text.dropFirst().allSatisfy(\.isNumber)
    }

    private static func splitFlow(_ text: String) -> [String] {
        guard !text.trimmingCharacters(in: .whitespaces).isEmpty else { return [] }
        var parts: [String] = []
        var depth = 0
        var inSingle = false
        var inDouble = false
        var current = ""
        for char in text {
            if char == "'" && !inDouble { inSingle.toggle() }
            if char == "\"" && !inSingle { inDouble.toggle() }
            if !inSingle && !inDouble {
                if char == "[" || char == "{" { depth += 1 }
                if char == "]" || char == "}" { depth -= 1 }
                if char == "," && depth == 0 {
                    parts.append(current.trimmingCharacters(in: .whitespaces))
                    current = ""
                    continue
                }
            }
            current.append(char)
        }
        if !current.trimmingCharacters(in: .whitespaces).isEmpty {
            parts.append(current.trimmingCharacters(in: .whitespaces))
        }
        return parts
    }

    /// Decodes a quoted scalar: YAML escapes, doubled apostrophes and folded lines.
    private static func unquote(_ text: String) -> String {
        guard text.count >= 2, let quote = text.first, quote == "\"" || quote == "'", text.last == quote else {
            return text
        }
        return resolvedScalar(text)?.text ?? text
    }
}

private enum YAMLSemanticComparator {
    static func equivalent(_ source: String, _ rendered: String) -> Bool {
        do {
            guard let sourceNode = try Yams.compose(yaml: source),
                  let renderedNode = try Yams.compose(yaml: rendered) else {
                return false
            }
            return equivalent(sourceNode, renderedNode)
        } catch {
            return false
        }
    }

    private static func equivalent(_ source: Node, _ rendered: Node) -> Bool {
        guard source.tag == rendered.tag else { return false }
        switch (source, rendered) {
        case (.scalar(let sourceScalar), .scalar(let renderedScalar)):
            return equivalentScalars(source, sourceScalar, rendered, renderedScalar)
        case (.sequence(let sourceItems), .sequence(let renderedItems)):
            return sourceItems.count == renderedItems.count
                && zip(sourceItems, renderedItems).allSatisfy(equivalent)
        case (.mapping(let sourcePairs), .mapping(let renderedPairs)):
            return equivalentMappings(sourcePairs, renderedPairs)
        default:
            return false
        }
    }

    private static func equivalentScalars(
        _ source: Node,
        _ sourceScalar: Node.Scalar,
        _ rendered: Node,
        _ renderedScalar: Node.Scalar
    ) -> Bool {
        switch source.tag.rawValue {
        case Tag.Name.null.rawValue:
            return source.null != nil && rendered.null != nil
        case Tag.Name.bool.rawValue:
            return source.bool == rendered.bool
        case Tag.Name.int.rawValue:
            return source.int == rendered.int
        case Tag.Name.float.rawValue:
            return equivalentFloats(source.float, rendered.float)
        default:
            return sourceScalar.string == renderedScalar.string
        }
    }

    private static func equivalentFloats(_ source: Double?, _ rendered: Double?) -> Bool {
        guard let source, let rendered else { return false }
        return source == rendered || (source.isNaN && rendered.isNaN)
    }

    private static func equivalentMappings(
        _ source: Node.Mapping,
        _ rendered: Node.Mapping
    ) -> Bool {
        source.count == rendered.count
            && zip(source, rendered).allSatisfy { sourcePair, renderedPair in
                equivalent(sourcePair.key, renderedPair.key)
                    && equivalent(sourcePair.value, renderedPair.value)
            }
    }
}
