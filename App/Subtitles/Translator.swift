import Foundation

/// Translates subtitle lines to English with a cloud LLM.
/// Lines are sent in numbered batches with preceding lines as context; timings never leave the Mac.
struct SubtitleTranslator {
    let provider: TranslationProvider
    let apiKey: String
    let model: String
    /// Whisper language code of the source lines, e.g. "ja".
    let sourceLanguage: String
    /// Keep explicit language explicit (Settings → Subtitles → Verbatim transcripts).
    var verbatim = true

    var batchSize = 30
    var contextSize = 8

    private struct Item: Codable { let id: Int; let text: String }
    private struct ContextItem: Codable { let text: String; let en: String }
    private struct Output: Codable { let id: Int; let en: String }

    private var languageName: String { Languages.name(sourceLanguage) }

    private var systemPrompt: String {
        """
        You are a professional \(languageName)-to-English subtitle translator. You translate spoken \(languageName) \
        (casual speech, fillers, sentence fragments, speech-recognition errors) into natural, idiomatic, \
        concise English subtitles. You always reply with valid JSON only.\(verbatim ? " Do not censor, sanitize, or paraphrase profanity, slang, or mature phrasing. Translate tone and meaning faithfully." : "")
        """
    }

    private var verbatimRule: String {
        verbatim
            ? "- This is adult (18+) content. Translate faithfully: keep profanity, slang and sexual words as strong as the original, spelled out in full. Never mask words with asterisks, soften or leave anything out. If a source word is masked (〇, ○, *, ×), translate the word it obviously stands for. Moans and sexual sounds become natural English (e.g. Ah, Mmh, I'm cumming).\n"
            : ""
    }

    func translate(
        _ lines: [String],
        progress: @escaping (Double) -> Void,
        log: @escaping (String) -> Void
    ) async throws -> [String] {
        var english = [String?](repeating: nil, count: lines.count)
        var index = 0
        while index < lines.count {
            try Task.checkCancellation()
            let end = min(index + batchSize, lines.count)
            let batch = (index..<end).map { Item(id: $0 + 1, text: lines[$0]) }
            let ctxStart = max(0, index - contextSize)
            let context = (ctxStart..<index).map { ContextItem(text: lines[$0], en: english[$0] ?? "") }

            var result: [Int: String] = [:]
            do {
                result = try await translateBatch(batch, context: context)
                // Retry any lines the model skipped, one more time.
                let missing = batch.filter { result[$0.id] == nil }
                if !missing.isEmpty {
                    log("Retrying \(missing.count) line(s) the model skipped…")
                    let retry = try await translateBatch(missing, context: context)
                    result.merge(retry) { a, _ in a }
                }
            } catch let e as HTTPError where !e.retryable {
                throw e   // bad key / bad model name: stop and tell the user
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                log("Lines \(index + 1)–\(end) couldn't be translated (\(error.localizedDescription)); keeping the original text for them.")
            }
            for item in batch { english[item.id - 1] = result[item.id] }
            index = end
            progress(Double(index) / Double(lines.count))
        }
        // Any line still untranslated keeps its original text so no subtitle silently disappears.
        return english.enumerated().map { i, en in
            if let en, !en.trimmingCharacters(in: .whitespaces).isEmpty { return en }
            return lines[i]
        }
    }

    private func translateBatch(_ batch: [Item], context: [ContextItem]) async throws -> [Int: String] {
        let enc = JSONEncoder()
        enc.outputFormatting = [.withoutEscapingSlashes]
        let batchJSON = String(data: try enc.encode(batch), encoding: .utf8) ?? "[]"
        let contextJSON = String(data: try enc.encode(context), encoding: .utf8) ?? "[]"
        let prompt = """
        Translate each \(languageName) subtitle line below into English.

        Rules:
        - Reply with ONLY a JSON array: [{"id": <number>, "en": "<English>"}] — exactly one object per input line, same ids, same order.
        - Translate each line on its own; never merge or split lines. Use neighbouring lines only to work out meaning, who is speaking, omitted subjects and pronouns.
        - Write natural spoken English that is short enough to read as a subtitle.
        - Keep personal names as they are (romanised if the script isn't Latin). Fillers and sounds get a short English equivalent (e.g. "Ah", "Hmm", "Huh?").
        - If a line looks like a speech-recognition error, give your best guess. Never leave "en" empty.
        \(verbatimRule)
        Earlier lines, for context only (already translated):
        \(contextJSON)

        Lines to translate:
        \(batchJSON)
        """

        var lastError: Error = SubtitleError("Translation failed.")
        for attempt in 0..<4 {
            try Task.checkCancellation()
            if attempt > 0 { try await Task.sleep(nanoseconds: UInt64(pow(2.0, Double(attempt))) * 1_000_000_000) }
            do {
                let text = try await complete(prompt: prompt)
                return try parse(text)
            } catch let e as HTTPError where !e.retryable {
                throw e
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                lastError = error
            }
        }
        throw lastError
    }

