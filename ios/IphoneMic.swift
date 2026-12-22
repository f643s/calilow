import SwiftUI
import AVFoundation
import Network
import UIKit

// ---- knobs --------------------------------------------------------------
private let kPort: UInt16 = 22222              // usbmuxd tunnel target (iproxy 22222 22222)
private let kSampleRate: Double = 48_000
private let kIOBufferDuration: TimeInterval = 0.005   // 5 ms — iOS may clamp to nearest supported
private let kTapFrames: AVAudioFrameCount = 240       // 5 ms @ 48 k
private let kChannelCount: UInt32 = 1
private let kHeaderFmt: UInt32 = 1                    // 1 = s16le
// ------------------------------------------------------------------------

private func appendLE(_ d: inout Data, _ v: UInt32) {
    var le = v.littleEndian
    withUnsafeBytes(of: &le) { d.append(contentsOf: $0) }
}

enum MicError: LocalizedError {
    case format
    var errorDescription: String? {
        switch self {
        case .format: return "Could not build audio format / converter"
        }
    }
}

final class MicServer: ObservableObject {
    @Published private(set) var running = false
    @Published private(set) var statusText = "idle"
    @Published private(set) var clientCount = 0

    private let queue = DispatchQueue(label: "iphonemic.io", qos: .userInteractive)
    private var engine: AVAudioEngine?
    private var listener: NWListener?
    private var conns: [ObjectIdentifier: NWConnection] = [:]

    private lazy var header: Data = {
        var d = Data()
        d.append(contentsOf: Array("IMIC".utf8))
        appendLE(&d, UInt32(kSampleRate))
        appendLE(&d, kChannelCount)
        appendLE(&d, kHeaderFmt)
        return d
    }()

    // MARK: lifecycle

    func start() {
        guard !running else { return }
        running = true

        do {
            let session = AVAudioSession.sharedInstance()
            // .measurement = no AGC / noise suppression / echo cancellation (that stuff costs latency)
            try session.setCategory(.record, mode: .measurement)
            try session.setPreferredSampleRate(kSampleRate)
            try session.setPreferredIOBufferDuration(kIOBufferDuration)
            try? session.setPreferredInputNumberOfChannels(1)
            try session.setActive(true)

            try startListener()

            let engine = AVAudioEngine()
            let input = engine.inputNode
            let inFormat = input.outputFormat(forBus: 0)
            guard inFormat.sampleRate > 0,
                  let outFormat = AVAudioFormat(commonFormat: .pcmFormatInt16,
                                                sampleRate: kSampleRate,
                                                channels: 1,
                                                interleaved: true),
                  let converter = AVAudioConverter(from: inFormat, to: outFormat)
            else { throw MicError.format }

            input.installTap(onBus: 0, bufferSize: kTapFrames, format: inFormat) { [weak self] buffer, _ in
                self?.handle(buffer: buffer, converter: converter, outFormat: outFormat)
            }

            engine.prepare()
            try engine.start()
            self.engine = engine

            UIApplication.shared.isIdleTimerDisabled = true
            let rate = inFormat.sampleRate
            DispatchQueue.main.async {
                self.statusText = String(format: "running — %.0f Hz → %d Hz, buf %.0f ms", rate, Int(kSampleRate), kIOBufferDuration * 1000)
            }
        } catch {
            tearDown()
            setStatus("error: \(error.localizedDescription)")
            DispatchQueue.main.async { self.running = false }
        }
    }

    func stop() {
        tearDown()
        DispatchQueue.main.async {
            self.running = false
            self.clientCount = 0
            self.statusText = "idle"
        }
    }

    private func tearDown() {
        queue.sync {
            for c in conns.values { c.cancel() }
            conns.removeAll()
            listener?.cancel()
            listener = nil
        }
        engine?.inputNode.removeTap(onBus: 0)
        engine?.stop()
        engine = nil
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
        UIApplication.shared.isIdleTimerDisabled = false
    }

    // MARK: capture

