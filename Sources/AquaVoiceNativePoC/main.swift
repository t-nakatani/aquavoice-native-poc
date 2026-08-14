import AVFoundation
import AppKit
import Foundation
import Security
import SwiftUI

private let sampleRate = 16_000.0

// MARK: - Keychain

final class KeychainStore {
    private let service = "com.lud.aquavoice-native-poc"
    private let account = "deepgram-api-key"

    private var localCredentialURL: URL? {
        guard let applicationSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first else {
            return nil
        }
        return applicationSupport
            .appendingPathComponent("AquaVoiceNativePoC", isDirectory: true)
            .appendingPathComponent("deepgram-api-key")
    }

    func read() -> String? {
        if let url = localCredentialURL,
           let data = try? Data(contentsOf: url),
           let value = String(data: data, encoding: .utf8),
           !value.isEmpty {
            return value
        }

        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne
        ]
        var item: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &item) == errSecSuccess,
              let data = item as? Data,
              let value = String(data: data, encoding: .utf8) else { return nil }
        _ = saveLocal(value)
        return value
    }

    @discardableResult
    func save(_ value: String) -> Bool {
        let data = Data(value.utf8)
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account
        ]
        let attributes: [String: Any] = [kSecValueData as String: data]
        let updateStatus = SecItemUpdate(query as CFDictionary, attributes as CFDictionary)
        var keychainSaved = updateStatus == errSecSuccess
        if !keychainSaved {
            var addQuery = query
            addQuery[kSecValueData as String] = data
            keychainSaved = SecItemAdd(addQuery as CFDictionary, nil) == errSecSuccess
        }
        return keychainSaved || saveLocal(value)
    }

    private func saveLocal(_ value: String) -> Bool {
        guard let url = localCredentialURL else { return false }
        do {
            try FileManager.default.createDirectory(
                at: url.deletingLastPathComponent(),
                withIntermediateDirectories: true
            )
            try Data(value.utf8).write(to: url, options: .atomic)
            try FileManager.default.setAttributes(
                [.posixPermissions: 0o600],
                ofItemAtPath: url.path
            )
            return true
        } catch {
            return false
        }
    }
}

final class RealtimeDebugLogger {
    let url: URL
    private let fileHandle: FileHandle
    private let lock = NSLock()
    private var finished = false

    init?() {
        let fileManager = FileManager.default
        guard let applicationSupport = fileManager.urls(for: .applicationSupportDirectory, in: .userDomainMask).first else {
            return nil
        }
        let directory = applicationSupport
            .appendingPathComponent("AquaVoiceNativePoC", isDirectory: true)
            .appendingPathComponent("diagnostics", isDirectory: true)
        do {
            try fileManager.createDirectory(at: directory, withIntermediateDirectories: true)
            url = directory.appendingPathComponent("realtime-\(Int(Date().timeIntervalSince1970 * 1000)).jsonl")
            fileManager.createFile(atPath: url.path, contents: nil)
            guard let handle = FileHandle(forWritingAtPath: url.path) else { return nil }
            fileHandle = handle
        } catch {
            return nil
        }
    }

    func log(_ event: [String: Any]) {
        lock.lock()
        defer { lock.unlock() }
        guard !finished,
              let data = try? JSONSerialization.data(withJSONObject: event, options: []) else { return }
        fileHandle.write(data)
        fileHandle.write(Data([0x0A]))
    }

    func logIncoming(_ rawMessage: String) {
        if let data = rawMessage.data(using: .utf8),
           let message = try? JSONSerialization.jsonObject(with: data) {
            log(["at": Date().timeIntervalSince1970, "direction": "in", "message": message])
        } else {
            log(["at": Date().timeIntervalSince1970, "direction": "in", "raw": rawMessage])
        }
    }

    func logOutgoing(_ event: [String: Any]) {
        var event = event
        event["at"] = Date().timeIntervalSince1970
        event["direction"] = "out"
        log(event)
    }

    func finish() {
        lock.lock()
        defer { lock.unlock() }
        guard !finished else { return }
        fileHandle.synchronizeFile()
        fileHandle.closeFile()
        finished = true
    }
}

// MARK: - Deepgram WebSocket

struct DeepgramWord {
    let text: String
    let start: Double
    let end: Double
}

struct DeepgramResult {
    let text: String
    let isFinal: Bool
    let speechFinal: Bool
    let start: Double
    let duration: Double
    let words: [DeepgramWord]
}

final class DeepgramClient {
    var onTranscript: ((DeepgramResult) -> Void)?
    var onError: ((String) -> Void)?
    var onConnected: (() -> Void)?
    var onClosed: (() -> Void)?
    var onDebugLogURL: ((URL) -> Void)?