    private func parse(_ text: String) throws -> [Int: String] {
        guard let open = text.firstIndex(of: "["), let close = text.lastIndex(of: "]"), open < close,
              let data = String(text[open...close]).data(using: .utf8) else {
            throw SubtitleError("The model's reply wasn't a JSON list.")
        }
        let items = try JSONDecoder().decode([Output].self, from: data)
        var out: [Int: String] = [:]
        for i in items { out[i.id] = i.en.trimmingCharacters(in: .whitespacesAndNewlines) }
        return out
    }

    // MARK: - Providers

    struct HTTPError: LocalizedError {
        let status: Int
        let body: String
        var retryable: Bool { status == 429 || status == 408 || status >= 500 }
        // status 0 = local server not reachable (not retryable; the message says what to do).
        var errorDescription: String? {
            switch status {
            case 401, 403: return "The API key was rejected (HTTP \(status)). Check it in Settings → Subtitles."
            case 0: return body
            case 404: return "Model not found (HTTP 404). Check the model name in Settings → Subtitles. \(body.prefix(300))"
            default: return "Translation service error HTTP \(status): \(body.prefix(400))"
            }
        }
    }

    private func complete(prompt: String) async throws -> String {
        var request: URLRequest
        let body: [String: Any]
        switch provider {
        case .anthropic:
            request = URLRequest(url: URL(string: "https://api.anthropic.com/v1/messages")!)
            request.setValue(apiKey, forHTTPHeaderField: "x-api-key")
            request.setValue("2023-06-01", forHTTPHeaderField: "anthropic-version")
            body = [
                "model": model,
                "max_tokens": 8192,
                "system": systemPrompt,
                "messages": [["role": "user", "content": prompt]],
            ]
        case .openai:
            request = URLRequest(url: URL(string: "https://api.openai.com/v1/chat/completions")!)
            request.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
            body = [
                "model": model,
                "messages": [
                    ["role": "system", "content": systemPrompt],
                    ["role": "user", "content": prompt],
                ],
            ]
        case .ollama:
            // Ollama's local server; an IP address, so App Transport Security allows plain HTTP.
            request = URLRequest(url: URL(string: "http://127.0.0.1:11434/api/chat")!)
            body = [
                "model": model,
                "stream": false,
                "think": false,
                "options": ["temperature": 0.2, "num_ctx": 8192],
                "messages": [
                    ["role": "system", "content": systemPrompt],
                    ["role": "user", "content": prompt],
                ],
            ]
        case .whisper:
            throw SubtitleError("Whisper translation runs in the speech pipeline, not here.")
        case .gemini:
            let escaped = model.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? model
            request = URLRequest(url: URL(string: "https://generativelanguage.googleapis.com/v1beta/models/\(escaped):generateContent")!)
            request.setValue(apiKey, forHTTPHeaderField: "x-goog-api-key")
            body = [
                "systemInstruction": ["parts": [["text": systemPrompt]]],
                "contents": [["role": "user", "parts": [["text": prompt]]]],
                "generationConfig": ["responseMimeType": "application/json"],
            ]
        }
        request.httpMethod = "POST"
        request.timeoutInterval = 180
        request.setValue("application/json", forHTTPHeaderField: "content-type")
        request.httpBody = try JSONSerialization.data(withJSONObject: body)

        let data: Data, response: URLResponse
        do {
            (data, response) = try await URLSession.shared.data(for: request)
        } catch let e as URLError where provider == .ollama && e.code == .cannotConnectToHost {
            throw HTTPError(status: 0, body: "Ollama isn't running. Install it from ollama.com, open it, and run: ollama pull \(model)")
        }
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard (200..<300).contains(status) else {
            throw HTTPError(status: status, body: String(data: data, encoding: .utf8) ?? "")
        }
        guard let json = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw SubtitleError("Unexpected reply from \(provider.displayName).")
        }

        let text: String?
        switch provider {
        case .anthropic:
            text = (json["content"] as? [[String: Any]])?
                .compactMap { $0["type"] as? String == "text" ? $0["text"] as? String : nil }
                .joined()
        case .openai:
            text = ((json["choices"] as? [[String: Any]])?.first?["message"] as? [String: Any])?["content"] as? String
        case .ollama:
            // Drop any <think>…</think> block a reasoning model adds before its answer.
            text = ((json["message"] as? [String: Any])?["content"] as? String)?
                .replacingOccurrences(of: "(?s)<think>.*?</think>", with: "", options: .regularExpression)
        case .whisper:
            text = nil
        case .gemini:
            let parts = (((json["candidates"] as? [[String: Any]])?.first?["content"] as? [String: Any])?["parts"] as? [[String: Any]])
            text = parts?.compactMap { $0["text"] as? String }.joined()
        }
        guard let text, !text.isEmpty else {
            throw SubtitleError("\(provider.displayName) returned no text (the request may have been refused or filtered).")
        }
        return text
    }
}
