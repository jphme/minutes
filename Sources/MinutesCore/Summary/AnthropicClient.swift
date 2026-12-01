import Foundation

private let log = MinutesLog("Anthropic")

/// Streams a completion from the Anthropic Messages API.
/// Raw HTTP because there is no official Anthropic SDK for Swift; request shape per the API reference.
public struct AnthropicClient: Sendable {
    public static let endpoint = URL(string: "https://api.anthropic.com/v1/messages")!
    public static let apiVersion = "2026-10-21"

    public var apiKey: String
    public var model: String
    /// "low" … "max", or nil for the model's default.
    public var effort: String?
    /// Lets the model search the web and read web pages (the API runs both tools server-side). Used when the user
    /// added context to a meeting, so links in it can be read and names and terms looked up.
    public var webTools: Bool

    /// Per request; a search costs $0.01, fetching costs only the tokens of the page.
    public static let maxWebSearches = 5
    public static let maxWebFetches = 5
    /// The API pauses a long server-side tool loop (`pause_turn`); it is resumed at most this often.
    static let maxContinuations = 4

    public init(apiKey: String, model: String, effort: String? = nil, webTools: Bool = false) {
        self.apiKey = apiKey
        self.model = model
        self.effort = effort
        self.webTools = webTools
    }

    public struct Completion: Sendable {
        public var text: String
        /// Model that actually answered (differs from the requested one after a server-side fallback).
        public var model: String
        public var inputTokens: Int
        public var outputTokens: Int
        public var webSearches: Int
        public var webFetches: Int
        public var seconds: Double

        /// List price in US dollars (per million tokens; see the claude-api skill's models reference), plus $10
        /// per 1,000 web searches.
        public var costUSD: Double {
            let (inPrice, outPrice): (Double, Double)
            if model.contains("haiku") {
                (inPrice, outPrice) = inputTokens > 100_000 ? (0.50, 2.50) : (0.10, 0.50)
            } else if model.contains("opus") {
                (inPrice, outPrice) = (4, 20)
            } else {
                (inPrice, outPrice) = (2, 10)
            }
            return (Double(inputTokens) * inPrice + Double(outputTokens) * outPrice) / 1_000_000
                + Double(webSearches) * 0.01
        }
    }

    /// Sends one system + user turn and streams the answer; `onDelta` receives each text fragment.
    /// With web tools, text the model writes before or between its searches ("Let me look up …") is not part of the
    /// answer: `onRestart` tells the caller to discard what it received so far, and the returned text holds only
    /// what came after the last tool call.
    /// Retries rate limits, overload and server errors with backoff.
    public func complete(
        system: String, user: String, maxTokens: Int = 32_000, onDelta: (@Sendable (String) -> Void)? = nil,
        onRestart: (@Sendable () -> Void)? = nil
    ) async throws -> Completion {
        let started = Date()
        var messages: [[String: Any]] = [["role": "user", "content": user]]
        var assistant: [[String: Any]] = []
        var text = ""
        var result = Completion(
            text: "", model: model, inputTokens: 0, outputTokens: 0, webSearches: 0, webFetches: 0, seconds: 0)
        for continuation in 0...Self.maxContinuations {
            let turn = try await withRetries {
                try await stream(system: system, messages: messages, maxTokens: maxTokens, text: &text, onDelta: onDelta, onRestart: onRestart)
            }
            result.model = turn.model
            result.inputTokens += turn.inputTokens
            result.outputTokens += turn.outputTokens
            result.webSearches += turn.webSearches
            result.webFetches += turn.webFetches
            guard turn.stopReason == "pause_turn" else { break }
            if continuation == Self.maxContinuations {
                log.warning("web research still paused after \(continuation) continuations; keeping what was written")
                break
            }
            // Resume the paused server-side tool loop: send the answer so far back as the assistant turn.
            log.info("resuming paused turn (\(turn.content.count) blocks)")
            assistant += turn.content
            messages = [["role": "user", "content": user], ["role": "assistant", "content": assistant]]
        }
        if result.webSearches + result.webFetches > 0 {
            log.info("web research: \(result.webSearches) searches, \(result.webFetches) fetches")
        }
        result.text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        result.seconds = Date().timeIntervalSince(started)
        return result
    }