    private let session: URLSession
    private var task: URLSessionWebSocketTask?
    private let keychain = KeychainStore()
    private var debugLogger: RealtimeDebugLogger?
    private var isConnecting = false
    private var isReady = false
    private var pendingAudio: [Data] = []
    private var finishWhenReady = false
    private let audioBufferLock = NSLock()

    init() {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.waitsForConnectivity = false
        session = URLSession(configuration: configuration)
    }

    func connect() {
        guard let key = keychain.read(), !key.isEmpty else {
            onError?("Deepgram APIキーがKeychainにありません")
            return
        }

        debugLogger?.finish()
        debugLogger = RealtimeDebugLogger()
        if let url = debugLogger?.url { onDebugLogURL?(url) }

        guard !isConnecting else { return }
        isConnecting = true

        var components = URLComponents(string: "wss://api.deepgram.com/v1/listen")!
        components.queryItems = [
            URLQueryItem(name: "model", value: "nova-3"),
            URLQueryItem(name: "language", value: "ja"),
            URLQueryItem(name: "encoding", value: "linear16"),
            URLQueryItem(name: "sample_rate", value: String(Int(sampleRate))),
            URLQueryItem(name: "channels", value: "1"),
            URLQueryItem(name: "interim_results", value: "true"),
            URLQueryItem(name: "smart_format", value: "true"),
            // 100 ms split Japanese phrases at short pauses (for example
            // immediately before "今回"). 300 ms keeps interim results fast
            // while giving the streaming model enough context to finalize a
            // complete phrase.
            URLQueryItem(name: "endpointing", value: "300"),
            URLQueryItem(name: "utterance_end_ms", value: "1000")
        ]
        var request = URLRequest(url: components.url!)
        request.setValue("Token \(key)", forHTTPHeaderField: "Authorization")
        let websocket = session.webSocketTask(with: request)
        task = websocket
        websocket.resume()
        receiveLoop()
        websocket.sendPing { [weak self] error in
            DispatchQueue.main.async {
                guard let self else { return }
                if let error {
                    self.isConnecting = false
                    self.isReady = false
                    self.task = nil
                    self.onError?("WebSocket接続失敗: \(error.localizedDescription)")
                } else {
                    self.isConnecting = false
                    self.isReady = true
                    self.flushPendingAudio()
                    if self.finishWhenReady {
                        self.finishWhenReady = false
                        self.sendFinalize()
                    }
                    self.onConnected?()
                }
            }
        }
    }

    func sendAudio(_ data: Data) {
        debugLogger?.logOutgoing([
            "event": "audio_sent",
            "bytes": data.count,
            "duration_ms": Double(data.count) / (2.0 * sampleRate) * 1000.0
        ])
        audioBufferLock.lock()
        guard isReady, let task else {
            pendingAudio.append(data)
            let maxBufferedBytes = Int(sampleRate * 10) * 2
            while pendingAudio.reduce(0, { $0 + $1.count }) > maxBufferedBytes {
                pendingAudio.removeFirst()
            }
            audioBufferLock.unlock()
            return
        }
        audioBufferLock.unlock()
        sendAudioFrame(data, task: task)
    }

    private func sendAudioFrame(_ data: Data, task: URLSessionWebSocketTask) {
        task.send(.data(data)) { [weak self] error in
            if let error {
                DispatchQueue.main.async { self?.onError?("音声送信失敗: \(error.localizedDescription)") }
            }
        }
    }

    func finish() {
        guard isReady else {
            finishWhenReady = true
            return
        }
        sendFinalize()
    }

    private func sendFinalize() {
        debugLogger?.logOutgoing(["event": "close_stream_requested"])
        task?.send(.string("{\"type\":\"CloseStream\"}")) { [weak self] error in
            if let error {
                DispatchQueue.main.async { self?.onError?("終了処理失敗: \(error.localizedDescription)") }
            }
        }
    }

    private func flushPendingAudio() {
        guard let task else { return }
        audioBufferLock.lock()
        let buffered = pendingAudio
        pendingAudio.removeAll(keepingCapacity: true)
        audioBufferLock.unlock()
        for data in buffered {
            sendAudioFrame(data, task: task)
        }
    }

    func cancel() {
        task?.cancel(with: .normalClosure, reason: nil)
        task = nil
        isConnecting = false
        isReady = false
        audioBufferLock.lock()
        pendingAudio.removeAll(keepingCapacity: true)
        audioBufferLock.unlock()
        finishWhenReady = false
        debugLogger?.finish()
        debugLogger = nil
    }

