import AVFoundation

/// Turns reply text into speech.
///
/// Flow: `prepare(_:)` calls Google's Gemini TTS model and returns audio that is
/// ready to play (run it while the "Thinking" animation is still showing), then
/// `play(_:)` starts it instantly. If the cloud request fails for any reason, it
/// falls back to the built-in system voice so you still hear the reply.
final class SpeechService: NSObject, AVSpeechSynthesizerDelegate, AVAudioPlayerDelegate {

    // MARK: - TTS settings (change these to tune the voice)
    private enum TTSConfig {
        /// Best quality. If you get a 404, try "gemini-3.1-flash-tts-preview".
        /// For faster responses, try "gemini-3.8-flash-lite-tts".
        static let modelName = "gemini-3.8-flash-tts"
        /// Prebuilt voice, e.g. Kore, Puck, Charon, Zephyr, Aoede, Fenrir.
        static let voiceName = "Charon"
        static let timeoutSeconds: TimeInterval = 60
        static let maximumAttempts = 4
        static let sampleRate: UInt32 = 24_000   // Gemini TTS output: 24 kHz, 16-bit, mono
    }

    /// Speech that is ready to play.
    enum PreparedSpeech {
        case cloud(AVAudioPlayer, text: String)   // text is kept in case playback fails
        case system(String)
    }

    private let session: URLSession
    private let synthesizer = AVSpeechSynthesizer()
    private var player: AVAudioPlayer?
    private var playingText: String?
    private var activeUtterance: AVSpeechUtterance?

    /// Called on the main actor when speech reaches its natural end (not when stopped manually).
    var onFinished: (() -> Void)?

    /// Set by "Ask Siri", which must keep its own audio session active so the
    /// microphone can reopen from the background.
    nonisolated(unsafe) var keepsSessionActive = false

    /// Guards against starting playback after the user has already stopped it.
    private var playToken = 0

    override init() {
        let config = URLSessionConfiguration.default
        config.timeoutIntervalForRequest = TTSConfig.timeoutSeconds
        config.timeoutIntervalForResource = TTSConfig.timeoutSeconds + 5
        config.waitsForConnectivity = false
        session = URLSession(configuration: config)
        super.init()
        synthesizer.delegate = self
    }

