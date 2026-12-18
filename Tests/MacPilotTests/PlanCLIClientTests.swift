import XCTest
@testable import MacPilot

final class PlanCLIClientTests: XCTestCase {
    func testPromptUsesStandardInput() async {
        let prompt = Data("Private chat text\n".utf8)
        let result = await Shell.run("/bin/cat", [], input: prompt)
        XCTAssertTrue(result.ok)
        XCTAssertEqual(result.stdout, String(decoding: prompt, as: UTF8.self))
    }
}