    private func receiveLoop() {
        task?.receive { [weak self] result in
            guard let self else { return }
            switch result {
            case .success(let message):
                switch message {
                case .string(let text): self.handle(text)
                case .data(let data): self.handle(String(data: data, encoding: .utf8) ?? "")
                @unknown default: break
                }
                self.receiveLoop()
            case .failure(let error):
                DispatchQueue.main.async {
                    self.isConnecting = false
                    self.isReady = false
                    if (error as NSError).code != NSURLErrorCancelled {
                        self.onError?("受信失敗: \(error.localizedDescription)")
                    }
                    self.onClosed?()
                }
            }
        }
    }

    private func handle(_ text: String) {
        debugLogger?.logIncoming(text)
        guard let data = text.data(using: .utf8),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return }
        if let message = object["err_msg"] as? String {
            DispatchQueue.main.async { self.onError?(message) }
            return
        }
        if let type = object["type"] as? String, type == "Error" {
            DispatchQueue.main.async { self.onError?(object["description"] as? String ?? "Deepgram error") }
            return
        }
        let isFinal = object["is_final"] as? Bool ?? false
        let speechFinal = object["speech_final"] as? Bool ?? false
        let start = object["start"] as? Double ?? 0
        let duration = object["duration"] as? Double ?? 0
        let channel = object["channel"] as? [String: Any]
        let alternatives = channel?["alternatives"] as? [[String: Any]]
        let alternative = alternatives?.first
        let transcript = alternative?["transcript"] as? String ?? ""
        guard !transcript.isEmpty else { return }
        let words = (alternative?["words"] as? [[String: Any]] ?? []).compactMap { word -> DeepgramWord? in
            guard let start = word["start"] as? Double,
                  let end = word["end"] as? Double else { return nil }
            let text = word["punctuated_word"] as? String
                ?? word["word"] as? String
                ?? ""
            guard !text.isEmpty else { return nil }
            return DeepgramWord(text: text, start: start, end: end)
        }
        let result = DeepgramResult(text: transcript, isFinal: isFinal,
                                    speechFinal: speechFinal, start: start,
                                    duration: duration, words: words)
        DispatchQueue.main.async { self.onTranscript?(result) }
    }
}

final class DeepgramFileClient {
    private let keychain = KeychainStore()
    private let session: URLSession

    init() {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.waitsForConnectivity = false
        session = URLSession(configuration: configuration)
    }

    func transcribe(fileURL: URL, completion: @escaping (Result<String, Error>) -> Void) {
        guard let key = keychain.read(), !key.isEmpty else {
            completion(.failure(NSError(domain: "AquaVoiceNativePoC", code: 1,
                                        userInfo: [NSLocalizedDescriptionKey: "Deepgram APIキーがKeychainにありません"])))
            return
        }

        var components = URLComponents(string: "https://api.deepgram.com/v1/listen")!
        components.queryItems = [
            URLQueryItem(name: "model", value: "nova-3"),
            URLQueryItem(name: "language", value: "ja"),
            URLQueryItem(name: "encoding", value: "linear16"),
            URLQueryItem(name: "sample_rate", value: String(Int(sampleRate))),
            URLQueryItem(name: "channels", value: "1"),
            URLQueryItem(name: "smart_format", value: "true")
        ]
        var request = URLRequest(url: components.url!)
        request.httpMethod = "POST"
        request.timeoutInterval = 60
        request.setValue("Token \(key)", forHTTPHeaderField: "Authorization")
        request.setValue("audio/wav", forHTTPHeaderField: "Content-Type")

        session.uploadTask(with: request, fromFile: fileURL) { data, response, error in
            if let error {
                completion(.failure(error))
                return
            }
            if let http = response as? HTTPURLResponse, !(200..<300).contains(http.statusCode) {
                let body = data.flatMap { String(data: $0, encoding: .utf8) } ?? ""
                completion(.failure(NSError(domain: "AquaVoiceNativePoC", code: http.statusCode,
                                            userInfo: [NSLocalizedDescriptionKey: "Deepgram再送失敗 (HTTP \(http.statusCode)): \(body)"])))
                return
            }
            guard let data,
                  let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let results = object["results"] as? [String: Any],
                  let channels = results["channels"] as? [[String: Any]],
                  let alternatives = channels.first?["alternatives"] as? [[String: Any]],
                  let transcript = alternatives.first?["transcript"] as? String else {
                completion(.failure(NSError(domain: "AquaVoiceNativePoC", code: 2,
                                            userInfo: [NSLocalizedDescriptionKey: "Deepgram再送結果を解析できません"])))
                return
            }
            completion(.success(transcript))
        }.resume()
    }
}

// MARK: - Native microphone capture

struct DiagnosticRecording {
    let url: URL
    let byteCount: Int
    let duration: TimeInterval
}

