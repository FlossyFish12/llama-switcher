import Foundation

struct TestFailure: Error, CustomStringConvertible {
    let message: String
    var description: String { message }
}

final class AssertionCounter: @unchecked Sendable {
    static let shared = AssertionCounter()
    private let lock = NSLock()
    private var total = 0

    func increment() {
        lock.lock()
        total += 1
        lock.unlock()
    }

    var count: Int {
        lock.lock()
        defer { lock.unlock() }
        return total
    }
}

func expect(
    _ condition: @autoclosure () -> Bool,
    _ message: String = "Assertion failed",
    file: String = #fileID,
    line: Int = #line
) throws {
    AssertionCounter.shared.increment()
    if !condition() {
        throw TestFailure(message: "\(file):\(line) — \(message)")
    }
}

func expectEqual<T: Equatable>(
    _ actual: T,
    _ expected: T,
    _ label: String = "",
    file: String = #fileID,
    line: Int = #line
) throws {
    AssertionCounter.shared.increment()
    if actual != expected {
        let prefix = label.isEmpty ? "" : "\(label): "
        throw TestFailure(message: "\(file):\(line) — \(prefix)expected \(expected), got \(actual)")
    }
}

struct TestSuite {
    let name: String
    let run: @Sendable () async throws -> Void
}

@main
struct RunnerMain {
    static func main() async {
        let suites: [TestSuite] = [
            TestSuite(name: "ModelsAndFormattingTests", run: runModelsAndFormattingTests),
            TestSuite(name: "SSEParserTests", run: runSSEParserTests),
            TestSuite(name: "GatewayClientTests", run: runGatewayClientTests),
            TestSuite(name: "SwitcherStoreTests", run: runSwitcherStoreTests),
            TestSuite(name: "MultiGroupAndPeerTests", run: runMultiGroupAndPeerTests)
        ]

        var passed = 0
        for suite in suites {
            let before = AssertionCounter.shared.count
            do {
                try await suite.run()
                let checks = AssertionCounter.shared.count - before
                print("PASS \(suite.name) (\(checks) assertions)")
                passed += 1
            } catch {
                fputs("FAIL \(suite.name): \(error)\n", stderr)
                exit(1)
            }
        }
        print("ALL PASS (\(passed)/\(suites.count) suites, \(AssertionCounter.shared.count) assertions)")
    }
}
