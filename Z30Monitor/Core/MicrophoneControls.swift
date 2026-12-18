import Foundation

/// Nikon movie microphone controls, using property codes and value decoders from OpenCine
/// `PTPCameraPropertyDecoders` (movMicrophone D0A2, microphoneLevel D0A8, windNoise D0AA,
/// movieAudioInputSensitivity extended D070). The UI displays only values actually enumerated by
/// the camera's descriptor; the built-in labels are a fallback for a descriptor without enums.
public enum MicrophoneControl: String, CaseIterable, Identifiable, Sendable {
    case inputLevel
    case sensitivity
    case cameraMicrophone
    case windNoise

    public var id: String { rawValue }
    public var title: String {
        switch self {
        case .inputLevel: return "录音音量"
        case .sensitivity: return "输入灵敏度"
        case .cameraMicrophone: return "麦克风灵敏度"
        case .windNoise: return "风噪抑制"
        }
    }
    /// 2-byte/1-byte standard PTP, or 4-byte extended property (0x0001_D070).
    public var code: UInt32 {
        switch self {
        case .inputLevel: return 0x0000_D0A8
        case .sensitivity: return 0x0001_D070
        case .cameraMicrophone: return 0x0000_D0A2
        case .windNoise: return 0x0000_D0AA
        }
    }
    public func label(_ raw: Int64) -> String {
        switch self {
        case .sensitivity: return raw == 0xFF ? "自动" : String(raw)
        case .windNoise: return raw == 0 ? "关闭" : "开启"
        case .inputLevel: return String(raw)
        // OpenCine PTPCameraPropertyDecoders.movMicrophone (D0A2) labels.
        case .cameraMicrophone:
            switch raw {
            case 0: return "自动"
            case 1: return "高"
            case 2: return "中"
            case 3: return "低"
            case 4: return "关闭"
            default: return "\(raw)"
            }
        }
    }
    /// Writes are valid only for descriptors that are writable and enumerate the value. Wind noise
    /// accepts the standard on/off pair where the descriptor is a boolean range. Other controls
    /// require an advertised value.
    public func accepts(_ raw: Int64, descriptor: Ptp.Property) -> Bool {
        guard descriptor.writable else { return false }
        let enums = descriptor.selectableValues()
        if !enums.isEmpty { return enums.contains(raw) }
        if self == .windNoise, descriptor.range { return raw == 0 || raw == 1 }
        return false
    }
}