final class DiagnosticWAVRecorder {
    private let fileHandle: FileHandle
    private let lock = NSLock()
    private(set) var byteCount = 0
    private var finished = false
    let url: URL

    init?() {
        let fileManager = FileManager.default
        guard let applicationSupport = fileManager.urls(for: .applicationSupportDirectory, in: .userDomainMask).first else {
            return nil
        }
        let directory = applicationSupport
            .appendingPathComponent("AquaVoiceNativePoC", isDirectory: true)
            .appendingPathComponent("diagnostics", isDirectory: true)
        do {
            try fileManager.createDirectory(at: directory, withIntermediateDirectories: true)
            url = directory.appendingPathComponent("recording-\(Int(Date().timeIntervalSince1970 * 1000)).wav")
            fileManager.createFile(atPath: url.path, contents: Data(repeating: 0, count: 44))
            guard let handle = FileHandle(forWritingAtPath: url.path) else { return nil }
            fileHandle = handle
            handle.seekToEndOfFile()
        } catch {
            return nil
        }
    }

    func append(_ data: Data) {
        lock.lock()
        defer { lock.unlock() }
        guard !finished else { return }
        fileHandle.write(data)
        byteCount += data.count
    }

    func finish() -> DiagnosticRecording {
        lock.lock()
        defer { lock.unlock() }
        if !finished {
            fileHandle.seek(toFileOffset: 0)
            fileHandle.write(Self.wavHeader(dataByteCount: byteCount))
            fileHandle.synchronizeFile()
            fileHandle.closeFile()
            finished = true
        }
        return DiagnosticRecording(url: url, byteCount: byteCount,
                                   duration: Double(byteCount) / (2.0 * sampleRate))
    }

    private static func wavHeader(dataByteCount: Int) -> Data {
        let dataSize = UInt32(min(dataByteCount, Int(UInt32.max)))
        let riffSize = dataSize + 36
        var header = Data()
        header.append(contentsOf: Array("RIFF".utf8))
        header.append(littleEndian: riffSize)
        header.append(contentsOf: Array("WAVE".utf8))
        header.append(contentsOf: Array("fmt ".utf8))
        header.append(littleEndian: UInt32(16))
        header.append(littleEndian: UInt16(1))
        header.append(littleEndian: UInt16(1))
        header.append(littleEndian: UInt32(Int(sampleRate)))
        header.append(littleEndian: UInt32(Int(sampleRate) * 2))
        header.append(littleEndian: UInt16(2))
        header.append(littleEndian: UInt16(16))
        header.append(contentsOf: Array("data".utf8))
        header.append(littleEndian: dataSize)
        return header
    }
}

private extension Data {
    mutating func append<T: FixedWidthInteger>(littleEndian value: T) {
        var value = value.littleEndian
        Swift.withUnsafeBytes(of: &value) { append(contentsOf: $0) }
    }
}

final class MicrophoneCapture {
    var onAudio: ((Data) -> Void)?
    var onFirstAudio: (() -> Void)?
    var onError: ((String) -> Void)?

    private let engine = AVAudioEngine()
    private var converter: AVAudioConverter?
    private var outputFormat: AVAudioFormat?
    private var sentFirstAudio = false
    private var recorder: DiagnosticWAVRecorder?
    private var pendingPCM = Data()
    private let networkChunkBytes = Int(sampleRate * 0.020) * 2

    func start(saveDiagnosticRecording: Bool) -> URL? {
        let input = engine.inputNode
        let inputFormat = input.inputFormat(forBus: 0)
        guard let output = AVAudioFormat(commonFormat: .pcmFormatInt16,
                                         sampleRate: sampleRate,
                                         channels: 1,
                                         interleaved: true) else {
            onError?("出力音声フォーマットを作れません")
            return nil
        }
        outputFormat = output
        converter = AVAudioConverter(from: inputFormat, to: output)
        sentFirstAudio = false
        pendingPCM.removeAll(keepingCapacity: true)
        let recorder = saveDiagnosticRecording ? DiagnosticWAVRecorder() : nil
        self.recorder = recorder

        input.removeTap(onBus: 0)
        // About 20–25 ms per callback on common 44.1/48 kHz devices. This
        // reduces WebSocket message overhead while keeping the capture path
        // responsive enough for hold-to-dictate input.
        input.installTap(onBus: 0, bufferSize: 1024, format: inputFormat) { [weak self] buffer, _ in
            guard let self, let converter = self.converter, let output = self.outputFormat else { return }
            let ratio = output.sampleRate / inputFormat.sampleRate
            let capacity = AVAudioFrameCount(Double(buffer.frameLength) * ratio + 64)
            guard let converted = AVAudioPCMBuffer(pcmFormat: output, frameCapacity: capacity) else { return }
            var consumed = false
            var conversionError: NSError?
            converter.convert(to: converted, error: &conversionError) { _, status in
                if consumed {
                    status.pointee = .noDataNow
                    return nil
                }
                consumed = true
                status.pointee = .haveData
                return buffer
            }
            if let conversionError {
                DispatchQueue.main.async { self.onError?("音声変換失敗: \(conversionError.localizedDescription)") }
                return
            }
            guard converted.frameLength > 0 else { return }
            let list = converted.audioBufferList.pointee.mBuffers
            guard let pointer = list.mData else { return }
            let data = Data(bytes: pointer, count: Int(list.mDataByteSize))
            recorder?.append(data)
            if !self.sentFirstAudio {
                self.sentFirstAudio = true
                DispatchQueue.main.async { self.onFirstAudio?() }
            }
            self.pendingPCM.append(data)
            while self.pendingPCM.count >= self.networkChunkBytes {
                let chunk = Data(self.pendingPCM.prefix(self.networkChunkBytes))
                self.pendingPCM.removeFirst(self.networkChunkBytes)
                self.onAudio?(chunk)
            }
        }

        do {
            try engine.start()
            return recorder?.url
        } catch {
            onError?("マイク開始失敗: \(error.localizedDescription)")
            return nil
        }
    }

