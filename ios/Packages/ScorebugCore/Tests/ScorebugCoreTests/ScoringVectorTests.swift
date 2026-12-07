import XCTest
@testable import ScorebugCore

/// Replays the shared scoring vectors in packages/protocol/test-vectors/scoring, the same
/// files apps/control-plane/test/scoring-vectors.test.ts replays against scoring.ts, so the
/// offline engine and the server agree after every step.
final class ScoringVectorTests: XCTestCase {
    private struct Expectation: Decodable, Equatable {
        var score: MatchScore
        var completedSets: [MatchSetResult]
        var status: MatchStatus
        var endReason: String?
        var historyDepth: Int
        var canUndo: Bool
        var pendingSetEnd: PendingSetEnd?
    }

    /// Rules as the vectors write them. Some are deliberately non-integral to prove scoring.ts
    /// rejects them; `MatchRules` is Int-typed, so those can never reach the Swift engine.
    private struct VectorRules: Decodable {
        var bestOf: Double
        var pointsToWin: Double
        var decidingPointsToWin: Double
        var winBy: Double
        var pointCap: Double?

        /// The equivalent `MatchRules`, or nil when any value is not an integer.
        var matchRules: MatchRules? {
            let values = [bestOf, pointsToWin, decidingPointsToWin, winBy] + (pointCap.map { [$0] } ?? [])
            guard values.allSatisfy({ $0.rounded() == $0 && abs($0) < 1e9 }) else { return nil }
            return MatchRules(bestOf: Int(bestOf), pointsToWin: Int(pointsToWin),
                              decidingPointsToWin: Int(decidingPointsToWin), winBy: Int(winBy),
                              pointCap: pointCap.map { Int($0) })
        }
    }

    private struct Step: Decodable {
        var op: MatchOperation
        var repeatCount: Int?
        var error: String?
        var expect: Expectation?

        private enum CodingKeys: String, CodingKey {
            case op, error, expect
            case repeatCount = "repeat"
        }
    }

    private struct Vector: Decodable {
        var name: String
        var rules: VectorRules
        var steps: [Step]
    }

    private struct VectorFile: Decodable {
        var vectors: [Vector]
    }

