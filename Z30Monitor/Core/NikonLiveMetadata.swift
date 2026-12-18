import Foundation

/// Camera state carried by the Nikon LiveViewObject display-information header, alongside the JPEG.
///
/// Ported from OpenCine `PTPLiveViewObject` (`PTPLevelAngles`, `PTPLiveViewSoundIndicator`,
/// `PTPLiveViewFocusInfo`). Reading it costs no extra PTP round trip: the app already receives the
/// header with every frame. Offsets differ by header generation:
///   • Generation 3 (1024-byte header): sound bytes 824…827, record 828, angles 840/844/848.
///   • Version 1.0 (512-byte Z 30 / Z 50-II class header): sound 388…391, record 392, angles 404/408/412.
///
/// The header is big-endian. Angles are signed 16.16 fixed-point degrees and `0xFFFFFFFF` means
/// the body could not produce a reliable reading.
public struct NikonLiveMetadata: Equatable, Sendable {
    /// Readings at or above this header length use the generation-3 layout.
    public static let generation3HeaderLength = 1024
    public static let version1HeaderLength = 512

    public struct Angles: Equatable, Sendable {
        /// Signed about level, −180…180°. Positive rolls counter-clockwise.
        public let rollDegrees: Double
        /// Signed fore/aft tilt in degrees when measured.
        public let pitchDegrees: Double?
        /// Grip-axis lean in degrees when measured. Not a compass heading.
        public let yawDegrees: Double?
    }

    /// Same segmented stereo meter the body draws: peak-hold and current value per channel,
    /// each 0…14 (15 display segments, 0 = silence).
    public struct Audio: Equatable, Sendable {
        public static let maximumSegment = 14
        public static let floorDB = -60.0
        public let peakLeft: Int
        public let peakRight: Int
        public let currentLeft: Int
        public let currentRight: Int

        /// OpenCine `PTPLiveViewSoundIndicator.decibels`: even dB spacing, segment 0 at the floor
        /// and segment 14 at 0 dBFS. The body supplies its own ballistics and peak hold.
        public static func decibels(segment: Int, floorDB: Double = floorDB) -> Double {
            let clamped = min(max(segment, 0), maximumSegment)
            return floorDB * (1 - Double(clamped) / Double(maximumSegment))
        }

        public var leftLevelDB: Double { Self.decibels(segment: currentLeft) }
        public var rightLevelDB: Double { Self.decibels(segment: currentRight) }
        public var leftPeakDB: Double { Self.decibels(segment: peakLeft) }
        public var rightPeakDB: Double { Self.decibels(segment: peakRight) }
    }

    /// One AF / subject-detection box in the header's "whole frame" coordinate space.
    public struct AFBox: Equatable, Sendable {
        public let centerX: Int
        public let centerY: Int
        public let width: Int
        public let height: Int
    }

    /// The AF area and any detected face/eye boxes the body reports. `selectedIndex` is the index
    /// inside `boxes` (after empty slots were dropped), only meaningful while subject detection is on.
    public struct FocusInfo: Equatable, Sendable {
        public let coordinateWidth: Int
        public let coordinateHeight: Int
        public let focused: Bool
        public let subjectDetectionActive: Bool
        public let trackingAFActive: Bool
        public let selectedIndex: Int?
        public let boxes: [AFBox]
        public let focusDriving: Bool?
    }

    /// The body reports the horizon angles; nil when the header cannot supply a reliable roll.
    public var angles: Angles?
    /// The body's stereo sound indicator; nil when the header does not carry it.
    public var audio: Audio?
    /// True when the header reports the body is recording.
    public var recording: Bool?
    /// The AF box set. The first box is the AF area; further boxes are detected face / eye boxes.
    public var focus: FocusInfo?

    public static let empty = NikonLiveMetadata()

    public init(angles: Angles? = nil, audio: Audio? = nil, recording: Bool? = nil, focus: FocusInfo? = nil) {
        self.angles = angles; self.audio = audio; self.recording = recording; self.focus = focus
    }