    func stop() -> DiagnosticRecording? {
        engine.inputNode.removeTap(onBus: 0)
        engine.stop()
        if !pendingPCM.isEmpty {
            onAudio?(pendingPCM)
            pendingPCM.removeAll(keepingCapacity: true)
        }
        let recording = recorder?.finish()
        recorder = nil
        return recording
    }
}

// MARK: - Accessibility text insertion

enum TextInjector {
    static func requestPermission() {
        let options = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary
        _ = AXIsProcessTrustedWithOptions(options)
    }

    static func paste(_ text: String) {
        guard !text.isEmpty else { return }
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        pasteboard.setString(text, forType: .string)
        let source = CGEventSource(stateID: .hidSystemState)
        let keyDown = CGEvent(keyboardEventSource: source, virtualKey: 9, keyDown: true)
        let keyUp = CGEvent(keyboardEventSource: source, virtualKey: 9, keyDown: false)
        keyDown?.flags = .maskCommand
        keyUp?.flags = .maskCommand
        keyDown?.post(tap: .cghidEventTap)
        keyUp?.post(tap: .cghidEventTap)
    }
}

// MARK: - Bottom-center recording HUD

@MainActor
final class HUDController: ObservableObject {
    private static let scale: CGFloat = 1.0 / 3.0

    @Published private(set) var active = false
    @Published private(set) var level: CGFloat = 0.2

    private var panel: NSPanel?

    init() {
        let panel = NSPanel(
            contentRect: NSRect(x: 0, y: 0, width: 112, height: 24),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = false
        panel.level = .statusBar
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary]
        panel.ignoresMouseEvents = true
        panel.hidesOnDeactivate = false
        self.panel = panel
        panel.contentView = NSHostingView(rootView: HUDView(controller: self))
        positionPanel()
        panel.orderFrontRegardless()
    }

    func setActive(_ value: Bool) {
        guard active != value else { return }
        active = value
        positionPanel()
        panel?.orderFrontRegardless()
    }

    func setLevel(_ value: CGFloat) {
        level = min(1, max(0.05, value))
    }

    private func positionPanel() {
        guard let panel else { return }
        let width: CGFloat = (active ? 222 : 112) * Self.scale
        let height: CGFloat = (active ? 68 : 24) * Self.scale
        let screen = NSScreen.main ?? NSScreen.screens.first
        let visible = screen?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
        panel.setContentSize(NSSize(width: width, height: height))
        panel.setFrameOrigin(NSPoint(
            x: visible.midX - width / 2,
            y: visible.minY + 24
        ))
    }
}

private struct HUDView: View {
    @ObservedObject var controller: HUDController
    private let scale: CGFloat = 1.0 / 3.0

    var body: some View {
        Group {
            if controller.active {
                activeView
            } else {
                Capsule()
                    .fill(Color.black.opacity(0.92))
                    .overlay(Capsule().stroke(Color.white.opacity(0.22), lineWidth: 1))
            }
        }
        .frame(
            width: (controller.active ? 222 : 112) * scale,
            height: (controller.active ? 68 : 24) * scale
        )
        .animation(.easeOut(duration: 0.16), value: controller.active)
    }

