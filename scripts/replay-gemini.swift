import Foundation

/// Replays a 16 kHz mono Int16 PCM file through the app's production
/// `GeminiTranslationClient`. Writes JSONL events and returned 24 kHz Int16 PCM.
private nonisolated final class GeminiReplayTrace: @unchecked Sendable {
    private let lock = NSLock()
    private let trace: FileHandle
    private let audio: FileHandle
    private let started = Date()
    private let secret: String
    private var ready = false
    private var finished = false
    private var failures: [String] = []
    private var interruptedCount = 0
    private var transcripts: [String] = []
    private var translations: [String] = []
    private var audioBytes = 0
    private var maxPeak: Int = 0
    private var writeError: String?

    init(path: String, secret: String) throws {
        self.secret = secret
        let manager = FileManager.default
        for output in [path, path + ".pcm"] {
            guard !manager.fileExists(atPath: output) else {
                throw ReplayError(message: "Output already exists: \(output)")
            }
        }
        guard manager.createFile(atPath: path, contents: nil),
              manager.createFile(atPath: path + ".pcm", contents: nil) else {
            throw ReplayError(message: "Cannot create output files")
        }
        trace = try FileHandle(forWritingTo: URL(fileURLWithPath: path))
        audio = try FileHandle(forWritingTo: URL(fileURLWithPath: path + ".pcm"))
    }

    func append(_ event: TranslationClient.Event) {
        lock.lock()
        defer { lock.unlock() }
        var row: [String: Any] = ["receipt_seconds": Date().timeIntervalSince(started)]
        if case .identified(let identity, _) = event {
            row["stream_id"] = identity.streamID
            if let item = identity.itemID { row["item_id"] = item }
            if let resp = identity.responseID { row["response_id"] = resp }
        }
        switch event.payload {
        case .sessionReady:
            row["type"] = "sessionReady"; ready = true
        case .streamStarted(let id):
            row["type"] = "streamStarted"; row["stream_id"] = id
        case .finished:
            row["type"] = "finished"; finished = true
        case .failed(let message):
            let safe = secret.isEmpty ? message : message.replacingOccurrences(of: secret, with: "[redacted]")
            row["type"] = "failed"; row["message"] = safe; failures.append(safe)
        case .transcriptDelta(let text):
            row["type"] = "transcriptDelta"; row["text"] = text
        case .transcriptComplete(let text):
            row["type"] = "transcriptComplete"; row["text"] = text
            if !text.isEmpty { transcripts.append(text) }
        case .translationDelta(let text):
            row["type"] = "translationDelta"; row["text"] = text
        case .translationComplete(let text):
            row["type"] = "translationComplete"; row["text"] = text
            if !text.isEmpty { translations.append(text) }
        case .audio(let data):
            let pk = SilenceGate.peak(of: data)
            maxPeak = max(maxPeak, pk)
            row["type"] = "audio"; row["bytes"] = data.count; row["peak"] = pk
            audioBytes += data.count
            do { try audio.write(contentsOf: data) } catch { writeError = error.localizedDescription }
        case .audioComplete:
            row["type"] = "audioComplete"
        case .speechStarted:
            row["type"] = "speechStarted"
        case .speechStopped:
            row["type"] = "speechStopped"
        case .responseOpened:
            row["type"] = "responseOpened"
        case .responseFinished(let status):
            row["type"] = "responseFinished"; row["status"] = status
            if status == "interrupted" { interruptedCount += 1 }
        default:
            row["type"] = String(describing: event.payload)
        }
        do {
            let data = try JSONSerialization.data(withJSONObject: row, options: [.sortedKeys])
            try trace.write(contentsOf: data + Data([10]))
        } catch {
            writeError = error.localizedDescription
        }
    }

    func complete(mode: String, seconds: Double) throws -> [String: Any] {
        lock.lock()
        defer { lock.unlock() }
        try trace.synchronize()
        try audio.synchronize()
        let passed = ready && finished && failures.isEmpty && interruptedCount == 0 && writeError == nil && !transcripts.isEmpty
            && (mode == "transcript" ? translations.isEmpty : !translations.isEmpty)
            && (mode == "audio" ? audioBytes > 0 : audioBytes == 0)
        var summary: [String: Any] = [:]
        summary["passed"] = passed
        summary["session_ready"] = ready
        summary["session_finished"] = finished
        summary["interrupted"] = interruptedCount
        summary["mode"] = mode
        summary["input_seconds"] = seconds
        summary["transcripts"] = transcripts
        summary["translations"] = translations
        summary["audio_bytes"] = audioBytes
        summary["audio_seconds"] = Double(audioBytes) / 48_000.0
        summary["audio_max_peak"] = maxPeak
        summary["failures"] = failures
        summary["write_error"] = writeError ?? ""
        return summary
    }
}