    private func withRetries<T>(_ body: () async throws -> T) async throws -> T {
        var attempt = 0
        while true {
            do {
                return try await body()
            } catch AnthropicError.http(let status, let body) where [408, 429, 500, 502, 503, 504, 529].contains(status) && attempt < 3 {
                attempt += 1
                let delay = pow(2.0, Double(attempt)) * 2
                log.warning("Anthropic API returned \(status), retrying in \(Int(delay)) s: \(body.prefix(200))")
                try await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
            }
        }
    }

    /// One streamed response.
    private struct Turn {
        /// The response's content blocks, rebuilt from the stream (needed to resume a paused turn).
        var content: [[String: Any]]
        var stopReason: String?
        var model: String
        var inputTokens: Int
        var outputTokens: Int
        var webSearches: Int
        var webFetches: Int
    }

    func requestBody(system: String, messages: [[String: Any]], maxTokens: Int) -> [String: Any] {
        var body: [String: Any] = [
            "model": model,
            "max_tokens": maxTokens,
            "stream": true,
            "system": system,
            "messages": messages,
        ]
        if let effort, !effort.isEmpty { body["output_config"] = ["effort": effort] }
        if webTools {
            body["tools"] = [
                ["type": "web_search_20260209", "name": "web_search", "max_uses": Self.maxWebSearches],
                ["type": "web_fetch_20260209", "name": "web_fetch", "max_uses": Self.maxWebFetches, "max_content_tokens": 30_000],
            ]
        }
        // On a safety-classifier decline, let the API re-run the request on a fallback model it picks by category.
        // Supported on the Opus/Sonnet 5.x line; Haiku has no server-side fallback.
        if !model.contains("haiku") { body["fallbacks"] = "default" }
        return body
    }

    private func stream(
        system: String, messages: [[String: Any]], maxTokens: Int, text: inout String,
        onDelta: (@Sendable (String) -> Void)?, onRestart: (@Sendable () -> Void)?
    ) async throws -> Turn {
        var request = URLRequest(url: Self.endpoint)
        request.httpMethod = "POST"
        request.timeoutInterval = 600
        request.setValue("application/json", forHTTPHeaderField: "content-type")
        request.setValue(apiKey, forHTTPHeaderField: "x-api-key")
        request.setValue(Self.apiVersion, forHTTPHeaderField: "anthropic-version")
        if !model.contains("haiku") { request.setValue("server-side-fallback-2026-07-01", forHTTPHeaderField: "anthropic-beta") }
        request.httpBody = try JSONSerialization.data(withJSONObject: requestBody(system: system, messages: messages, maxTokens: maxTokens))

        let (bytes, response) = try await URLSession.shared.bytes(for: request)
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        if status >= 400 {
            var body = ""
            for try await line in bytes.lines { body += line }
            throw AnthropicError.http(status, Self.errorMessage(body))
        }

        var turn = Turn(content: [], stopReason: nil, model: model, inputTokens: 0, outputTokens: 0, webSearches: 0, webFetches: 0)
        var blocks: [Int: [String: Any]] = [:]
        var partialJSON: [Int: String] = [:]
        for try await line in bytes.lines {
            guard line.hasPrefix("data:") else { continue }
            guard let data = line.dropFirst(5).trimmingCharacters(in: .whitespaces).data(using: .utf8),
                let event = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                let type = event["type"] as? String
            else { continue }
            let index = event["index"] as? Int ?? 0
            switch type {
            case "message_start":
                if let message = event["message"] as? [String: Any] {
                    turn.model = message["model"] as? String ?? model
                    Self.readUsage(message["usage"], into: &turn)
                }
            case "content_block_start":
                guard let block = event["content_block"] as? [String: Any] else { break }
                blocks[index] = block.filter { !($0.value is NSNull) }
                let blockType = block["type"] as? String ?? ""
                if !["text", "thinking", "redacted_thinking"].contains(blockType) {
                    // A tool call or its result: what the model wrote so far was a preamble to its research.
                    if blockType == "server_tool_use", let name = block["name"] as? String {
                        if name == "web_search" { turn.webSearches += 1 } else if name == "web_fetch" { turn.webFetches += 1 }
                    }
                    if !text.isEmpty {
                        text = ""
                        onRestart?()
                    }
                }
            case "content_block_delta":
                guard let delta = event["delta"] as? [String: Any] else { break }
                switch delta["type"] as? String {
                case "text_delta":
                    guard let fragment = delta["text"] as? String else { break }
                    let current = blocks[index]?["text"] as? String ?? ""
                    blocks[index]?["text"] = current + fragment
                    text += fragment
                    onDelta?(fragment)
                case "thinking_delta":
                    if let fragment = delta["thinking"] as? String {
                        let current = blocks[index]?["thinking"] as? String ?? ""
                        blocks[index]?["thinking"] = current + fragment
                    }
                case "signature_delta":
                    if let signature = delta["signature"] as? String { blocks[index]?["signature"] = signature }
                case "input_json_delta":
                    partialJSON[index, default: ""] += delta["partial_json"] as? String ?? ""
                case "citations_delta":
                    if let citation = delta["citation"] {
                        let current = blocks[index]?["citations"] as? [Any] ?? []
                        blocks[index]?["citations"] = current + [citation]
                    }
                default:
                    break
                }
            case "content_block_stop":
                if let json = partialJSON.removeValue(forKey: index), !json.isEmpty,
                    let input = try? JSONSerialization.jsonObject(with: Data(json.utf8))
                {
                    blocks[index]?["input"] = input
                }
            case "message_delta":
                if let delta = event["delta"] as? [String: Any], let reason = delta["stop_reason"] as? String {
                    turn.stopReason = reason
                }
                Self.readUsage(event["usage"], into: &turn)
            case "error":
                let message = (event["error"] as? [String: Any])?["message"] as? String ?? "unknown error"
                throw AnthropicError.stream(message)
            default:
                break
            }
        }
        turn.content = blocks.keys.sorted().compactMap { blocks[$0] }
        switch turn.stopReason {
        case "refusal":
            throw AnthropicError.refusal
        case "max_tokens":
            log.warning("summary hit max_tokens and may be cut off")
        default:
            break
        }
        return turn
    }