    private var activeView: some View {
        HStack(spacing: 14 * scale) {
            HUDActivityOrb()
            HUDWaveform(level: controller.level)
        }
        .padding(.horizontal, 17 * scale)
        .frame(width: 222 * scale, height: 68 * scale)
        .background(Capsule().fill(Color.black.opacity(0.94)))
        .overlay(Capsule().stroke(Color.white.opacity(0.2), lineWidth: 1))
        .shadow(color: .black.opacity(0.45), radius: 12 * scale, y: 4 * scale)
    }
}

private struct HUDActivityOrb: View {
    private let scale: CGFloat = 1.0 / 3.0

    var body: some View {
        Circle()
            .fill(RadialGradient(
                colors: [Color(red: 0.46, green: 0.75, blue: 1.0), Color.blue],
                center: .topLeading,
                startRadius: 2 * scale,
                endRadius: 24 * scale
            ))
            .frame(width: 28 * scale, height: 28 * scale)
            .shadow(color: .blue.opacity(0.8), radius: 8 * scale)
    }
}

private struct HUDWaveform: View {
    let level: CGFloat
    private let scale: CGFloat = 1.0 / 3.0

    var body: some View {
        TimelineView(.animation(minimumInterval: 0.06)) { context in
            let time = context.date.timeIntervalSinceReferenceDate
            HStack(alignment: .center, spacing: 3 * scale) {
                ForEach(0..<17, id: \.self) { index in
                    HUDWaveformBar(index: index, time: time, level: level)
                }
            }
            .frame(height: 42 * scale)
        }
    }
}

private struct HUDWaveformBar: View {
    let index: Int
    let time: TimeInterval
    let level: CGFloat
    private let scale: CGFloat = 1.0 / 3.0

    var body: some View {
        let phase = abs(sin(time * 7.0 + Double(index) * 0.72))
        let height = (5 + CGFloat(phase) * (22 + level * 18)) * scale
        Capsule()
            .fill(Color.white.opacity(0.48 + phase * 0.42))
            .frame(width: 3 * scale, height: height)
    }
}

// MARK: - Controller and hotkey

@MainActor
final class SpeechController: ObservableObject {
    @Published var status = "停止中"
    @Published var transcript = ""
    @Published var partial = ""
    @Published var metrics = ""
    @Published var apiKey = ""
    @Published var hasKey = false
    @Published var diagnosticPath = ""
    @Published var realtimeLogPath = ""
    @Published var replayTranscript = ""

    private let keychain = KeychainStore()
    private let hud = HUDController()
    private let client = DeepgramClient()
    private let fileClient = DeepgramFileClient()
    private let microphone = MicrophoneCapture()
    private var startedAt: Date?
    private var firstAudioAt: Date?
    private var firstTextAt: Date?
    private var firstFinalAt: Date?
    private var committedTranscript = ""
    private var pendingText = ""
    private var stopping = false
    private var hudDismissWorkItem: DispatchWorkItem?
    private var hudDismissAt: Date?
    private let hudDismissDelay: TimeInterval = 0.6

    init() {
        hasKey = !(keychain.read() ?? "").isEmpty
        client.onDebugLogURL = { [weak self] url in
            Task { @MainActor in self?.realtimeLogPath = url.path }
        }
        client.onConnected = { [weak self] in
            Task { @MainActor in
                guard let self, self.startedAt != nil else { return }
                self.status = "録音中"
            }
        }
        client.onTranscript = { [weak self] result in
            Task { @MainActor in
                guard let self else { return }
                if self.firstTextAt == nil { self.firstTextAt = Date() }
                if result.isFinal {
                    if self.firstFinalAt == nil { self.firstFinalAt = Date() }
                }
                self.consume(result)
                self.refreshMetrics()
            }
        }
        client.onError = { [weak self] message in
            Task { @MainActor in
                guard let self, self.startedAt != nil else { return }
                self.status = "エラー"
                self.metrics = message
                if self.stopping {
                    self.scheduleHUDDismiss()
                } else {
                    self.hud.setActive(false)
                }
            }
        }
        client.onClosed = { [weak self] in
            Task { @MainActor in
                guard let self else { return }
                self.status = "停止中"
                if self.stopping {
                    // The WebSocket may close before the visual grace period
                    // expires. Keep the expanded HUD until the fixed deadline.
                    self.scheduleHUDDismiss()
                } else {
                    self.hud.setActive(false)
                }
            }
        }
        microphone.onAudio = { [weak self] data in self?.client.sendAudio(data) }
        microphone.onFirstAudio = { [weak self] in
            Task { @MainActor in
                self?.firstAudioAt = Date()
                self?.refreshMetrics()
            }
        }
        microphone.onError = { [weak self] message in
            Task { @MainActor in
                self?.status = "エラー"
                self?.metrics = message
                if self?.stopping == true {
                    self?.scheduleHUDDismiss()
                } else {
                    self?.hud.setActive(false)
                }
            }
        }
        TextInjector.requestPermission()
    }

