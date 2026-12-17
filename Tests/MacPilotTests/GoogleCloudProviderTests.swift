import XCTest
@testable import MacPilot

final class GoogleCloudProviderTests: XCTestCase {
    func testEndpointsUseGoogleCloudAndTheSelectedProject() throws {
        let global = try GoogleCloudConfig.Endpoint(project: "demo-cloud-123", location: "global")
        XCTAssertEqual(global.geminiURL.absoluteString,
                       "https://aiplatform.googleapis.com/v1/projects/demo-cloud-123/locations/global/endpoints/openapi/chat/completions")
        let regional = try GoogleCloudConfig.Endpoint(project: "demo-cloud-123", location: "us-east5")
        let (url, payload) = try AnthropicClient.googleCloudPayload(
            body: ["model": "claude-haiku-5-5", "stream": true, "messages": []], endpoint: regional
        )
        XCTAssertEqual(url.absoluteString,
                       "https://us-east5-aiplatform.googleapis.com/v1/projects/demo-cloud-123/locations/us-east5/publishers/anthropic/models/claude-haiku-5-5:streamRawPredict")
        XCTAssertEqual(payload["anthropic_version"] as? String, "vertex-2023-10-16")
        XCTAssertNil(payload["model"])
        let request = try regional.request(url: url, token: "fixture-token", body: payload)
        XCTAssertEqual(request.httpMethod, "POST")
        XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer fixture-token")
        XCTAssertEqual(request.value(forHTTPHeaderField: "X-Goog-User-Project"), "demo-cloud-123")
        XCTAssertThrowsError(try regional.claudeURL(model: "claude-test/../other", streaming: false))
        XCTAssertThrowsError(try GoogleCloudConfig.Endpoint(project: "demo-cloud-123", location: "evil.example"))
    }

    func testGeminiNormalizesModelAndReplaysToolSignatures() throws {
        let adapter = OpenAIAgentAdapter(model: "gemini-3.5-flash-lite", provider: .gemini)
        let cloud: [String: Any] = ["google": ["thought_signature": "fixture-signature"]]
        let message: [String: Any] = [
            "role": "assistant", "content": NSNull(),
            "tool_calls": [["id": "call-1", "type": "function", "extra_content": cloud,
                            "function": ["name": "system_status", "arguments": "{}"]]]
        ]
        let response = try adapter.normalizeToolCalls(["choices": [["message": message, "finish_reason": "tool_calls"]]])
        let call = try XCTUnwrap(response.calls.first)
        XCTAssertEqual(call.id, "call-1")
        XCTAssertEqual(response.stop, .toolUse)
        let body = adapter.body(system: "Test", messages: [
            .assistant(text: response.text, calls: response.calls, raw: response.raw),
            .toolResults([(call: call, result: AgentToolResult(content: "OK"))])
        ], tools: [])
        let payload = OpenAIClient.geminiPayload(body)
        XCTAssertEqual(payload["model"] as? String, "google/gemini-3.5-flash-lite")
        XCTAssertNil(payload["tools"])
        let messages = try XCTUnwrap(payload["messages"] as? [[String: Any]])
        let calls = try XCTUnwrap(messages[1]["tool_calls"] as? [[String: Any]])
        XCTAssertEqual(calls.first?["extra_content"] as? [String: [String: String]],
                       ["google": ["thought_signature": "fixture-signature"]])
        XCTAssertEqual(messages[2]["tool_call_id"] as? String, "call-1")
    }

    func testGoogleCloudProvidersAreKeylessAndAvailableIndependently() {
        XCTAssertFalse(AIProviderID.gemini.requiresAPIKey)
        XCTAssertFalse(AIProviderID.claudeGoogleCloud.requiresAPIKey)
        XCTAssertEqual(ProviderResolver.resolve(explicit: .gemini, preferred: nil, .init(gemini: true)), .use(.gemini))
        XCTAssertEqual(ProviderResolver.resolve(explicit: .claudeGoogleCloud, preferred: nil, .init(claudeGoogleCloud: true)), .use(.claudeGoogleCloud))
    }
}
