import XCTest
@testable import MacPilot

final class ChatGPTProviderTests: XCTestCase {
    @MainActor
    func testLoopbackIgnoresWrongPathAndState() async throws {
        let receiver = LoopbackReceiver(path: "/auth/callback", state: "expected", serviceName: "ChatGPT")
        let redirect = try await receiver.waitForRedirect(timeout: 5) { port in
            Task {
                for (path, status) in [
                    ("/wrong?state=expected&code=invalid", 404),
                    ("/auth/callback?state=wrong&code=invalid", 404),
                    ("/auth/callback?state=expected&state=expected&code=invalid", 404),
                    ("/auth/callback?state=expected&code=correct%2Fcode&client_id=issued", 200)
                ] {
                    do {
                        let url = try XCTUnwrap(URL(string: "http://127.0.0.1:\(port)" + path))
                        let (_, response) = try await URLSession.shared.data(from: url)
                        XCTAssertEqual((response as? HTTPURLResponse)?.statusCode, status)
                    } catch {
                        XCTFail(error.localizedDescription)
                        break
                    }
                }
            }
            return true
        }
        XCTAssertEqual(redirect, ["state": "expected", "code": "correct/code", "client_id": "issued"])
    }

    func testChatGPTProviderCanBeChosenWithoutAnAPIKey() {
        XCTAssertFalse(AIProviderID.chatGPT.requiresAPIKey)
        XCTAssertTrue(AIProviderID.chatGPT.isExternal)
        XCTAssertEqual(ProviderResolver.resolve(explicit: nil, preferred: nil, .init(chatGPT: true)), .use(.chatGPT))
    }

    func testResponsesToolCallRoundTripKeepsCallIDsAndEncryptedReasoning() throws {
        let adapter = ChatGPTAgentAdapter(model: "test")
        let response = try adapter.normalizeToolCalls([
            "output": [
                ["type": "reasoning", "id": "rs_1", "encrypted_content": "encrypted"],
                ["type": "function_call", "call_id": "call_1", "name": "system_status", "namespace": "macpilot", "arguments": "{}"]
            ],
            "usage": ["input_tokens": 21, "output_tokens": 8]
        ])
        let call = try XCTUnwrap(response.calls.first)
        XCTAssertEqual(response.stop, .toolUse)
        XCTAssertEqual(response.inputTokens, 21)
        XCTAssertEqual(call.id, "call_1")
        XCTAssertEqual(call.name, "system_status")
        let input = ChatGPTAgentAdapter.input([
            .user("Show system status"),
            .assistant(text: response.text, calls: response.calls, raw: response.raw),
            .toolResults([(call, AgentToolResult(content: "OK"))])
        ])
        XCTAssertEqual(input.count, 4)
        XCTAssertEqual(input[1]["encrypted_content"] as? String, "encrypted")
        XCTAssertEqual(input[2]["call_id"] as? String, "call_1")
        XCTAssertEqual(input[3]["type"] as? String, "function_call_output")
        XCTAssertEqual(input[3]["call_id"] as? String, "call_1")
        let spec = AgentToolSpec(name: "system_status", description: "Read status", properties: [:], required: [])
        let tools = ChatGPTAgentAdapter.tools([spec])
        XCTAssertEqual(tools.first?["type"] as? String, "namespace")
        XCTAssertEqual((tools.first?["tools"] as? [[String: Any]])?.first?["name"] as? String, "system_status")
    }
}
