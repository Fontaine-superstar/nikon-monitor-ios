import Foundation
import AVFoundation
import Combine
import CoreFoundation

/// Live microphone level meter for the "麦克风信息" card.
///
/// Uses `AVAudioEngine`'s input tap: computes RMS per input channel in dBFS and publishes a
/// smoothed level (fast attack, ~32 dB/s release) at ~20 Hz. Two channels are always reported:
/// mono inputs (the usual case for the iPhone's built-in mic array) are mirrored so both bars
/// move like the reference camera UI.
///
/// Robustness notes (why the card used to sit at -60 dB):
/// - Permission is checked through `AVAudioApplication` on iOS 17+ (the old AVAudioSession
///   permission API is deprecated and can misreport on recent iOS releases).
/// - The session uses `.record` + `.measurement` (no output route involved) and the engine is
///   rebuilt from scratch for every start.
/// - Interruptions, route changes and media-services resets rebuild the tap; a watchdog restarts
///   the engine when no audio buffer arrives within 2 s, and every step is written to the
///   diagnostic log so a real-device trace shows exactly where capture stopped.
final class MicrophoneMeter: ObservableObject {
    /// Smoothed channel levels in dBFS, clamped to -60 … 0. Always two entries.
    @Published private(set) var levels: [Float] = [-60, -60]
    @Published private(set) var active = false
    /// Short caption when the meter cannot run (permission denied, no input, engine failure).
    @Published private(set) var status: String?

    /// Diagnostic sink wired to the app log by ContentView.
    var logHandler: ((String) -> Void)?

    private var engine: AVAudioEngine?
    private var running = false
    private var wantsRunning = false
    private var restarts = 0
    private var observers: [NSObjectProtocol] = []

    // Touched from the audio I/O thread and from the main thread → guarded by `tapLock`.
    private let tapLock = NSLock()
    private var smoothed: [Float] = [-60, -60]
    private var lastPublish: CFTimeInterval = 0
    private var lastIngest: CFTimeInterval = 0
    private var firstBufferPending = true
    private var channelCount = 1

    deinit {
        for o in observers { NotificationCenter.default.removeObserver(o) }
        engine?.inputNode.removeTap(onBus: 0)
        engine?.stop()
    }

    private func log(_ text: String) {
        DispatchQueue.main.async { [weak self] in self?.logHandler?(text) }
    }

