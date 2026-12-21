import XCTest

@testable import XCodeVaultCore

/// A unit test that omits `journal:` writes to `~/Library/Application Support/XCodeVault/journal.jsonl`.
/// That is the operator's History. Coverage tests for bounded I/O did exactly that on 2026-12-20:
/// eight `registered vault volume VAULT (U-cov)` lines landed in the real journal.
///
/// The compiler cannot require the argument — production call sites rely on the default. This
/// scan is the tripwire. A behavioural test that itself omitted `journal:` would leak again
/// while proving the leak.
final class JournalIsolationTests: XCTestCase {
    private func testsDirectory() -> URL {
        URL(fileURLWithPath: #filePath).deletingLastPathComponent()
    }

    /// Call sites whose default `Journal()` is the operator's file. `useDrive(` alone also matches
    /// the Plan action `.useDrive(diskID:…)`, which writes nothing.
    private static let verbs = [".register(", "DriveRegistration.useDrive(", "createBeforeOwnership("]

    func testMutatingVaultCallsInTestsNameTheJournalTheyWrite() throws {
        let dir = testsDirectory()
        let files = try FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil)
            .filter { $0.pathExtension == "swift" && $0.lastPathComponent != "JournalIsolationTests.swift" }
            .sorted { $0.lastPathComponent < $1.lastPathComponent }
        XCTAssertFalse(files.isEmpty, "positive control: the tests directory must be readable")

        var counts: [String: Int] = [:]
        var missing: [String] = []
        for file in files {
            let source = try String(contentsOf: file, encoding: .utf8)
            let found = Self.violations(in: source, file: file.lastPathComponent)
            for verb in Self.verbs { counts[verb, default: 0] += found.counts[verb, default: 0] }
            missing.append(contentsOf: found.missing)
        }

        for verb in Self.verbs {
            XCTAssertGreaterThan(
                counts[verb, default: 0], 0,
                "positive control: the scan must still see \(verb) — a total above zero can hide a missed verb")
        }
        XCTAssertEqual(missing, [], "these test calls write the operator's journal unless they pass an isolated journal: \(missing)")
    }

    func testTheScanRejectsARegisterThatOmitsTheJournal() {
        let source = "try registry.register(volume, isMountPoint: { _ in true }, volumeUUID: { _ in uuid })\n"
        let found = Self.violations(in: source, file: "Fixture.swift")
        XCTAssertEqual(found.missing.count, 1, "\(found.missing)")
    }

    func testTheScanRejectsJournalSpelledAsTheDefault() {
        let source = "try registry.register(volume, journal: Journal(), isMountPoint: { _ in true })\n"
        let found = Self.violations(in: source, file: "Fixture.swift")
        XCTAssertEqual(found.missing.count, 1, "\(found.missing)")
    }

    func testTheScanAcceptsAnExplicitJournalURL() {
        let source = "try registry.register(volume, journal: Journal(url: url), isMountPoint: { _ in true })\n"
        let found = Self.violations(in: source, file: "Fixture.swift")
        XCTAssertEqual(found.missing, [])
        XCTAssertEqual(found.counts[".register("], 1)
    }

    /// Successful register with an explicit journal must not mention this test's scratch path
    /// in the operator file. Byte-identity is too strong if the app or CLI appends meanwhile.
    func testASuccessfulRegisterDoesNotTouchTheOperatorsJournal() throws {
        let t = TempDir()
        let registry = VaultRegistry(url: URL(fileURLWithPath: t.path + "/volumes.json"))
        let journal = Journal(url: URL(fileURLWithPath: t.path + "/j.jsonl"))
        let uuid = "A1B2C3D4-E5F6-4A7B-8C9D-0E1F2A3B4C5D"
        let volume = Volume(
            deviceNode: "/dev/disk99s1", volumeName: "VAULT", volumeUUID: uuid, mountPoint: t.path, filesystemPersonality: "APFS",
            filesystemType: "apfs", isInternal: false, isRemovableMedia: false, isEjectable: true, busProtocol: "USB", isSolidState: true,
            isWritable: true, ownersEnabled: true, totalBytes: 10, freeBytes: 5, isBootVolume: false)
        _ = try registry.register(
            volume, journal: journal, isMountPoint: { _ in true }, volumeUUID: { _ in uuid }, host: { "mac1" })
        let after = String(data: FileManager.default.contents(atPath: Journal.defaultURL.path) ?? Data(), encoding: .utf8) ?? ""
        XCTAssertFalse(after.contains(t.path), "register must not append \(t.path) to \(Journal.defaultURL.path)")
        XCTAssertEqual(try journal.entries().filter { $0.summary.contains("registered vault volume") }.count, 1)
    }

    private struct Scan {
        var counts: [String: Int]
        var missing: [String]
    }

    private static func violations(in source: String, file: String) -> Scan {
        var counts: [String: Int] = [:]
        var missing: [String] = []
        for verb in verbs {
            var search = source.startIndex
            while let start = source.range(of: verb, range: search..<source.endIndex) {
                let afterVerb = start.upperBound
                let lineStart = source[..<start.lowerBound].lastIndex(of: "\n").map { source.index(after: $0) } ?? source.startIndex
                let lineEnd = source[start.lowerBound...].firstIndex(of: "\n") ?? source.endIndex
                let line = source[lineStart..<lineEnd]
                // Verb names stored as strings, and `func register(`, are not call sites.
                if line.contains("private static let verbs") || isDeclaration(linePrefix: source[lineStart..<start.lowerBound]) {
                    search = afterVerb
                    continue
                }
                guard let close = closingParen(in: source, openingAt: source.index(before: afterVerb)) else {
                    missing.append("\(file): unterminated \(verb)")
                    break
                }
                let args = source[afterVerb..<close]
                search = source.index(after: close)
                // Helper/client `register()` takes no volume and writes no vault journal.
                if args.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { continue }
                counts[verb, default: 0] += 1
                if !namesIsolatedJournal(args) {
                    let lineNumber = source[..<start.lowerBound].filter { $0 == "\n" }.count + 1
                    missing.append("\(file):\(lineNumber) \(verb)…)")
                }
            }
        }
        return Scan(counts: counts, missing: missing)
    }

    private static func isDeclaration(linePrefix: Substring) -> Bool {
        let trimmed = linePrefix.trimmingCharacters(in: .whitespaces)
        return trimmed.hasSuffix("func") || trimmed.hasSuffix("func ")
    }

    /// `journal:` is required, and `Journal()` / `Journal.init()` is the operator file.
    private static func namesIsolatedJournal(_ args: Substring) -> Bool {
        guard args.contains("journal:") else { return false }
        let collapsed = args.replacingOccurrences(of: " ", with: "")
        if collapsed.contains("journal:Journal()") { return false }
        if collapsed.contains("journal:Journal.init()") { return false }
        return true
    }

    private static func closingParen(in source: String, openingAt open: String.Index) -> String.Index? {
        var depth = 0
        var i = open
        while i < source.endIndex {
            let c = source[i]
            if c == "(" { depth += 1 }
            if c == ")" {
                depth -= 1
                if depth == 0 { return i }
            }
            i = source.index(after: i)
        }
        return nil
    }
}