    func saveKey() {
        let trimmed = apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        hasKey = keychain.save(trimmed)
        if hasKey { apiKey = ""; status = "キー保存済み" }
    }

    func start() {
        guard hasKey else { status = "先にAPIキーを保存してください"; return }
        guard startedAt == nil else { return }
        hudDismissWorkItem?.cancel()
        hudDismissWorkItem = nil
        hudDismissAt = nil
        stopping = false
        transcript = ""
        partial = ""
        committedTranscript = ""
        pendingText = ""
        metrics = ""
        diagnosticPath = ""
        realtimeLogPath = ""
        replayTranscript = ""
        startedAt = Date()
        firstAudioAt = nil
        firstTextAt = nil
        firstFinalAt = nil
        status = "録音中（接続待ち）"
        client.connect()
        beginMicrophone()
    }

    func stop() {
        guard startedAt != nil else { return }
        stopping = true
        let recording = microphone.stop()
        hudDismissAt = Date().addingTimeInterval(hudDismissDelay)
        scheduleHUDDismiss()
        client.finish()
        status = "確定中"
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) { [weak self] in
            guard let self else { return }
            let result = (self.transcript + self.partial).trimmingCharacters(in: .whitespacesAndNewlines)
            if !result.isEmpty { TextInjector.paste(result) }
            self.client.cancel()
            self.startedAt = nil
            self.partial = ""
            self.refreshMetrics()
            if let recording {
                self.diagnosticPath = recording.url.path
                self.metrics += self.metrics.isEmpty ?
                    "診断録音 \(String(format: "%.2f", recording.duration))秒 / \(recording.byteCount) bytes" :
                    " / 診断録音 \(String(format: "%.2f", recording.duration))秒 / \(recording.byteCount) bytes"
                self.status = "再送中"
                self.fileClient.transcribe(fileURL: recording.url) { [weak self] result in
                    Task { @MainActor in
                        guard let self else { return }
                        switch result {
                        case .success(let transcript):
                            self.replayTranscript = transcript
                            self.status = "停止中"
                        case .failure(let error):
                            self.replayTranscript = "再送エラー: \(error.localizedDescription)"
                            self.status = "停止中"
                        }
                    }
                }
            } else {
                self.status = "停止中"
            }
        }
    }

    private func beginMicrophone() {
        status = "録音中（接続待ち）"
        hud.setActive(true)
        _ = microphone.start(saveDiagnosticRecording: true)
    }

    private func scheduleHUDDismiss() {
        hudDismissWorkItem?.cancel()
        let dismissAt = hudDismissAt ?? Date().addingTimeInterval(hudDismissDelay)
        hudDismissAt = dismissAt
        let workItem = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.hud.setActive(false)
            self.hudDismissWorkItem = nil
            self.hudDismissAt = nil
            self.stopping = false
        }
        hudDismissWorkItem = workItem
        let delay = max(0, dismissAt.timeIntervalSinceNow)
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: workItem)
    }

    private func consume(_ result: DeepgramResult) {
        if result.isFinal {
            if result.speechFinal {
                committedTranscript += mergeText(pendingText, result.text)
                pendingText = ""
            } else {
                // Deepgram may finalize an earlier time range while a prior
                // interim result already contains words from the next range.
                // Keep the suffix instead of discarding that interim result.
                if pendingText.hasPrefix(result.text) {
                    committedTranscript += result.text
                    pendingText = String(pendingText.dropFirst(result.text.count))
                } else {
                    committedTranscript += result.text
                    pendingText = ""
                }
            }
        } else {
            if result.text.hasPrefix(committedTranscript) {
                pendingText = String(result.text.dropFirst(committedTranscript.count))
            } else {
                pendingText = mergeText(pendingText, result.text)
            }
        }

        transcript = committedTranscript
        partial = pendingText
    }

    private func mergeText(_ existing: String, _ incoming: String) -> String {
        guard !existing.isEmpty else { return incoming }
        guard !incoming.isEmpty else { return existing }
        if incoming.hasPrefix(existing) { return incoming }
        if existing.hasPrefix(incoming) { return existing }

        let maxOverlap = min(existing.count, incoming.count)
        for length in stride(from: maxOverlap, through: 1, by: -1) {
            let existingSuffix = String(existing.suffix(length))
            let incomingPrefix = String(incoming.prefix(length))
            if existingSuffix == incomingPrefix {
                return existing + String(incoming.dropFirst(length))
            }
        }
        return existing + incoming
    }

    private func refreshMetrics() {
        guard let firstAudioAt else { return }
        var values: [String] = []
        if let firstTextAt { values.append("初回文字 \(Int(firstTextAt.timeIntervalSince(firstAudioAt) * 1000))ms") }
        if let firstFinalAt { values.append("初回確定 \(Int(firstFinalAt.timeIntervalSince(firstAudioAt) * 1000))ms") }
        metrics = values.joined(separator: " / ")
    }
}

