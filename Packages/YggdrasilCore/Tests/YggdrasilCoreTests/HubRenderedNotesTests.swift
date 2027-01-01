import XCTest
import Yams
@testable import YggdrasilCore

/// Notes as the hub's `app.heimdal.settings_notes.render_note` writes them, with shortened bodies.
final class HubRenderedNotesTests: XCTestCase {
    private static let interests = """
    ---
    artifact_class: heimdal_settings_note
    heimdal_note_kind: interests
    authority: control_state
    updated: '2027-01-01T03:40:06.364391Z'
    weights:
      alpha: 0.5
      release 2027: 1
    observed_signal:
      alpha: 3 mentions
    confidence:
      alpha: 0.1
    evidence:
      alpha:
      - '2027-01-01'
      - 'yes'
    decay:
      alpha:
        last_seen: '2027-01-01T03:40:06.364391Z'
        rate: 0.05
    ---

    # interests

    """

    private static let watchlist = """
    ---
    artifact_class: heimdal_settings_note
    heimdal_note_kind: watchlist
    authority: control_state
    updated: '2027-01-01T03:40:06.364391Z'
    watched:
    - projects/alpha
    - '2026-12-31'
    last_synced: '2027-01-01T03:40:06.364391Z'
    ---

    # watchlist

    """

    private static let never = """
    ---
    artifact_class: heimdal_settings_note
    heimdal_note_kind: never
    authority: control_state
    updated: '2027-01-01T03:40:06.364391Z'
    never:
    - 'it''s: private'
    - 'off'
    last_enforced: null
    ---

    # never

    """

    private static let settings = """
    ---
    artifact_class: heimdal_settings_note
    heimdal_note_kind: settings
    authority: control_state
    updated: '2027-01-01T03:40:06.364391Z'
    options:
      language: 'no'
      start: '2027-01-01'
    schema_version: '1'
    retention_window_days: 90
    last_enforced_at: '2027-01-01T03:40:06.364391Z'
    ---

    # settings

    """

    func testHubRenderedNotesRoundTripThroughAnEdit() throws {
        for source in [Self.interests, Self.watchlist, Self.never, Self.settings] {
            let document = try FrontmatterDocument.parse(source)
            XCTAssertEqual(try types(in: document.rendered()), try types(in: source))
        }

        var note = InterestsNote(document: try FrontmatterDocument.parse(Self.interests))
        note.setWeight(0.25, for: "beta")
        note.document.applyBifrostProvenance(writtenAt: "2027-01-01T04:00:00Z")
        let edited = note.document.rendered()

        let before = try types(in: Self.interests)
        var after = try types(in: edited)
        XCTAssertEqual(after.removeValue(forKey: "weights.beta"), "tag:yaml.org,2002:float 0.25")
        XCTAssertEqual(after.removeValue(forKey: "agent_provenance.author"), "tag:yaml.org,2002:str bifrost-ios")
        XCTAssertEqual(after.removeValue(forKey: "agent_provenance.origin"), "tag:yaml.org,2002:str direct-fs")
        XCTAssertNotNil(after.removeValue(forKey: "agent_provenance.written_at"))
        XCTAssertEqual(after, before)
        XCTAssertEqual(InterestsNote(document: try FrontmatterDocument.parse(edited)).weights.count, 3)
    }

    func testScalarTypesSurviveRoundTrip() throws {
        let source = """
        quoted_time: '2027-01-01T00:00:00Z'
        plain_time: 2027-01-01T00:00:00Z
        quoted_date: "2027-01-01"
        plain_date: 2027-01-01
        quoted_number: '007'
        plain_number: 007
        quoted_word: 'yes'
        plain_word: yes
        apostrophe: 'it''s: here'
        swedish: "\\xE5terkommande m\\xF6te"
        folded: a long text that Python breaks after eighty columns, because
          the dumper folds it
        text: ordinary words

        """
        let value = try YAMLCodec.parse(source)
        let rendered = YAMLCodec.serialize(value)
        XCTAssertEqual(try YAMLCodec.parse(rendered), value)
        XCTAssertTrue(rendered.contains("quoted_time: \"2027-01-01T00:00:00Z\"\n"))
        XCTAssertTrue(rendered.contains("plain_time: 2027-01-01T00:00:00Z\n"))
        XCTAssertTrue(rendered.contains("plain_number: 007\n"))
        XCTAssertTrue(rendered.contains("text: ordinary words\n"))
        XCTAssertEqual(value.mapValue?["plain_time"]?.stringValue, "2027-01-01T00:00:00Z")
        XCTAssertEqual(value.mapValue?["apostrophe"]?.stringValue, "it's: here")
        XCTAssertEqual(value.mapValue?["swedish"]?.stringValue, "återkommande möte")
        XCTAssertEqual(
            value.mapValue?["folded"]?.stringValue,
            "a long text that Python breaks after eighty columns, because the dumper folds it"
        )
    }

    /// Python needs a decimal point in a number with an exponent, and never accepts a raw tab.
    func testWrittenScalarsKeepTheirTypeInPython() throws {
        let map = YAMLMap([
            ("small", .double(0.00001)), ("large", .double(1e20)), ("tab", .string("a\tb")), ("code", .string("1e3"))
        ])
        XCTAssertEqual(
            YAMLCodec.serialize(.map(map)),
            "small: 1.0e-05\nlarge: 1.0e+20\ntab: \"a\\tb\"\ncode: \"1e3\"\n"
        )
        XCTAssertEqual(try YAMLCodec.parse("code: 1e3\n").mapValue?["code"], .plain("1e3"))
    }

    /// Every scalar's resolved type and text, keyed by its path.
    private func types(in text: String) throws -> [String: String] {
        let yaml = text.hasPrefix("---\n") ? text.components(separatedBy: "---\n")[1] : text
        var found: [String: String] = [:]
        func visit(_ node: Node, _ path: String) {
            switch node {
            case .scalar(let scalar):
                found[path] = "\(node.tag.rawValue) \(scalar.string)"
            case .mapping(let mapping):
                for (key, value) in mapping {
                    visit(value, path.isEmpty ? key.string ?? "?" : "\(path).\(key.string ?? "?")")
                }
            case .sequence(let sequence):
                for (index, value) in sequence.enumerated() { visit(value, "\(path)[\(index)]") }
            default:
                found[path] = "alias"
            }
        }
        visit(try XCTUnwrap(try Yams.compose(yaml: yaml)), "")
        return found
    }
}
