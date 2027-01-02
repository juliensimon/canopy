import Foundation
import Network

/// A model for tests, on this Mac only. It asks for one shell command, then
/// says it is done. Speaks Anthropic Messages, OpenAI Responses and OpenAI Chat
/// Completions, which covers the five agents.
///
/// Every request uses 1000 tokens of input, 600 of them cached, and 50 of
/// output, 20 of them reasoning, so each agent's bookkeeping can be recognised.
final class FakeModelServer: @unchecked Sendable {
    static let command = "env > variables-of-tool.txt; echo tool-ran > made-by-tool.txt && cat made-by-tool.txt"
    static let answer = "ALL DONE after the tool."

    private let listener: NWListener
    private let queue = DispatchQueue(label: "fake-model")
    private let lock = NSLock()
    private var _conversations: [String] = []
    private var _signIns: Set<String> = []

    /// The messages of each streamed request, as sent.
    var conversations: [String] { lock.withLock { _conversations } }
    /// What the requests were signed in with.
    var signIns: Set<String> { lock.withLock { _signIns } }
    var url: String { "http://127.0.0.1:\(listener.port?.rawValue ?? 0)" }

    init() async throws {
        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
        listener = try NWListener(using: parameters)
        listener.newConnectionHandler = { [weak self, queue] connection in
            connection.start(queue: queue)
            self?.read(connection, Data())
        }
        await withCheckedContinuation { (ready: CheckedContinuation<Void, Never>) in
            listener.stateUpdateHandler = { [listener] state in
                guard case .ready = state else { return }
                listener.stateUpdateHandler = nil
                ready.resume()
            }
            listener.start(queue: queue)
        }
    }

    func stop() { listener.cancel() }

    // MARK: - HTTP

    private func read(_ connection: NWConnection, _ buffer: Data) {
        if let end = buffer.range(of: Data("\r\n\r\n".utf8)) {
            let head = String(decoding: buffer[..<end.lowerBound], as: UTF8.self).components(separatedBy: "\r\n")
            let length = head.first { $0.lowercased().hasPrefix("content-length:") }
                .flatMap { Int($0.dropFirst(15).trimmingCharacters(in: .whitespaces)) } ?? 0
            let body = buffer[end.upperBound...]
            if body.count >= length {
                let request = head[0].split(separator: " ").map(String.init)
                if let line = head.first(where: { $0.lowercased().hasPrefix("authorization:") }) {
                    _ = lock.withLock { _signIns.insert(line.dropFirst(14).trimmingCharacters(in: .whitespaces)) }
                }
                let (type, content) = reply(request[1], (try? JSONSerialization.jsonObject(with: body.prefix(length))) as? [String: Any] ?? [:])
                let answer = Data("HTTP/1.1 200 OK\r\nContent-Type: \(type)\r\nContent-Length: \(content.count)\r\n\r\n".utf8)
                connection.send(content: request[0] == "HEAD" ? answer : answer + content, completion: .idempotent)
                return read(connection, Data(body.dropFirst(length)))
            }
        }
        connection.receive(minimumIncompleteLength: 1, maximumLength: 1 << 20) { [weak self] data, _, isOver, error in
            guard let data, !isOver || !data.isEmpty, error == nil else { return connection.cancel() }
            self?.read(connection, buffer + data)
        }
    }

    private func json(_ value: Any) -> String {
        String(decoding: (try? JSONSerialization.data(withJSONObject: value, options: .sortedKeys)) ?? Data(), as: UTF8.self)
    }

    // MARK: - The model

    private func reply(_ target: String, _ request: [String: Any]) -> (type: String, Data) {
        let path = target.split(separator: "?").first.map(String.init) ?? target
        let model = request["model"] as? String ?? "fake-model"
        let id = UUID().uuidString.prefix(8).lowercased()
        func plain(_ value: Any) -> (String, Data) { ("application/json", Data(json(value).utf8)) }

        guard !request.isEmpty else { return plain(["object": "list", "data": [["id": "fake-model", "object": "model"]]]) }
        if path.hasSuffix("count_tokens") { return plain(["input_tokens": 10]) }
        guard request["stream"] as? Bool == true else {
            if path.hasSuffix("/messages") {
                return plain(["id": "msg_\(id)", "type": "message", "role": "assistant", "model": model, "content": [["type": "text", "text": "title"]],
                              "stop_reason": "end_turn", "usage": ["input_tokens": 7, "output_tokens": 3]])
            }
            return plain(["id": "c\(id)", "object": "chat.completion", "model": model,
                          "choices": [["index": 0, "message": ["role": "assistant", "content": "title"], "finish_reason": "stop"]],
                          "usage": ["prompt_tokens": 7, "completion_tokens": 3, "total_tokens": 10]])
        }

        let messages = json(request["messages"] ?? request["input"] ?? [])
        lock.withLock { _conversations.append(messages) }
        let isDone = ["\"tool_result\"", "\"function_call_output\"", "\"role\":\"tool\""].contains { messages.contains($0) }
        let tool = isDone ? nil : shellTool(request["tools"] as? [[String: Any]] ?? [])
        let text = isDone ? Self.answer : "HELLO with no tool."
        let events: [[String: Any]]
        if path.hasSuffix("/messages") {
            events = anthropic(model, id, text, tool)
        } else if path.hasSuffix("/responses") {
            events = responses(model, id, text, tool)
        } else {
            events = chat(model, id, text, tool)
        }
        let isNamed = !path.hasSuffix("/completions")
        var stream = events.map { (isNamed ? "event: \($0["type"] ?? "")\n" : "") + "data: \(json($0))\n\n" }.joined()
        if !isNamed { stream += "data: [DONE]\n\n" }
        return ("text/event-stream", Data(stream.utf8))
    }