    // MARK: - Prepare (network) 
    /// Fetches cloud audio for `text`. Never throws: on failure it returns the
    /// system-voice fallback so the caller can always play something.
    func prepare(_ text: String) async -> PreparedSpeech {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return .system("") }
        // One initial request and three retries before using the system voice.
        for attempt in 1...TTSConfig.maximumAttempts {
            if Task.isCancelled { break }
            do {
                let audio = try await fetchCloudAudio(for: trimmed)
                let player = try AVAudioPlayer(data: audio)
                player.delegate = self
                player.prepareToPlay()
                return .cloud(player, text: trimmed)
            } catch {
                print("TTS attempt \(attempt) failed:", error.localizedDescription)
                if attempt == TTSConfig.maximumAttempts || Task.isCancelled { break }
                do { try await Task.sleep(for: .seconds(attempt)) }
                catch { break }
            }
        }
        return .system(trimmed)
    }

    // MARK: - Play / stop
    func play(_ speech: PreparedSpeech) {
        stop(deactivateSession: false)
        playToken += 1
        let token = playToken

        #if os(watchOS)
        // watchOS only sends third-party audio to AirPods / Bluetooth speakers when the app
        // uses the long-form audio route policy. Activating the session may show the system
        // Bluetooth picker if no headphones are connected.
        Task {
            let audioSession = AVAudioSession.sharedInstance()
            do {
                try audioSession.setCategory(.playback, mode: .default, policy: .longFormAudio)
                let activated = try await audioSession.activate(options: [])
                if !activated { throw CancellationError() }
                // Shows in Xcode's console so you can see where the audio is really going.
                print("AUDIO route:", audioSession.currentRoute.outputs.map { "\($0.portName) [\($0.portType.rawValue)]" })
            } catch {
                print("AUDIO long-form activation failed:", error.localizedDescription)
                // No Bluetooth route was chosen: fall back to the watch speaker.
                try? audioSession.setCategory(.playback, mode: .default)
                try? audioSession.setActive(true)
            }
            guard token == playToken else { return }   // stopped while waiting
            begin(speech)
        }
        #else
        let audioSession = AVAudioSession.sharedInstance()
        do {
            // Capture leaves the session in recording mode. Switch to the playback
            // route before speaking, even when the conversation keeps it active.
            try audioSession.setCategory(.playback, mode: .spokenAudio)
            try audioSession.setActive(true)
        } catch {
            print("AUDIO session activation failed:", error.localizedDescription)
        }
        begin(speech)
        #endif
    }

    private func begin(_ speech: PreparedSpeech) {
        switch speech {
        case .cloud(let newPlayer, let text):
            player = newPlayer
            playingText = text
            if !newPlayer.play() {
                print("AUDIO player refused to start; using the system voice")
                player = nil
                playingText = nil
                speakWithSystemVoice(text)
            }
        case .system(let text):
            speakWithSystemVoice(text)
        }
    }

    func stop() {
        stop(deactivateSession: true)
    }

    private func stop(deactivateSession: Bool) {
        playToken += 1   // cancels any playback that is still waiting on the audio route
        let hadPlayback = player != nil || activeUtterance != nil || synthesizer.isSpeaking
        player?.stop()
        player = nil
        playingText = nil
        activeUtterance = nil
        if synthesizer.isSpeaking {
            synthesizer.stopSpeaking(at: .immediate)
        }
        if deactivateSession && hadPlayback && !keepsSessionActive {
            try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
        }
    }

    // MARK: - Cloud TTS request
    private func fetchCloudAudio(for text: String) async throws -> Data {
        let key = AppConfiguration.geminiAPIKey
        guard let url = URL(string: "https://generativelanguage.googleapis.com/v1beta/models/\(TTSConfig.modelName):generateContent") else {
            throw AssistantError.invalidURL
        }

        let payload = TTSRequest(
            contents: [TTSContent(parts: [TTSPart(text: text)])],
            generationConfig: TTSGenerationConfig(
                responseModalities: ["AUDIO"],
                speechConfig: TTSSpeechConfig(
                    voiceConfig: TTSVoiceConfig(
                        prebuiltVoiceConfig: TTSPrebuiltVoice(voiceName: TTSConfig.voiceName)
                    )
                )
            )
        )

        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue(key, forHTTPHeaderField: "x-goog-api-key")
        request.httpBody = try JSONEncoder().encode(payload)

        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse, (200...299).contains(http.statusCode) else {
            print("TTS HTTP", (response as? HTTPURLResponse)?.statusCode ?? -1,
                  String(decoding: data.prefix(300), as: UTF8.self))
            throw AssistantError.invalidResponse
        }

        let decoded = try JSONDecoder().decode(TTSResponse.self, from: data)
        guard let base64 = decoded.candidates?.first?.content?.parts?.compactMap({ $0.inlineData?.data }).first,
              let audio = Data(base64Encoded: base64), !audio.isEmpty else {
            throw AssistantError.invalidResponse
        }

        // Some models return a finished WAV file, others raw PCM. Handle both.
        if audio.prefix(4) == Data("RIFF".utf8) {
            return audio
        }
        return wavFile(fromPCM: audio)
    }

    // MARK: - WAV wrapping
    /// Adds a standard 44-byte WAV header to raw 16-bit mono PCM so AVAudioPlayer can read it.
    private func wavFile(fromPCM pcm: Data) -> Data {
        let channels: UInt16 = 1
        let bitsPerSample: UInt16 = 16
        let sampleRate = TTSConfig.sampleRate
        let byteRate = sampleRate * UInt32(channels) * UInt32(bitsPerSample / 8)
        let blockAlign = channels * (bitsPerSample / 8)

        var header = Data()
        header.append(Data("RIFF".utf8))
        header.append(littleEndian(UInt32(36 + pcm.count)))
        header.append(Data("WAVE".utf8))
        header.append(Data("fmt ".utf8))
        header.append(littleEndian(UInt32(16)))          // fmt chunk size
        header.append(littleEndian(UInt16(1)))           // PCM format
        header.append(littleEndian(channels))
        header.append(littleEndian(sampleRate))
        header.append(littleEndian(byteRate))
        header.append(littleEndian(blockAlign))
        header.append(littleEndian(bitsPerSample))
        header.append(Data("data".utf8))
        header.append(littleEndian(UInt32(pcm.count)))
        return header + pcm
    }

    private func littleEndian<T: FixedWidthInteger>(_ value: T) -> Data {
        withUnsafeBytes(of: value.littleEndian) { Data($0) }
    }

    // MARK: - System voice fallback
    private func speakWithSystemVoice(_ text: String) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            if !keepsSessionActive {
                try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
            }
            onFinished?()
            return
        }
        let utterance = AVSpeechUtterance(string: trimmed)
        let language = AVSpeechSynthesisVoice.currentLanguageCode()
        let bestVoice = AVSpeechSynthesisVoice.speechVoices()
            .filter { $0.language == language }
            .max { $0.quality.rawValue < $1.quality.rawValue }
        utterance.voice = bestVoice ?? AVSpeechSynthesisVoice(language: language)
        utterance.rate = AVSpeechUtteranceDefaultSpeechRate
        activeUtterance = utterance
        synthesizer.speak(utterance)
    }

    // MARK: - Delegates (release the audio session when playback ends)
    private func completeCurrentPlayback() {
        player = nil
        playingText = nil
        activeUtterance = nil
        if !keepsSessionActive {
            try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
        }
        onFinished?()
    }

    nonisolated func audioPlayerDidFinishPlaying(_ player: AVAudioPlayer, successfully flag: Bool) {
        Task { @MainActor [weak self] in
            guard let self, self.player === player else { return }
            if !flag, let text = self.playingText {
                self.player = nil
                self.playingText = nil
                self.speakWithSystemVoice(text)
                return
            }
            self.completeCurrentPlayback()
        }
    }

    nonisolated func audioPlayerDecodeErrorDidOccur(_ player: AVAudioPlayer, error: (any Error)?) {
        if let error {
            print("AUDIO decode error:", error.localizedDescription)
        }
        Task { @MainActor [weak self] in
            guard let self, self.player === player else { return }
            if let text = self.playingText {
                self.player = nil
                self.playingText = nil
                self.speakWithSystemVoice(text)
                return
            }
            self.completeCurrentPlayback()
        }
    }

    nonisolated func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didFinish utterance: AVSpeechUtterance) {
        let utteranceID = ObjectIdentifier(utterance)
        Task { @MainActor [weak self] in
            guard let self, self.activeUtterance.map(ObjectIdentifier.init) == utteranceID else { return }
            self.completeCurrentPlayback()
        }
    }

    nonisolated func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didCancel utterance: AVSpeechUtterance) {
        let utteranceID = ObjectIdentifier(utterance)
        Task { @MainActor [weak self] in
            // An interruption can cancel speech without a manual stop. Unblock
            // callers waiting for playback in that case as well.
            guard let self, self.activeUtterance.map(ObjectIdentifier.init) == utteranceID else { return }
            self.completeCurrentPlayback()
        }
    }
}

// MARK: - TTS request / response models
private struct TTSRequest: Encodable {
    let contents: [TTSContent]
    let generationConfig: TTSGenerationConfig
}

private struct TTSContent: Encodable {
    let parts: [TTSPart]
}

private struct TTSPart: Encodable {
    let text: String
}

private struct TTSGenerationConfig: Encodable {
    let responseModalities: [String]
    let speechConfig: TTSSpeechConfig
}

private struct TTSSpeechConfig: Encodable {
    let voiceConfig: TTSVoiceConfig
}

private struct TTSVoiceConfig: Encodable {
    let prebuiltVoiceConfig: TTSPrebuiltVoice
}

private struct TTSPrebuiltVoice: Encodable {
    let voiceName: String
}

private struct TTSResponse: Decodable {
    let candidates: [TTSCandidate]?
}

private struct TTSCandidate: Decodable {
    let content: TTSResponseContent?
}

private struct TTSResponseContent: Decodable {
    let parts: [TTSResponsePart]?
}

private struct TTSResponsePart: Decodable {
    let inlineData: TTSInlineData?
}

private struct TTSInlineData: Decodable {
    let data: String?
    let mimeType: String?
}
