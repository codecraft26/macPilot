import Foundation

struct ChatGPTClient: ChatProvider {
    private static let baseURL = URL(string: "https://api.openai.com/v1")!
    static let automaticModel = "automatic"

    func listModels() async throws -> [String] {
        let registration = ChatGPTAccount.activeRegistration
        let token = try await ChatGPTAccount.shared.accessToken()
        let models = try await listModels(token: token)
        try Self.checkRegistration(registration)
        return models
    }

    private func listModels(token: String) async throws -> [String] {
        let request = Self.request("models", token: token)
        let (data, response) = try await HTTPSupport.session.data(for: request)
        try Self.checkAuthorization(response)
        try HTTPSupport.ensureOK(response, data: data, provider: .chatGPT)
        guard let catalog = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let models = catalog["models"] as? [[String: Any]] else { throw AIError.invalidResponse }
        return models.compactMap { $0["visibility"] as? String == "list" ? $0["slug"] as? String : nil }
    }

    func stream(model: String, system: String?, turns: [ChatTurn]) -> AsyncThrowingStream<StreamChunk, Error> {
        HTTPSupport.makeStream { continuation in
            let input = turns.map { ["role": $0.role.rawValue, "content": $0.content] }
            let response = try await complete(model: model, system: system, input: input, onText: { continuation.yield(.text($0)) })
            let usage = Self.usage(from: response)
            continuation.yield(.usage(input: usage.input, output: usage.output))
        }
    }

    func complete(model: String, system: String?, input: [[String: Any]], tools: [[String: Any]] = [],
                  registration: String? = ChatGPTAccount.activeRegistration,
                  onText: ((String) -> Void)? = nil) async throws -> [String: Any] {
        guard Prefs.isEnabled(.chatGPT) else { throw AIError.providerDisabled(.chatGPT) }
        try Self.checkRegistration(registration)
        let token = try await ChatGPTAccount.shared.accessToken()
        let selected: String
        if model == Self.automaticModel {
            guard let first = try await listModels(token: token).first else {
                throw AIError.stream("Your ChatGPT plan returned no available models. Check plan usage in ChatGPT settings.")
            }
            selected = first
        } else {
            selected = model
        }
        var body: [String: Any] = ["model": selected, "input": input, "store": false, "stream": true]
        if let system, !system.isEmpty { body["instructions"] = system }
        if !tools.isEmpty {
            body["tools"] = tools
            body["include"] = ["reasoning.encrypted_content"]
        }
        var request = Self.request("responses", token: token)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("text/event-stream", forHTTPHeaderField: "Accept")
        request.httpBody = try JSONSerialization.data(withJSONObject: body)
        try Self.checkRegistration(registration)
        let (bytes, response) = try await HTTPSupport.session.bytes(for: request)
        try Self.checkAuthorization(response)
        try await HTTPSupport.ensureOK(response, bytes: bytes, provider: .chatGPT)
        for try await line in bytes.lines {
            try Task.checkCancellation()
            guard let payload = SSE.payload(fromLine: line), let event = SSE.json(payload) else { continue }
            try Self.checkRegistration(registration)
            switch event["type"] as? String {
            case "response.output_text.delta", "response.refusal.delta":
                if let delta = event["delta"] as? String { onText?(delta) }
            case "response.completed":
                guard let output = event["response"] as? [String: Any] else { throw AIError.invalidResponse }
                return output
            case "response.incomplete":
                throw AIError.stream("ChatGPT stopped before completing its response.")
            case "response.failed", "error":
                let body = event["response"] as? [String: Any]
                let error = body?["error"] as? [String: Any] ?? event
                switch error["code"] as? String {
                case "subscription_sharing_usage_limit_exceeded":
                    throw AIError.stream("ChatGPT plan usage limit reached. Review Manage usage in Settings → Providers.")
                case "subscription_sharing_usage_unavailable":
                    throw AIError.stream("ChatGPT plan usage is unavailable. Check your plan and app access in ChatGPT settings.")
                default:
                    throw AIError.stream(error["message"] as? String ?? "ChatGPT could not complete the response.")
                }
            default: break
            }
        }
        throw AIError.stream("The ChatGPT connection ended before the response was complete.")
    }

    static func usage(from response: [String: Any]) -> (input: Int, output: Int) {
        let usage = response["usage"] as? [String: Any]
        return (usage?["input_tokens"] as? Int ?? 0, usage?["output_tokens"] as? Int ?? 0)
    }

