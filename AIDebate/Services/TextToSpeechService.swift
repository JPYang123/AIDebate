import AVFoundation
import Combine
import Foundation

@MainActor
final class TextToSpeechService: ObservableObject {
    enum State { case idle, preparing, playing }
    @Published private(set) var state: State = .idle
    @Published var errorMessage: String?

    private var socket: URLSessionWebSocketTask?
    private var generation: Task<Void, Never>?
    private var timeout: Task<Void, Never>?
    private var playbackID = UUID()
    private var pendingBuffers = 0
    private let engine = AVAudioEngine()
    private let player = AVAudioPlayerNode()
    private let format = AVAudioFormat(standardFormatWithSampleRate: Double(RealtimeSpeech.sampleRate), channels: 1)!

    init() {
        engine.attach(player)
        engine.connect(player, to: engine.mainMixerNode, format: format)
    }

    func speak(text: String, voice: String, apiKey: String) {
        stop()
        errorMessage = nil
        let key = apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !key.isEmpty else {
            errorMessage = "Enter your OpenAI API key in Settings."
            return
        }
        let script = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !script.isEmpty else {
            errorMessage = "There is no text to read yet."
            return
        }

        var request = URLRequest(url: RealtimeSpeech.endpoint, timeoutInterval: 30)
        request.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization")
        let connection = URLSession.shared.webSocketTask(with: request)
        socket = connection
        state = .preparing
        connection.resume()
        generation = Task { [playbackID] in
            do {
                for passage in RealtimeSpeech.passages(script) {
                    try Task.checkCancellation()
                    let event = try RealtimeSpeech.request(text: passage, voice: voice)
                    armTimeout()
                    try await connection.send(.string(event))
                    var receiver = RealtimeSpeech.Receiver()
                    while !receiver.completed {
                        try Task.checkCancellation()
                        let message = try await connection.receive()
                        try Task.checkCancellation()
                        let data: Data
                        switch message {
                        case .string(let json): data = Data(json.utf8)
                        case .data(let bytes): data = bytes
                        @unknown default: throw RealtimeSpeech.Failure("Unexpected WebSocket message.")
                        }
                        if let pcm = try receiver.consume(data) {
                            armTimeout()
                            try enqueue(pcm, id: playbackID)
                        }
                    }
                }
                closeConnection()
                generation = nil
                finishIfDrained()
            } catch {
                guard self.playbackID == playbackID, !Task.isCancelled else { return }
                stop()
                errorMessage = (error as? RealtimeSpeech.Failure)?.message
                    ?? "Speech failed. Check your connection, OpenAI key and Realtime model access."
            }
        }
    }

    private func armTimeout() {
        timeout?.cancel()
        timeout = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(45)) } catch { return }
            guard !Task.isCancelled else { return }
            self?.stop()
            self?.errorMessage = "Speech timed out. Please try again."
        }
    }

    private func enqueue(_ pcm: Data, id: UUID) throws {
        let frames = AVAudioFrameCount(pcm.count / 2)
        guard let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frames),
              let samples = buffer.floatChannelData?[0] else {
            throw RealtimeSpeech.Failure("Could not prepare audio for playback.")
        }
        buffer.frameLength = frames
        RealtimeSpeech.copySamples(pcm, to: samples)
        if !engine.isRunning { try engine.start() }
        pendingBuffers += 1
        player.scheduleBuffer(buffer, completionCallbackType: .dataPlayedBack) { [weak self] _ in
            Task { @MainActor in
                guard let self, self.playbackID == id else { return }
                self.pendingBuffers -= 1
                self.finishIfDrained()
            }
        }
        if !player.isPlaying { player.play() }
        if state != .playing { state = .playing }
    }

    // Server completion can precede the last audible sample by many seconds.
    private func finishIfDrained() {
        if generation == nil && pendingBuffers == 0 { stop() }
    }

    private func closeConnection() {
        timeout?.cancel()
        timeout = nil
        socket?.cancel(with: .normalClosure, reason: nil)
        socket = nil
    }

    func stop() {
        playbackID = UUID()
        generation?.cancel()
        generation = nil
        closeConnection()
        player.stop()
        engine.stop()
        pendingBuffers = 0
        state = .idle
    }
}