    private static var directory: URL {
        var url = URL(fileURLWithPath: #filePath)
        for _ in 0..<6 { url.deleteLastPathComponent() } // file, then five directories up to the repo root
        return url.appendingPathComponent("packages/protocol/test-vectors/scoring", isDirectory: true)
    }

    private func loadFiles() throws -> [(name: String, vectors: [Vector])] {
        let names = try FileManager.default.contentsOfDirectory(atPath: Self.directory.path)
            .filter { $0.hasSuffix(".json") }
            .sorted()
        return try names.map { name in
            let data = try Data(contentsOf: Self.directory.appendingPathComponent(name))
            do {
                return (name, try JSONDecoder().decode(VectorFile.self, from: data).vectors)
            } catch {
                XCTFail("\(name): \(error)")
                throw error
            }
        }
    }

    private func snapshot(_ state: ScoringState, rules: MatchRules) -> Expectation {
        Expectation(score: state.score, completedSets: state.completedSets, status: state.status,
                    endReason: state.endReason, historyDepth: state.history.count, canUndo: state.canUndo,
                    pendingSetEnd: ScoringEngine.pendingSetEnd(state, rules: rules))
    }

    private func errorCode(_ operation: MatchOperation, state: ScoringState, rules: MatchRules) -> String? {
        do {
            _ = try ScoringEngine.apply(operation, to: state, rules: rules)
            return nil
        } catch let error as ScoringError {
            return error.code
        } catch {
            XCTFail("unexpected error \(error)")
            return "\(error)"
        }
    }

    func testVectorSetIsComplete() throws {
        let files = try loadFiles()
        XCTAssertGreaterThanOrEqual(files.count, 7)
        let required = ["points", "caps", "deciding-set", "undo", "overrides", "end-match", "rules"].map { "\($0).json" }
        for name in required {
            let vectors = files.first { $0.name == name }?.vectors
            XCTAssertNotNil(vectors, "missing \(name)")
            XCTAssertFalse(vectors?.isEmpty ?? true, "\(name) has no vectors")
        }
        let all = files.flatMap(\.vectors)
        XCTAssertGreaterThanOrEqual(all.count, 40)
        XCTAssertEqual(Set(all.map(\.name)).count, all.count, "vector names are unique")
        for vector in all {
            XCTAssertFalse(vector.steps.isEmpty, vector.name)
            for (index, step) in vector.steps.enumerated() {
                if step.error == nil {
                    XCTAssertNotNil(step.expect, "\(vector.name) step \(index)")
                } else {
                    XCTAssertEqual(step.repeatCount ?? 1, 1, "\(vector.name) step \(index)")
                }
            }
        }
    }

    /// `Expectation` ignores unknown keys when decoding, so a field the TypeScript runner adds
    /// to `expect` later would otherwise go unchecked here.
    func testEveryExpectationHasExactlyTheCheckedFields() throws {
        let keys: Set = ["score", "completedSets", "status", "endReason", "historyDepth", "canUndo", "pendingSetEnd"]
        var checked = 0
        for file in try loadFiles() {
            let data = try Data(contentsOf: Self.directory.appendingPathComponent(file.name))
            let root = try XCTUnwrap(try JSONSerialization.jsonObject(with: data) as? [String: Any], file.name)
            let vectors = try XCTUnwrap(root["vectors"] as? [[String: Any]], file.name)
            for vector in vectors {
                let name = vector["name"] as? String ?? "?"
                for (index, step) in (vector["steps"] as? [[String: Any]] ?? []).enumerated() {
                    guard let expect = step["expect"] else { continue }
                    let object = try XCTUnwrap(expect as? [String: Any], "\(file.name) \(name) step \(index)")
                    XCTAssertEqual(Set(object.keys), keys, "\(file.name) \(name) step \(index)")
                    checked += 1
                }
            }
        }
        XCTAssertGreaterThan(checked, 0)
    }

    func testJSTrimmedStripsExactlyTheECMAScriptWhitespace() {
        let stripped: [UInt32] = Array(0x09...0x0D) + [0x20, 0xA0, 0x1680] + Array(0x2000...0x200A)
            + [0x2028, 0x2029, 0x202F, 0x205F, 0x3000, 0xFEFF]
        XCTAssertEqual(stripped.count, 25)
        for value in stripped {
            let space = String(Character(Unicode.Scalar(value)!))
            XCTAssertEqual(ScoringEngine.jsTrimmed(space + "a" + space + "b" + space), "a" + space + "b",
                           String(format: "U+%04X", value))
            XCTAssertEqual(ScoringEngine.jsTrimmed(space + space), "", String(format: "U+%04X", value))
        }
        for value: UInt32 in [0x85, 0x180E, 0x200B] {
            let kept = String(Character(Unicode.Scalar(value)!))
            XCTAssertEqual(ScoringEngine.jsTrimmed(kept + "a" + kept), kept + "a" + kept, String(format: "U+%04X", value))
        }
    }

    func testEngineReplaysEveryVector() throws {
        var replayed = 0
        for file in try loadFiles() {
            for vector in file.vectors {
                let label = "\(file.name) \(vector.name)"
                replayed += 1
                guard let rules = vector.rules.matchRules else {
                    // Non-integral rules cannot exist on the client; the server must reject them.
                    XCTAssertFalse(vector.steps.isEmpty, label)
                    for (index, step) in vector.steps.enumerated() {
                        XCTAssertEqual(step.error, "invalid_rules", "\(label) step \(index)")
                    }
                    continue
                }
                var state = ScoringState.initial
                for (index, step) in vector.steps.enumerated() {
                    let context = "\(label) step \(index)"
                    if let expected = step.error {
                        // ScoringState is a value type, so a rejected operation cannot change `state`.
                        XCTAssertEqual(errorCode(step.op, state: state, rules: rules), expected, context)
                        continue
                    }
                    do {
                        for _ in 0..<(step.repeatCount ?? 1) {
                            state = try ScoringEngine.apply(step.op, to: state, rules: rules)
                        }
                    } catch {
                        XCTFail("\(context): unexpected \(error)")
                        break
                    }
                    XCTAssertEqual(snapshot(state, rules: rules), step.expect, context)
                }
            }
        }
        XCTAssertGreaterThanOrEqual(replayed, 40)
    }

    private let standardRules = MatchRules(bestOf: 3, pointsToWin: 25, decidingPointsToWin: 15, winBy: 2, pointCap: nil)

    func testTakeOverLeavesAnActiveMatchUnchanged() throws {
        var state = try ScoringEngine.apply(.awardPoint(side: .home), to: .initial, rules: standardRules)
        state = try ScoringEngine.apply(.awardPoint(side: .away), to: state, rules: standardRules)
        XCTAssertEqual(try ScoringEngine.apply(.takeOver, to: state, rules: standardRules), state)
    }

    func testTakeOverOnAnEndedMatchIsMatchEnded() throws {
        let ended = try ScoringEngine.apply(.endMatch(reason: "rain"), to: .initial, rules: standardRules)
        XCTAssertThrowsError(try ScoringEngine.apply(.takeOver, to: ended, rules: standardRules)) { error in
            XCTAssertEqual(error as? ScoringError, ScoringError(code: "match_ended"))
        }
    }

    func testStartMatchLeavesTheScoreUnchanged() throws {
        let state = try ScoringEngine.apply(.awardPoint(side: .away), to: .initial, rules: standardRules)
        XCTAssertEqual(try ScoringEngine.apply(.startMatch, to: state, rules: standardRules), state)
        XCTAssertEqual(try ScoringEngine.apply(.startMatch, to: .initial, rules: standardRules), .initial)
    }

    func testStartMatchOnAnEndedMatchIsMatchEnded() throws {
        let ended = try ScoringEngine.apply(.endMatch(reason: "rain"), to: .initial, rules: standardRules)
        XCTAssertThrowsError(try ScoringEngine.apply(.startMatch, to: ended, rules: standardRules)) { error in
            XCTAssertEqual(error as? ScoringError, ScoringError(code: "match_ended"))
        }
    }
}