    private static func request(_ path: String, token: String) -> URLRequest {
        var request = URLRequest(url: baseURL.appendingPathComponent(path))
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        return request
    }

    private static func checkRegistration(_ registration: String?) throws {
        guard registration == ChatGPTAccount.activeRegistration else {
            throw AIError.stream("The ChatGPT account changed. Retry with the selected account.")
        }
    }

    private static func checkAuthorization(_ response: URLResponse) throws {
        switch (response as? HTTPURLResponse)?.statusCode {
        case 401: throw AIError.stream("ChatGPT authorization expired. Reconnect in Settings → Providers.")
        case 429: throw AIError.stream("ChatGPT is limiting requests. Review Manage usage in Settings → Providers.")
        default: break
        }
    }
}

struct ChatGPTAgentAdapter: AgentModelAdapter {
    let model: String
    let provider: AIProviderID = .chatGPT
    private let registration = ChatGPTAccount.activeRegistration

    var capabilities: AgentCapabilities {
        AgentCapabilities(toolCalling: true, parallelToolCalls: true, isLocal: false, vision: true)
    }

    func generate(system: String, messages: [AgentMessage], tools: [AgentToolSpec]) async throws -> AgentModelResponse {
        let response = try await ChatGPTClient().complete(model: model, system: system, input: Self.input(messages),
                                                          tools: Self.tools(tools), registration: registration)
        return try normalizeToolCalls(response)
    }

    static func input(_ messages: [AgentMessage]) -> [[String: Any]] {
        messages.flatMap { message -> [[String: Any]] in
            switch message {
            case .user(let text):
                return [["role": "user", "content": text]]
            case .assistant(let text, _, let raw):
                if let items = raw as? [[String: Any]] { return items }
                return [["role": "assistant", "content": text]]
            case .toolResults(let results):
                return results.map { item in
                    let text = (item.result.isError ? "ERROR: " : "") + item.result.content
                    var content: [[String: Any]] = [["type": "input_text", "text": text]]
                    if let image = item.result.image {
                        content.append(["type": "input_image", "detail": "auto",
                                        "image_url": "data:image/jpeg;base64," + image.base64EncodedString()])
                    }
                    return ["type": "function_call_output", "call_id": item.call.id, "output": content]
                }
            }
        }
    }

    static func tools(_ specs: [AgentToolSpec]) -> [[String: Any]] {
        guard !specs.isEmpty else { return [] }
        let functions = specs.map { spec -> [String: Any] in
            ["type": "function", "name": spec.name, "description": spec.description,
             "parameters": spec.schema, "strict": false]
        }
        return [["type": "namespace", "name": "macpilot", "description": "MacPilot tools", "tools": functions]]
    }

    func normalizeToolCalls(_ response: [String: Any]) throws -> AgentModelResponse {
        guard let items = response["output"] as? [[String: Any]] else { throw AIError.invalidResponse }
        var calls: [AgentToolCall] = []
        var text: [String] = []
        var refused = false
        var replay: [[String: Any]] = []
        for item in items {
            switch item["type"] as? String {
            case "function_call":
                guard let name = item["name"] as? String, let id = item["call_id"] as? String,
                      let arguments = item["arguments"] as? String else { throw AIError.invalidResponse }
                calls.append(AgentToolCall(id: id, name: name, arguments: AgentAdapters.parseArguments(arguments),
                                           rawArguments: arguments))
                replay.append(item)
            case "message":
                let content = item["content"] as? [[String: Any]] ?? []
                text += content.compactMap { $0["type"] as? String == "output_text" ? $0["text"] as? String : nil }
                refused = refused || content.contains { $0["type"] as? String == "refusal" }
                replay.append(item)
            case "reasoning":
                // Reasoning items use an encrypted payload and require their original ID.
                if item["encrypted_content"] != nil { replay.append(item) }
            default: break
            }
        }
        let usage = ChatGPTClient.usage(from: response)
        return AgentModelResponse(text: text.joined(separator: "\n"), calls: calls,
                                  inputTokens: usage.input, outputTokens: usage.output,
                                  stop: refused ? .refusal : (calls.isEmpty ? .done : .toolUse), raw: replay)
    }

    func estimateCost(inputTokens: Int, outputTokens: Int) -> Double { 0 }
}