    /// The agent's tool for running commands, and arguments it accepts.
    private func shellTool(_ tools: [[String: Any]]) -> (name: String, arguments: String)? {
        func function(_ tool: [String: Any]) -> [String: Any] { tool["function"] as? [String: Any] ?? tool }
        for name in ["Bash", "bash", "exec_command", "shell_command", "shell"] {
            guard let tool = tools.map(function).first(where: { $0["name"] as? String == name }) else { continue }
            let schema = tool["input_schema"] as? [String: Any] ?? tool["parameters"] as? [String: Any] ?? [:]
            let properties = schema["properties"] as? [String: [String: Any]] ?? [:]
            var arguments: [String: Any] = [:]
            for required in schema["required"] as? [String] ?? [] {
                arguments[required] = properties[required]?["type"] as? String == "string" ? "run a test command" : 10_000
            }
            arguments[properties["command"] == nil ? "cmd" : "command"] = Self.command
            // Codex asks only when the model says it needs more than the sandbox.
            if properties["sandbox_permissions"] != nil {
                arguments["sandbox_permissions"] = "require_escalated"
                arguments["justification"] = "to run a test command"
            }
            return (name, json(arguments))
        }
        return nil
    }

    private func anthropic(_ model: String, _ id: String, _ text: String, _ tool: (name: String, arguments: String)?) -> [[String: Any]] {
        var events: [[String: Any]] = [
            ["type": "message_start", "message": [
                "id": "msg_\(id)", "type": "message", "role": "assistant", "model": model, "content": [Any](),
                "usage": ["input_tokens": 400, "cache_read_input_tokens": 600, "cache_creation_input_tokens": 0, "output_tokens": 1]] as [String: Any]],
            ["type": "content_block_start", "index": 0, "content_block": ["type": "text", "text": ""]],
            ["type": "content_block_delta", "index": 0, "delta": ["type": "text_delta", "text": tool == nil ? text : "I will run a command."]],
            ["type": "content_block_stop", "index": 0],
        ]
        if let tool {
            events += [
                ["type": "content_block_start", "index": 1, "content_block": ["type": "tool_use", "id": "toolu_\(id)", "name": tool.name, "input": [String: Any]()] as [String: Any]],
                ["type": "content_block_delta", "index": 1, "delta": ["type": "input_json_delta", "partial_json": tool.arguments]],
                ["type": "content_block_stop", "index": 1],
            ]
        }
        return events + [
            ["type": "message_delta", "delta": ["stop_reason": tool == nil ? "end_turn" : "tool_use"], "usage": ["output_tokens": 50]],
            ["type": "message_stop"],
        ]
    }

    private func responses(_ model: String, _ id: String, _ text: String, _ tool: (name: String, arguments: String)?) -> [[String: Any]] {
        let item: [String: Any] = tool.map {
            ["id": "fc_\(id)", "type": "function_call", "status": "completed", "call_id": "call_\(id)", "name": $0.name, "arguments": $0.arguments]
        } ?? ["id": "msg_\(id)", "type": "message", "role": "assistant", "status": "completed",
              "content": [["type": "output_text", "text": text, "annotations": [Any]()] as [String: Any]]]
        var response: [String: Any] = ["id": "resp_\(id)", "object": "response", "created_at": 1, "status": "in_progress", "model": model, "output": [Any]()]
        var events: [[String: Any]] = [["type": "response.created", "response": response]]
        events.append(["type": "response.output_item.added", "output_index": 0, "item": item])
        if tool == nil {
            events.append(["type": "response.output_text.delta", "item_id": "msg_\(id)", "output_index": 0, "content_index": 0, "delta": text])
        }
        events.append(["type": "response.output_item.done", "output_index": 0, "item": item])
        response["status"] = "completed"
        response["output"] = [item]
        response["usage"] = ["input_tokens": 1000, "input_tokens_details": ["cached_tokens": 600], "output_tokens": 50,
                             "output_tokens_details": ["reasoning_tokens": 20], "total_tokens": 1050] as [String: Any]
        return events + [["type": "response.completed", "response": response]]
    }

    private func chat(_ model: String, _ id: String, _ text: String, _ tool: (name: String, arguments: String)?) -> [[String: Any]] {
        func chunk(_ choices: [[String: Any]], _ more: [String: Any] = [:]) -> [String: Any] {
            ["id": "c\(id)", "object": "chat.completion.chunk", "created": 1, "model": model, "choices": choices].merging(more) { $1 }
        }
        func delta(_ delta: [String: Any], finish: String? = nil) -> [String: Any] {
            chunk([["index": 0, "delta": delta, "finish_reason": finish as Any? ?? NSNull()]])
        }
        var events = [delta(["role": "assistant", "content": tool == nil ? text : ""])]
        if let tool {
            events.append(delta(["tool_calls": [["index": 0, "id": "call_\(id)", "type": "function",
                                                 "function": ["name": tool.name, "arguments": tool.arguments]] as [String: Any]]]))
        }
        events.append(delta([:], finish: tool == nil ? "stop" : "tool_calls"))
        events.append(chunk([], ["usage": [
            "prompt_tokens": 1000, "completion_tokens": 50, "total_tokens": 1050,
            "prompt_tokens_details": ["cached_tokens": 600], "completion_tokens_details": ["reasoning_tokens": 20]] as [String: Any]]))
        return events
    }
}
