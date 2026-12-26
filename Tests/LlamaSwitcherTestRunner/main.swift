import Foundation

struct TestFailure: Error, CustomStringConvertible {
    let message: String
    var description: String { message }
}

func expect(
    _ condition: @autoclosure () -> Bool,
    _ message: String = "Assertion failed",
    file: String = #fileID,
    line: Int = #line
) throws {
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
            TestSuite(name: "SwitcherStoreTests", run: runSwitcherStoreTests)
        ]

        var passed = 0
        for suite in suites {
            do {
                try await suite.run()
                print("PASS \(suite.name)")
                passed += 1
            } catch {
                fputs("FAIL \(suite.name): \(error)\n", stderr)
                exit(1)
            }
        }
        print("ALL PASS (\(passed)/\(suites.count) suites)")
    }
}