    /// Token counts from `message_start` (input) and `message_delta` (cumulative output; with server tools also the
    /// input of the whole server-side loop, which then replaces the first count).
    private static func readUsage(_ value: Any?, into turn: inout Turn) {
        guard let usage = value as? [String: Any] else { return }
        let inputs = ["input_tokens", "cache_creation_input_tokens", "cache_read_input_tokens"].compactMap { usage[$0] as? Int }
        if !inputs.isEmpty { turn.inputTokens = max(turn.inputTokens, inputs.reduce(0, +)) }
        if let out = usage["output_tokens"] as? Int { turn.outputTokens = out }
        if let server = usage["server_tool_use"] as? [String: Any] {
            if let n = server["web_search_requests"] as? Int { turn.webSearches = max(turn.webSearches, n) }
            if let n = server["web_fetch_requests"] as? Int { turn.webFetches = max(turn.webFetches, n) }
        }
    }

    static func errorMessage(_ body: String) -> String {
        if let data = body.data(using: .utf8),
            let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
            let error = obj["error"] as? [String: Any], let message = error["message"] as? String
        {
            return message
        }
        return String(body.prefix(300))
    }
}

public enum AnthropicError: LocalizedError {
    case http(Int, String)
    case stream(String)
    case refusal
    case missingKey
    case emptyTranscript

    public var errorDescription: String? {
        switch self {
        case .http(401, _): return "The Anthropic API key was rejected. Check it in Settings → Notes."
        case .http(let status, let message): return "Anthropic API error \(status): \(message)"
        case .stream(let message): return "Anthropic API error: \(message)"
        case .refusal: return "The model declined to summarize this transcript."
        case .emptyTranscript: return "The transcript is empty, so there is nothing to summarize."
        case .missingKey: return "No Anthropic API key. Add one in Settings → Notes (or set ANTHROPIC_API_KEY)."
        }
    }
}