    /// Parses the display-information header of a Nikon LiveViewObject.
    ///
    /// Generation choice mirrors OpenCine `MetadataLayout.of`: a header capped at 512 bytes is
    /// version 1.0 only when it declares version 1 at offset 0 (either byte order); a short
    /// unversioned header (e.g. 376 bytes) has no trustworthy record/level fields. Longer headers
    /// (1024 bytes with GetLiveViewImageEx) use the generation-3 layout. `nil` when the header
    /// carries none of these fields.
    public static func parse(header bytes: [UInt8]) -> NikonLiveMetadata? {
        guard !bytes.isEmpty else { return nil }
        let isShort = bytes.count <= Self.version1HeaderLength
        if isShort {
            guard bytes.count == Self.version1HeaderLength else { return nil }
            guard (bytes[0] == 0 && bytes[1] == 1) || (bytes[0] == 1 && bytes[1] == 0) else { return nil }
        }
        // Offsets in the header: sound peak L, peak R, current L, current R (4 bytes); record
        // state (1); angles Rolling/Pitching/Yawing each 4 bytes. Version 1.0 sits 432 bytes earlier.
        let shift = isShort ? 436 : 0
        let sound = 824 - shift
        let record = 828 - shift
        let angles = 840 - shift
        func int32(_ at: Int) -> Int32 {
            Int32(bitPattern: UInt32(bytes[at]) << 24 | UInt32(bytes[at + 1]) << 16
                  | UInt32(bytes[at + 2]) << 8 | UInt32(bytes[at + 3]))
        }
        func u16(_ at: Int) -> Int { Int(bytes[at]) << 8 | Int(bytes[at + 1]) }
        var result = NikonLiveMetadata()
        if bytes.count >= sound + 4 {
            func segment(_ offset: Int) -> Int { min(Int(bytes[sound + offset]), Audio.maximumSegment) }
            result.audio = Audio(peakLeft: segment(0), peakRight: segment(1),
                                 currentLeft: segment(2), currentRight: segment(3))
        }
        if bytes.count > record { result.recording = bytes[record] == 1 }
        if bytes.count >= angles + 12 {
            func angle(_ at: Int) -> Double? {
                let raw = UInt32(bytes[at]) << 24 | UInt32(bytes[at + 1]) << 16
                    | UInt32(bytes[at + 2]) << 8 | UInt32(bytes[at + 3])
                guard raw != 0xFFFF_FFFF else { return nil }
                return Double(Int32(bitPattern: raw)) / 65536.0
            }
            func signed(_ a: Double) -> Double {
                let r = a.truncatingRemainder(dividingBy: 360)
                let p = r < 0 ? r + 360 : r
                return p > 180 ? p - 360 : p
            }
            if let roll = angle(angles) {
                let pitch = angle(angles + 4)
                let yaw = angle(angles + 8)
                result.angles = Angles(rollDegrees: signed(roll),
                                       pitchDegrees: pitch.map(signed), yawDegrees: yaw.map(signed))
            }
        }
        // AF / subject boxes: whole frame 16/18, count 44, selected 45, tracking status 46,
        // boxes at offset 48 as [width, height, centreX, centreY] big-endian UInt16.
        if bytes.count >= 56 {
            let w = u16(16), h = u16(18)
            if w >= 32, w <= 16384, h >= 32, h <= 16384 {
                let subject = bytes[43] == 1
                let tracking = bytes[46] != 0
                let count = min(max(Int(bytes[44]), 1), 96)
                let selectedRaw = Int(bytes[45])
                var boxes: [AFBox] = []
                for i in 0..<count {
                    let base = 48 + i * 8
                    guard base + 8 <= bytes.count else { break }
                    let bw = u16(base), bh = u16(base + 2), cx = u16(base + 4), cy = u16(base + 6)
                    if bw > 0, bh > 0 { boxes.append(AFBox(centerX: cx, centerY: cy, width: bw, height: bh)) }
                }
                let selected: Int? = subject && selectedRaw < boxes.count ? selectedRaw : nil
                let driving: Bool? = bytes[41] == 0 ? false : (bytes[41] == 1 ? true : nil)
                result.focus = FocusInfo(coordinateWidth: w, coordinateHeight: h,
                                          focused: bytes[42] == 2,
                                          subjectDetectionActive: subject,
                                          trackingAFActive: tracking,
                                          selectedIndex: selected, boxes: boxes,
                                          focusDriving: driving)
            }
        }
        return result == NikonLiveMetadata() ? nil : result
    }
}
