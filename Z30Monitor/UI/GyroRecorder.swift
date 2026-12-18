import Foundation
import CoreMotion

/// Phone gyroscope recorder modelled on OpenCine `PhoneMotionDriver`, `GyroSampleBuffer` and the
/// take segmentation of `GyroTakeSession`.
///
/// The camera remains the source of truth for when a take begins and ends: its existing live-view
/// recording flag (`recording` state, from LiveView header / MovieProhibit) starts/stops a log.
/// The phone's raw gyro supplies the measured angular velocity. A 2 s rolling pre-roll and 2 s
/// post-roll flank each observed REC interval, at 100 Hz requested. Output is GCSV 1.3 in
/// Documents/陀螺仪记录 and can be shared via the system share sheet. It does not send commands.
@MainActor
final class GyroRecorder: ObservableObject {
    static let shared = GyroRecorder()
    @Published private(set) var active = false
    @Published private(set) var status = "未开始"
    @Published private(set) var lastFile: URL?
    @Published private(set) var errorText: String?

    private let manager = CMMotionManager()
    private let queue: OperationQueue = {
        let q = OperationQueue()
        q.name = "dev.local.z30monitor.gyro"
        q.maxConcurrentOperationCount = 1
        q.qualityOfService = .userInitiated
        return q
    }()
    private let lock = NSLock()
    private var samples: [GyroSample] = []
    private var overflow = false
    private var stalled = false

    private var writer: GyroWriter?
    private var descriptor: GyroLogDescriptor?
    private var currentURL: URL?
    private var observed: Bool?
    /// Samples collected for the rolling pre-roll while not recording.
    private var preroll: [GyroSample] = []
    /// A closed take waiting for its post-roll window; paired with its final writer bytes.
    private var pendingStop: (end: Double, writer: GyroWriter, url: URL)? = nil
    private var pendingStart: DispatchWorkItem?
    private var lastSampleTimestamp: Double?

    private init() {}

    var enabled: Bool { active }
    var takeCount: Int {
        let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        let dir = docs.appendingPathComponent("陀螺仪记录", isDirectory: true)
        return ((try? FileManager.default.contentsOfDirectory(atPath: dir.path)) ?? []).filter { $0.hasSuffix(".gcsv") }.count
    }

    /// Called from ContentView when app becomes active. Enables the raw gyro stream; no file is
    /// opened until the camera itself starts recording.
    func setEnabled(_ on: Bool) {
        UserDefaults.standard.set(on, forKey: "gyro.logging.enabled")
        if on == active { return }
        active = on
        if on {
            guard manager.isGyroAvailable else {
                errorText = "此设备没有可用的陀螺仪"
                status = errorText ?? ""
                active = false
                return
            }
            errorText = nil
            manager.gyroUpdateInterval = 1.0 / GyroTakePolicy.requestedHz
            manager.startGyroUpdates(to: queue) { [weak self] data, error in
                guard let self else { return }
                if error != nil || data == nil {
                    self.lock.lock(); self.stalled = true; self.lock.unlock()
                    return
                }
                let r = data!.rotationRate
                let s = GyroSample(timestamp: data!.timestamp, x: r.x, y: r.y, z: r.z)
                self.lock.lock()
                if self.samples.count < 512 { self.samples.append(s) } else { self.overflow = true }
                self.lock.unlock()
            }
            status = "等待相机录像"
        } else {
            manager.stopGyroUpdates()
            finishCurrent(reason: .disabled)
            status = "未开始"
        }
    }

    /// Sync with the model's camera recording state (from the body's recording events / level
    /// property / LiveView header). Starts and stops a GCSV take accordingly.
    func recordingChanged(_ recording: Bool) {
        guard active else { return }
        drainAndWrite()
        if recording, observed != true {
            // Start after a short settle; keep 2 s before REC and after REC in the file.
            pendingStart?.cancel()
            let work = DispatchWorkItem { [weak self] in self?.openTake() }
            pendingStart = work
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.1, execute: work)
        } else if !recording, observed == true {
            pendingStart?.cancel(); pendingStart = nil
            closeTake()
        }
        observed = recording
    }

    private func drainAndWrite() {
        lock.lock()
        let batch = samples; samples.removeAll(keepingCapacity: true)
        let over = overflow; overflow = false
        let stall = stalled; stalled = false
        lock.unlock()
        if over || stall {
            finishCurrent(reason: over ? .bufferOverflow : .sensorStalled)
            return
        }
        for s in batch {
            guard s.isFinite else { continue }
            if let last = lastSampleTimestamp, s.timestamp <= last { continue }
            lastSampleTimestamp = s.timestamp
            if let pending = pendingStop, s.timestamp > pending.end {
                finalize(pending.writer, url: pending.url)
                pendingStop = nil
                continue
            }
            if writer != nil {
                _ = writer?.append(s)
            } else if pendingStop == nil, active {
                // Keep at most 2 s of samples before REC (or after a finished take's start).
                preroll.append(s)
                if let latest = lastSampleTimestamp {
                    preroll.removeAll { $0.timestamp < latest - GyroTakePolicy.prerollSeconds }
                }
                if preroll.count > 512 { preroll.removeFirst(preroll.count - 512) }
            }
        }
        if let pending = pendingStop, let last = lastSampleTimestamp, last > pending.end {
            finalize(pending.writer, url: pending.url)
            pendingStop = nil
        }
    }

    private func openTake() {
        guard active, observed == true, writer == nil else { return }
        let now = Date()
        let camera = MonitorModel.sharedCameraLabel
        let latest = lastSampleTimestamp ?? 0
        let origin = max(0, latest - GyroTakePolicy.prerollSeconds)
        let d = GyroLogDescriptor(appName: "NikonMonitor", cameraLabel: camera, startDate: now,
                                   approximateStartOffset: max(0, latest - origin), isPartial: false)
        descriptor = d
        var w = GyroWriter(descriptor: d, origin: origin)
        // Include the buffered 2 s pre-roll (sensor timestamps before the REC observation).
        for sample in preroll { _ = w.append(sample) }
        preroll.removeAll()
        writer = w
        let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        let dir = docs.appendingPathComponent("陀螺仪记录", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let url = dir.appendingPathComponent(d.filename)
        currentURL = url
        status = "正在记录陀螺仪"
        lastFile = url
    }

    private func closeTake() {
        guard let url = currentURL, let w = writer, let last = lastSampleTimestamp else { return }
        pendingStop = (last + GyroTakePolicy.postrollSeconds, w, url)
        writer = nil
        currentURL = nil
        status = "正在补全录制后 2 秒…"
    }

    private func finishCurrent(reason: GyroLogTermination) {
        pendingStart?.cancel(); pendingStart = nil
        drainAndWrite()
        if let pending = pendingStop { finalize(pending.writer, url: pending.url) }
        else if let w = writer, let url = currentURL { finalize(w, url: url) }
        pendingStop = nil; writer = nil; descriptor = nil; currentURL = nil; observed = nil
    }

    private func finalize(_ writer: GyroWriter, url: URL) {
        do {
            try writer.data.write(to: url, options: .atomic)
            lastFile = url
            status = "已保存 \(url.lastPathComponent)"
            errorText = nil
        } catch {
            status = "陀螺仪日志写入失败"
            errorText = error.localizedDescription
        }
    }
}