    /// Called whenever the UI enters / leaves the picture page or the app changes scene phase.
    func setActive(_ on: Bool) {
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            if on {
                if !self.wantsRunning {
                    self.wantsRunning = true
                    self.restarts = 0
                    self.startIfPossible()
                } else if !self.running {
                    self.startIfPossible()
                }
            } else {
                self.wantsRunning = false
                self.restarts = 0
                self.teardown()
                self.status = nil
            }
        }
    }

    // MARK: - Permission

    private enum Permission { case granted, denied, undetermined }

    private func permission() -> Permission {
        if #available(iOS 17.0, *) {
            switch AVAudioApplication.shared.recordPermission {
            case .granted: return .granted
            case .denied: return .denied
            case .undetermined: return .undetermined
            @unknown default: return .undetermined
            }
        } else {
            switch AVAudioSession.sharedInstance().recordPermission {
            case .granted: return .granted
            case .denied: return .denied
            case .undetermined: return .undetermined
            @unknown default: return .undetermined
            }
        }
    }

    private func requestPermission(_ completion: @escaping (Bool) -> Void) {
        if #available(iOS 17.0, *) {
            AVAudioApplication.requestRecordPermission { granted in completion(granted) }
        } else {
            AVAudioSession.sharedInstance().requestRecordPermission { granted in completion(granted) }
        }
    }

    // MARK: - Lifecycle (main thread)

    private func startIfPossible() {
        guard wantsRunning, !running else { return }
        switch permission() {
        case .granted:
            begin()
        case .denied:
            status = "未授权麦克风"
            active = false
            log("麦克风: 权限被拒绝，请在 设置 > Nikon Monitor 中开启麦克风")
        case .undetermined:
            status = "等待麦克风授权…"
            active = false
            log("麦克风: 请求录音权限")
            requestPermission { [weak self] granted in
                DispatchQueue.main.async {
                    guard let self else { return }
                    self.log("麦克风: 授权结果=\(granted ? "允许" : "拒绝")")
                    if granted {
                        self.startIfPossible()
                    } else {
                        self.status = "未授权麦克风"
                        self.active = false
                    }
                }
            }
        }
    }

    private func begin() {
        guard wantsRunning, !running else { return }
        do {
            let session = AVAudioSession.sharedInstance()
            // `.record` + `.measurement`: raw input only, no output route to conflict with a USB
            // accessory; the old `.playAndRecord` session could start but deliver silent buffers.
            try session.setCategory(.record, mode: .measurement, options: [])
            try session.setActive(true)
            observeSession()

            let engine = AVAudioEngine()
            self.engine = engine
            let input = engine.inputNode
            var format = input.outputFormat(forBus: 0)
            if format.channelCount == 0 || format.sampleRate == 0 { format = input.inputFormat(forBus: 0) }
            if format.channelCount == 0 || format.sampleRate == 0 {
                let rate = session.sampleRate > 0 ? session.sampleRate : 48000
                format = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: rate,
                                       channels: 1, interleaved: false) ?? AVAudioFormat()
            }
            let channels = Int(min(2, max(1, format.channelCount)))
            log("麦克风: 会话已激活 · 输入 \(Int(format.sampleRate))Hz \(format.channelCount)ch \(format.isInterleaved ? "interleaved" : "planar")")
            tapLock.lock()
            channelCount = channels
            smoothed = [-60, -60]
            lastPublish = 0
            lastIngest = 0
            firstBufferPending = true
            tapLock.unlock()

            input.removeTap(onBus: 0)
            input.installTap(onBus: 0, bufferSize: 1024, format: format) { [weak self] buffer, _ in
                self?.handle(buffer: buffer, channels: channels)
            }
            engine.prepare()
            try engine.start()
            running = true
            active = true
            status = nil
            log("麦克风: 引擎已启动（\(channels) 声道，第 \(restarts + 1) 次尝试）")
            scheduleWatchdog()
        } catch {
            active = false
            running = false
            status = "麦克风不可用"
            log("麦克风: 启动失败 \(error.localizedDescription)")
            if wantsRunning { scheduleRestart(reason: "启动失败", force: false) }
        }
    }

    /// Rebuilds the engine when the session is interrupted, the route changes or media services reset.
    private func observeSession() {
        guard observers.isEmpty else { return }
        let nc = NotificationCenter.default
        observers.append(nc.addObserver(forName: AVAudioSession.interruptionNotification, object: nil, queue: .main) { [weak self] note in
            guard let self else { return }
            let raw = (note.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt) ?? 0
            self.log("麦克风: 音频会话中断 type=\(raw)")
            if raw == AVAudioSession.InterruptionType.ended.rawValue, self.wantsRunning {
                self.teardown(stopSession: false)
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) { [weak self] in self?.startIfPossible() }
            }
        })
        observers.append(nc.addObserver(forName: AVAudioSession.routeChangeNotification, object: nil, queue: .main) { [weak self] note in
            guard let self, self.wantsRunning, self.running else { return }
            let raw = (note.userInfo?[AVAudioSessionRouteChangeReasonKey] as? UInt) ?? 0
            self.log("麦克风: 音频路由变化 reason=\(raw) · 重建采集")
            self.teardown(stopSession: false)
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) { [weak self] in self?.startIfPossible() }
        })
        observers.append(nc.addObserver(forName: AVAudioSession.mediaServicesWereResetNotification, object: nil, queue: .main) { [weak self] _ in
            guard let self, self.wantsRunning else { return }
            self.log("麦克风: 媒体服务重置 · 重建采集")
            self.teardown(stopSession: false)
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) { [weak self] in self?.startIfPossible() }
        })
    }

    /// If the engine reports "started" but no tap buffer arrives within 2 s (seen on real devices
    /// after the first start of a fresh session), rebuild the engine; give up after 4 tries.
    private func scheduleWatchdog() {
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.0) { [weak self] in
            guard let self, self.wantsRunning, self.running else { return }
            self.tapLock.lock()
            let last = self.lastIngest
            self.tapLock.unlock()
            guard last == 0 else { return }
            self.log("麦克风: 2 秒未收到音频缓冲，重建引擎")
            self.teardown(stopSession: false)
            self.scheduleRestart(reason: "未收到音频缓冲", force: true)
        }
    }

    private func scheduleRestart(reason: String, force: Bool) {
        if force || !running {
            restarts += 1
            if restarts > 4 {
                active = false
                status = "麦克风未采集到音频"
                log("麦克风: \(reason) · 已重试 \(restarts - 1) 次仍无电平，停止重试")
                return
            }
            log("麦克风: \(reason) · 0.4 秒后重试（第 \(restarts) 次）")
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) { [weak self] in
            guard let self, self.wantsRunning, !self.running else { return }
            self.startIfPossible()
        }
    }

    private func teardown(stopSession: Bool = true) {
        if let engine {
            engine.inputNode.removeTap(onBus: 0)
            engine.stop()
        }
        engine = nil
        running = false
        active = false
        if stopSession {
            try? AVAudioSession.sharedInstance().setActive(false, options: [.notifyOthersOnDeactivation])
        }
        levels = [-60, -60]
    }

    // MARK: - Audio thread

    /// Tap callback: accepts float (the normal input format) and 16-bit buffers just in case.
    private func handle(buffer: AVAudioPCMBuffer, channels: Int) {
        let frames = Int(buffer.frameLength)
        guard frames > 0 else { return }
        var measured = [Float](repeating: -60, count: 2)
        let available = Int(buffer.format.channelCount)
        let usable = min(channels, available)
        if usable > 0, let data = buffer.floatChannelData {
            for ch in 0..<usable {
                let samples = data[ch]
                var sum: Float = 0
                for i in 0..<frames { let v = samples[i]; sum += v * v }
                let rms = (sum / Float(frames)).squareRoot()
                measured[ch] = max(-60, min(0, 20 * log10(max(rms, 1e-4))))
            }
        } else if usable > 0, let data = buffer.int16ChannelData {
            for ch in 0..<usable {
                let samples = data[ch]
                var sum: Float = 0
                for i in 0..<frames { let v = Float(samples[i]) / 32768.0; sum += v * v }
                let rms = (sum / Float(frames)).squareRoot()
                measured[ch] = max(-60, min(0, 20 * log10(max(rms, 1e-4))))
            }
        }
        if usable <= 1 { measured[1] = measured[0] }
        ingest(measured)
    }

    /// Audio-thread entry point: smooths levels and hops to the main queue at ~20 Hz.
    private func ingest(_ measured: [Float]) {
        let now = CFAbsoluteTimeGetCurrent()
        tapLock.lock()
        let elapsed = lastIngest == 0 ? 0.05 : now - lastIngest
        let dt = Float(max(0.001, min(0.25, elapsed)))
        lastIngest = now
        let first = firstBufferPending
        if first { firstBufferPending = false }
        var out = [Float](repeating: -60, count: 2)
        for i in 0..<2 {
            let prev = smoothed[i]
            let next = measured[i]
            smoothed[i] = next > prev ? next : max(next, prev - dt * 32)
            out[i] = smoothed[i]
        }
        let publish = lastPublish == 0 || now - lastPublish >= 0.05
        if publish { lastPublish = now }
        tapLock.unlock()
        if first {
            log("麦克风: 收到首个音频缓冲（\(Int(measured[0].rounded())) dBFS）")
            DispatchQueue.main.async { [weak self] in self?.restarts = 0 }
        }
        guard publish else { return }
        DispatchQueue.main.async { [weak self] in
            guard let self, self.running else { return }
            self.levels = out
        }
    }
}
