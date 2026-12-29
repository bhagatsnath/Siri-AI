import AVFoundation
import Speech

// iPHONE app target only.

// MARK: - Permissions
enum VoicePermissions {
    /// True once the user has allowed both the microphone and speech recognition.
    static var isGranted: Bool {
        AVAudioApplication.shared.recordPermission == .granted
            && SFSpeechRecognizer.authorizationStatus() == .authorized
    }

    /// Shows the system permission prompts. This only works while the app is open,
    /// so it is called from the app's main screen. It does nothing once answered.
    static func request() async {
        _ = await AVAudioApplication.requestRecordPermission()
        _ = await withCheckedContinuation { (continuation: CheckedContinuation<SFSpeechRecognizerAuthorizationStatus, Never>) in
            SFSpeechRecognizer.requestAuthorization { continuation.resume(returning: $0) }
        }
    }
}

// MARK: - Listening and transcribing
/// Records from the microphone and turns it into text with Apple's speech recognizer.
/// It tries on-device recognition first and, if that fails, retries with Apple's servers.
nonisolated final class SpeechCapture: @unchecked Sendable {

    enum CaptureError: LocalizedError {
        case recognizerUnavailable
        case microphoneUnavailable
        case recognitionFailed(String)
        case sessionFailed(Int)
        case nothingHeard

        var errorDescription: String? {
            switch self {
            case .recognizerUnavailable: return "Speech recognition isn't available right now."
            case .microphoneUnavailable: return "The microphone isn't available right now."
            case .recognitionFailed(let detail): return "Speech failed: \(detail)"
            case .sessionFailed(let code): return "Microphone session failed (code \(code))."
            case .nothingHeard: return "I didn't catch that."
            }
        }
    }

    // MARK: Tuning
    private let silenceAfterSpeech: TimeInterval = 1.6   // stop this long after you stop talking
    private let giveUpIfSilent: TimeInterval = 7          // stop if nothing is said at all
    private let maxDuration: TimeInterval = 20            // hard limit

    private let engine = AVAudioEngine()
    private let queue = DispatchQueue(label: "SpeechCapture")
    private var recognizer: SFSpeechRecognizer?
    private var request: SFSpeechAudioBufferRecognitionRequest?
    private var task: SFSpeechRecognitionTask?
    private var timer: DispatchSourceTimer?
    private var continuation: CheckedContinuation<String, Error>?
    private var onPartial: (@Sendable (String) -> Void)?

    private var latest = ""
    private var startedAt = Date()
    private var lastChange = Date()
    private var usingOnDevice = false
    /// Ignores late callbacks from a recognition task that has been replaced.
    private var attempt = 0

    /// Listens until you stop talking, then returns the transcript.
    func capture(onPartial: @escaping @Sendable (String) -> Void) async throws -> String {
        try await withCheckedThrowingContinuation { continuation in
            queue.async {
                self.continuation = continuation
                self.onPartial = onPartial
                do { try self.start() } catch { self.finish(.failure(error)) }
            }
        }
    }

    /// Stops listening early.
    func cancel() {
        queue.async { self.finish(.failure(CancellationError())) }
    }

    /// Releases the microphone. The session stays active between turns, because
    /// iOS may refuse to activate it again from the background.
    static func endSession() {
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
    }

    // MARK: Start
    private func start() throws {
        guard let recognizer = SFSpeechRecognizer(locale: .current)
                ?? SFSpeechRecognizer(locale: Locale(identifier: "en-US")),
              recognizer.isAvailable else { throw CaptureError.recognizerUnavailable }
        self.recognizer = recognizer

        // From the background the microphone needs .playAndRecord with .mixWithOthers.
        let session = AVAudioSession.sharedInstance()
        try session.setCategory(.playAndRecord, mode: .default, options: [.mixWithOthers, .defaultToSpeaker, .allowBluetoothA2DP])
        try activate(session)

        latest = ""
        try startRecognition(onDevice: recognizer.supportsOnDeviceRecognition)

        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now() + 0.3, repeating: 0.25)
        timer.setEventHandler { [weak self] in self?.tick() }
        timer.resume()
        self.timer = timer
    }

    /// iOS can briefly refuse the microphone right after the Live Activity appears,
    /// so try a few times before giving up.
    private func activate(_ session: AVAudioSession) throws {
        var code = 0
        for number in 1...5 {
            do {
                try session.setActive(true)
                return
            } catch {
                code = (error as NSError).code
                print("AUDIO activation attempt \(number) failed:", code)
                Thread.sleep(forTimeInterval: 0.3)
            }
        }
        throw CaptureError.sessionFailed(code)
    }

    private func startRecognition(onDevice: Bool) throws {
        guard let recognizer else { throw CaptureError.recognizerUnavailable }
        stopRecognition()
        usingOnDevice = onDevice
        attempt += 1
        let currentAttempt = attempt

        let request = SFSpeechAudioBufferRecognitionRequest()
        request.shouldReportPartialResults = true
        request.requiresOnDeviceRecognition = onDevice
        self.request = request

        let input = engine.inputNode
        let format = input.outputFormat(forBus: 0)
        guard format.sampleRate > 0, format.channelCount > 0 else {
            throw CaptureError.microphoneUnavailable
        }
        input.installTap(onBus: 0, bufferSize: 1024, format: format) { buffer, _ in
            request.append(buffer)
        }

        task = recognizer.recognitionTask(with: request) { [weak self] result, error in
            let text = result?.bestTranscription.formattedString
            let isFinal = result?.isFinal ?? false
            let failure = error.map { error -> String in
                let ns = error as NSError
                return "\(ns.localizedDescription) (\(ns.domain) \(ns.code))"
            }
            self?.queue.async {
                guard let self, self.attempt == currentAttempt else { return }
                self.handle(text: text, isFinal: isFinal, failure: failure)
            }
        }

        engine.prepare()
        try engine.start()

        startedAt = Date()
        lastChange = Date()
    }

    private func stopRecognition() {
        engine.stop()
        engine.inputNode.removeTap(onBus: 0)
        request?.endAudio()
        request = nil
        task?.cancel()
        task = nil
    }

    // MARK: Results and timing
    private func handle(text: String?, isFinal: Bool, failure: String?) {
        guard continuation != nil else { return }

        if let text, !text.isEmpty, text != latest {
            latest = text
            lastChange = Date()
            onPartial?(text)
        }

        if let failure, latest.isEmpty {
            print("SPEECH error (onDevice: \(usingOnDevice)):", failure)
            if usingOnDevice {
                do { try startRecognition(onDevice: false) } catch { finish(.failure(error)) }
            } else {
                finish(.failure(CaptureError.recognitionFailed(failure)))
            }
        } else if isFinal || failure != nil {
            finish(latest.isEmpty ? .failure(CaptureError.nothingHeard) : .success(latest))
        }
    }

    private func tick() {
        let now = Date()
        if !latest.isEmpty, now.timeIntervalSince(lastChange) > silenceAfterSpeech {
            finish(.success(latest))
        } else if latest.isEmpty, now.timeIntervalSince(startedAt) > giveUpIfSilent {
            finish(.failure(CaptureError.nothingHeard))
        } else if now.timeIntervalSince(startedAt) > maxDuration {
            finish(latest.isEmpty ? .failure(CaptureError.nothingHeard) : .success(latest))
        }
    }

    // MARK: Finish
    private func finish(_ result: Result<String, Error>) {
        guard let continuation else { return }
        self.continuation = nil

        timer?.cancel()
        timer = nil
        stopRecognition()
        continuation.resume(with: result)
    }
}
