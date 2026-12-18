import Foundation

/// Nikon Monitor gyroscope log support.
///
/// The GCSV 1.3 header, fixed-axis sample format and 100 Hz cadence follow OpenCine's
/// `GyroGCSVEncoder`, `GyroLogDescriptor` and `GyroSample` (OpenCineGyro). The logger records the
/// phone's device-motion gyroscope while the camera is shooting; it never sends a command to the
/// camera. Output is a `.gcsv` file in Documents that can be shared through the system share sheet.

struct GyroSample: Codable, Equatable, Sendable {
    /// Monotonic sensor timestamp in seconds (not wall-clock time).
    let timestamp: Double
    /// Angular velocity in device axes, radians per second.
    let x: Double
    let y: Double
    let z: Double

    var isFinite: Bool { timestamp.isFinite && x.isFinite && y.isFinite && z.isFinite }
}

enum GyroLogTermination: String, Codable, Sendable {
    case normal, interrupted, disconnected, backgrounded, disabled, sensorStalled, bufferOverflow, writeFailure
}

struct GyroLogDescriptor: Codable, Equatable, Sendable, Identifiable {
    let id: UUID
    let cameraLabel: String
    let writer: String
    let startDate: Date
    let filename: String
    /// Recording start minus log origin in seconds. This is an observation, not a sync result.
    let approximateStartOffset: Double
    let isPartial: Bool

    init(appName: String, cameraLabel: String, startDate: Date, approximateStartOffset: Double,
         isPartial: Bool) {
        let id = UUID()
        self.id = id
        let name = appName.filter { $0.isASCII && ($0.isLetter || $0.isNumber) }
        writer = name.isEmpty ? "Gyro" : name
        self.cameraLabel = cameraLabel
        self.startDate = startDate
        self.approximateStartOffset = approximateStartOffset
        self.isPartial = isPartial
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        formatter.dateFormat = "yyyyMMdd'T'HHmmss'Z'"
        filename = "\(writer)-\(formatter.string(from: startDate))-\(id.uuidString).gcsv"
    }
}

/// A compatible GCSV 1.3 writer modelled on OpenCine `GyroGCSVEncoder`: first a plain-text header,
/// then rows `t,gx,gy,gz` with timestamps relative to the fixed sensor-clock origin in microseconds,
/// and rates in radians per second.
struct GyroWriter {
    let origin: Double
    private(set) var data = Data()

    init(descriptor: GyroLogDescriptor, origin: Double) {
        self.origin = origin
        let camera = descriptor.cameraLabel.replacingOccurrences(of: ",", with: " ")
            .replacingOccurrences(of: "\n", with: " ").replacingOccurrences(of: "\r", with: " ")
        let header = """
        GYROFLOW IMU LOG
        version,1.3
        id,\(descriptor.writer)
        orientation,XYZ
        orientation_status,unverified
        mount_preset,unconfigured
        camera,\(camera)
        session_uuid,\(descriptor.id.uuidString)
        requested_sample_rate,100
        tscale,0.000001
        gscale,1
        t,gx,gy,gz

        """
        data.append(contentsOf: header.utf8)
    }

    /// Appends one row; returns false (and skips) for a non-finite, negative or non-increasing time.
    mutating func append(_ sample: GyroSample) -> Bool {
        guard sample.isFinite else { return false }
        let microseconds = ((sample.timestamp - origin) * 1_000_000).rounded()
        guard microseconds.isFinite, microseconds >= 0, microseconds < Double(Int64.max) else { return false }
        data.append(contentsOf: String(
            format: "%lld,%.9f,%.9f,%.9f\n", locale: Locale(identifier: "en_US_POSIX"),
            Int64(microseconds), sample.x, sample.y, sample.z).utf8)
        return true
    }
}

/// Maps the gyroscope readout and recording flag of the Nikon live-view header into the logger.
/// The phone sensor supplies the measured rates; the camera supplies only when a take starts/stops.
/// No extra PTP traffic is needed: recording state comes from the existing `NikonLiveMetadata`.
enum GyroTakePolicy {
    /// How far before the observed REC start the buffered samples reach (OpenCine coverageSeconds).
    static let prerollSeconds = 2.0
    /// How far after the observed REC stop the samples are kept.
    static let postrollSeconds = 2.0
    /// Requested motion update rate, matching OpenCine `GyroTakeSession.requestedRate`.
    static let requestedHz = 100.0
    /// A gap over this marks a log as incomplete (OpenCine gap warning limit, 50 ms).
    static let gapWarningSeconds = 0.05
    /// A stalled sensor this long ends capture with a warning.
    static let sensorStallSeconds = 0.5

    /// When the camera's reported REC state changes, returns whether a take starts or ends.
    static func shouldOpen(observed: Bool, previous: Bool?) -> Bool { observed && previous != true }
    static func shouldClose(observed: Bool, previous: Bool?) -> Bool { !observed && previous == true }
}