private struct ReplayError: LocalizedError {
    let message: String
    var errorDescription: String? { message }
}

@main struct ReplayGemini {
    static func main() async {
        do { try await run() }
        catch {
            FileHandle.standardError.write(Data((error.localizedDescription + "\n").utf8))
            exit(1)
        }
    }

    static func run() async throws {
        let args = CommandLine.arguments
        guard (3...7).contains(args.count) else {
            throw ReplayError(
                message: "usage: replay-gemini input.pcm output.jsonl [text|audio|transcript] [source] [target] [preset|clone]"
            )
        }
        let mode = args.count > 3 ? args[3] : "audio"
        let source = args.count > 4 ? args[4] : "zh"
        let target = args.count > 5 ? args[5] : "en"
        let voiceArg = args.count > 6 ? args[6] : "clone"
        guard ["text", "audio", "transcript"].contains(mode),
              ["preset", "clone"].contains(voiceArg) else {
            throw ReplayError(message: "Invalid mode or voice")
        }

        let credentials = CredentialStore.loadGemini()
        guard credentials.isComplete else {
            throw ReplayError(message: "Gemini credentials unavailable; run `gcloud auth application-default login` or set GEMINI_API_KEY")
        }

        let pcm = try Data(contentsOf: URL(fileURLWithPath: args[1]))
        guard !pcm.isEmpty, pcm.count.isMultiple(of: 2) else {
            throw ReplayError(message: "Input must be non-empty 16 kHz mono Int16 PCM")
        }

        let glossary = Glossary.parse(ProcessInfo.processInfo.environment["GEMINI_REPLAY_GLOSSARY"] ?? "")
        let auth: GeminiTranslationClient.Auth = switch credentials.authMode {
        case .vertexADC: .vertexADC(projectOverride: credentials.projectID)
        case .apiKey: .developerAPIKey(credentials.apiKey)
        }
        let log = try GeminiReplayTrace(path: args[2], secret: credentials.apiKey)
        let client = GeminiTranslationClient(
            config: .init(
                auth: auth,
                sourceLanguage: source,
                targetLanguage: mode == "transcript" ? nil : target,
                wantsAudio: mode == "audio",
                phrases: glossary,
                voice: voiceArg == "clone" ? .cloneOnce : .preset,
                presetVoiceName: credentials.voiceName,
                echoTargetLanguage: credentials.echoTargetLanguage
            ),
            diagnosticLabel: "gemini-file-replay"
        )
        client.onEvent = { log.append($0) }
        client.connect()
        if await client.waitUntilReady(timeout: 15) {
            let clock = ContinuousClock()
            let started = clock.now
            // 40 ms chunks matching production `AudioPath.chunkBytes`.
            let step = 1_280
            var index = 0
            for offset in stride(from: 0, to: pcm.count, by: step) {
                if client.isFailed { break }
                client.sendAudio(pcm.subdata(in: offset..<min(offset + step, pcm.count)))
                index += 1
                try await clock.sleep(until: started + .milliseconds(index * 40))
            }
            await client.finish()
        } else {
            client.close()
        }
        let summary = try log.complete(mode: mode, seconds: Double(pcm.count) / 32_000)
        let data = try JSONSerialization.data(withJSONObject: summary, options: [.prettyPrinted, .sortedKeys])
        print(String(decoding: data, as: UTF8.self))
        guard summary["passed"] as? Bool == true else {
            throw ReplayError(message: "Gemini replay failed; see the JSONL trace")
        }
    }
}