    private func handle(buffer: AVAudioPCMBuffer, converter: AVAudioConverter, outFormat: AVAudioFormat) {
        let ratio = outFormat.sampleRate / buffer.format.sampleRate
        let capacity = AVAudioFrameCount(Double(buffer.frameLength) * ratio) + 64
        guard let out = AVAudioPCMBuffer(pcmFormat: outFormat, frameCapacity: capacity) else { return }

        var consumed = false
        var err: NSError?
        let status = converter.convert(to: out, error: &err) { _, outStatus in
            if consumed {
                outStatus.pointee = .noDataNow
                return nil
            }
            consumed = true
            outStatus.pointee = .haveData
            return buffer
        }

        guard status == .haveData || status == .inputRanDry,
              out.frameLength > 0,
              let ptr = out.int16ChannelData?[0]
        else { return }

        let data = Data(bytes: ptr, count: Int(out.frameLength) * MemoryLayout<Int16>.size)
        queue.async { [weak self] in
            guard let self, !self.conns.isEmpty else { return }
            for c in self.conns.values {
                c.send(content: data, completion: .idempotent)
            }
        }
    }

    // MARK: usbmuxd-reachable TCP

    private func startListener() throws {
        let params = NWParameters.tcp
        if let tcp = params.defaultProtocolStack.transportProtocol as? NWProtocolTCP.Options {
            tcp.noDelay = true          // no Nagle — every frame matters
            tcp.enableKeepalive = true
        }
        let listener = try NWListener(using: params, on: NWEndpoint.Port(rawValue: kPort)!)
        listener.newConnectionHandler = { [weak self] conn in self?.accept(conn) }
        listener.stateUpdateHandler = { [weak self] state in
            // this fires on `queue` — stop() must run off it or queue.sync in tearDown deadlocks
            switch state {
            case .failed(let err):
                self?.setStatus("listener: \(err.localizedDescription)")
                DispatchQueue.main.async { self?.stop() }
            case .waiting(let err):
                self?.setStatus("listener waiting: \(err.localizedDescription)")
            default:
                break
            }
        }
        listener.start(queue: queue)
        self.listener = listener
    }

    private func accept(_ conn: NWConnection) {
        let id = ObjectIdentifier(conn)
        conn.stateUpdateHandler = { [weak self] state in
            guard let self else { return }
            switch state {
            case .ready:
                self.queue.async {
                    self.conns[id] = conn
                    conn.send(content: self.header, completion: .idempotent)
                    self.publishClientCount()
                }
                self.drain(conn)
            case .failed, .cancelled:
                self.drop(id)
            default:
                break
            }
        }
        conn.start(queue: queue)
    }

    /// Keep reading so we notice when the host goes away.
    private func drain(_ conn: NWConnection) {
        conn.receive(minimumIncompleteLength: 1, maximumLength: 1024) { [weak self] _, _, isComplete, error in
            if isComplete || error != nil {
                self?.drop(ObjectIdentifier(conn))
                return
            }
            self?.drain(conn)
        }
    }

    private func drop(_ id: ObjectIdentifier) {
        queue.async { [weak self] in
            guard let self else { return }
            if let c = self.conns.removeValue(forKey: id) { c.cancel() }
            self.publishClientCount()
        }
    }

    private func publishClientCount() {
        let n = conns.count
        DispatchQueue.main.async { self.clientCount = n }
    }

    private func setStatus(_ text: String) {
        DispatchQueue.main.async { self.statusText = text }
    }
}

// MARK: UI

struct ContentView: View {
    @StateObject private var mic = MicServer()

    var body: some View {
        VStack(spacing: 24) {
            Text("iPhone Mic").font(.largeTitle.bold())
            Text(mic.statusText).font(.callout).foregroundStyle(.secondary)
            Text("host clients: \(mic.clientCount)")
                .font(.callout).monospacedDigit()
            Button(mic.running ? "Stop" : "Start") {
                mic.running ? mic.stop() : mic.start()
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.large)
            Text("Keep this app in the foreground — iOS pauses capture when it's backgrounded. The screen stays on while running.")
                .font(.footnote)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
        }
        .padding(32)
    }
}

@main
struct IphoneMicApp: App {
    var body: some Scene {
        WindowGroup { ContentView() }
    }
}