final class HotkeyMonitor {
    private var globalDown: Any?
    private var globalUp: Any?
    private var globalFlags: Any?
    private var localDown: Any?
    private var localUp: Any?
    private var localFlags: Any?
    private var pressed = false

    func start(onPress: @escaping () -> Void, onRelease: @escaping () -> Void) {
        let down: (NSEvent) -> Void = { [weak self] event in
            guard let self, event.keyCode == 13, event.modifierFlags.contains(.option), !self.pressed else { return }
            self.pressed = true
            onPress()
        }
        let up: (NSEvent) -> Void = { [weak self] event in
            guard let self, event.keyCode == 13, self.pressed else { return }
            self.pressed = false
            onRelease()
        }
        let flags: (NSEvent) -> Void = { [weak self] event in
            guard let self else { return }
            // The physical Fn/globe key is delivered as flagsChanged, not keyDown/keyUp.
            let fnPressed = event.modifierFlags.contains(.function)
            if fnPressed && !self.pressed {
                self.pressed = true
                onPress()
            } else if !fnPressed && self.pressed {
                self.pressed = false
                onRelease()
            }
        }
        globalDown = NSEvent.addGlobalMonitorForEvents(matching: .keyDown, handler: down)
        globalUp = NSEvent.addGlobalMonitorForEvents(matching: .keyUp, handler: up)
        globalFlags = NSEvent.addGlobalMonitorForEvents(matching: .flagsChanged, handler: flags)
        localDown = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in down(event); return event }
        localUp = NSEvent.addLocalMonitorForEvents(matching: .keyUp) { event in up(event); return event }
        localFlags = NSEvent.addLocalMonitorForEvents(matching: .flagsChanged) { event in flags(event); return event }
    }

    deinit {
        [globalDown, globalUp, globalFlags, localDown, localUp, localFlags]
            .compactMap { $0 }
            .forEach(NSEvent.removeMonitor)
    }
}

// MARK: - SwiftUI menu bar UI

struct ContentView: View {
    @ObservedObject var controller: SpeechController

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("AquaVoice Native PoC").font(.headline)
            Text(controller.status).foregroundStyle(.secondary)
            if !controller.metrics.isEmpty { Text(controller.metrics).font(.caption) }
            Divider()
            if !controller.hasKey {
                SecureField("Deepgram APIキー", text: $controller.apiKey)
                Button("キーを保存") { controller.saveKey() }
                Text("Keychainとローカル保護ファイルに保存されます").font(.caption2).foregroundStyle(.secondary)
            } else {
                Text(controller.transcript + controller.partial)
                    .frame(width: 320, alignment: .leading)
                    .textSelection(.enabled)
                if !controller.replayTranscript.isEmpty {
                    Divider()
                    Text("同じ録音の再送結果")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Text(controller.replayTranscript)
                        .frame(width: 320, alignment: .leading)
                        .textSelection(.enabled)
                }
                if !controller.diagnosticPath.isEmpty {
                    Text("診断録音: \(controller.diagnosticPath)")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .textSelection(.enabled)
                }
                if !controller.realtimeLogPath.isEmpty {
                    Text("リアルタイムログ: \(controller.realtimeLogPath)")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .textSelection(.enabled)
                }
                HStack {
                    Button("開始") { controller.start() }.disabled(controller.status == "録音中" || controller.status == "接続中")
                    Button("停止して貼り付け") { controller.stop() }.disabled(controller.status != "録音中" && controller.status != "確定中")
                }
                Text("Fn または ⌥Wを押している間だけ録音").font(.caption2).foregroundStyle(.secondary)
            }
            Divider()
            Button("終了") { NSApplication.shared.terminate(nil) }
        }
        .padding(14)
        .frame(width: 360)
    }
}

@main
struct AquaVoiceNativePoCApp: App {
    @StateObject private var controller: SpeechController
    private let hotkey: HotkeyMonitor

    init() {
        TextInjector.requestPermission()
        let controller = SpeechController()
        _controller = StateObject(wrappedValue: controller)
        hotkey = HotkeyMonitor()
        hotkey.start(
            onPress: { Task { @MainActor in controller.start() } },
            onRelease: { Task { @MainActor in controller.stop() } }
        )
    }

    var body: some Scene {
        MenuBarExtra("AquaVoice PoC", systemImage: "waveform") {
            ContentView(controller: controller)
        }
        .menuBarExtraStyle(.window)
    }
}
