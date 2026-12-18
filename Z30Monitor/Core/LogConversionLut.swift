import Foundation

/// Built-in technical Log → Rec.709 conversion looks for N-Log, RED Log3G10 and Sony S-Log3.
///
/// N-Log (Nikon specification 1.0.0) and Log3G10 (RED RWG white paper 915-0187 Rev C) follow the
/// formulas/matrices from OpenCine's `TransferCurves.swift` and `NikonMonitorColorProfile.swift`.
/// S-Log3 uses Sony's published curve (CLog/short: 0.15/0.18) and S-Gamut3.Cine → BT.709 matrix.
/// The display ceiling is zero for scene black and 1 for the source white. This is a technical
/// normalisation look, not a manufacturer creative 3D LUT or a calibration for an individual body.
public enum LogConversionLut: String, CaseIterable, Equatable, Swift.Sendable {
    case nLog, log3G10, sLog3

    public var id: String { rawValue }
    public var title: String {
        switch self {
        case .nLog: return "N-Log"
        case .log3G10: return "Log3G10"
        case .sLog3: return "S-Log3"
        }
    }

    /// Curve fraction: the published log code axis normalized to 0…1. Channels are decoded
    /// independently (scene-linear RGB), rotated from the source gamut to Rec.709 linear, then
    /// clamped and encoded with the Rec.709/BT.1886 display gamma used by the LUT pipeline.
    public func map(r: Double, g: Double, b: Double) -> (r: Double, g: Double, b: Double) {
        let lr = max(0, decode(max(0, min(1, r))))
        let lg = max(0, decode(max(0, min(1, g))))
        let lb = max(0, decode(max(0, min(1, b))))
        let m: [Double] = {
            switch self {
            case .nLog:
                // N-Gamut (BT.2020) linear → Rec.709 linear. Same source integration matrix
                // used by OpenCine's NikonMonitorColorProfile.nLogRec709.
                return [1.660491, -0.587641, -0.072850,
                        -0.124550, 1.132900, -0.008349,
                        -0.018151, -0.100579, 1.118730]
            case .log3G10:
                // REDWideGamutRGB → Rec.709 (RED white paper Rev B, via OpenCine's
                // NikonMonitorColorProfile.log3G10Rec709).
                return [1.981880, -0.900388, -0.081540,
                        -0.178143, 1.500467, -0.322325,
                        -0.101811, -0.535343, 1.637304]
            case .sLog3:
                // S-Gamut3.Cine → Rec.709 linear; then display gamma. Published Sony
                // matrix (see ASSET_NOTICE next to the cubes for the normative formula).
                return [1.70505, -0.62179, -0.08326,
                        -0.13026, 1.14080, -0.01055,
                        -0.02400, -0.12897, 1.15297]
            }
        }()
        let outR = max(0, m[0] * lr + m[1] * lg + m[2] * lb)
        let outG = max(0, m[3] * lr + m[4] * lg + m[5] * lb)
        let outB = max(0, m[6] * lr + m[7] * lg + m[8] * lb)
        return (displayCode(outR), displayCode(outG), displayCode(outB))
    }

    private func decode(_ x: Double) -> Double {
        switch self {
        case .nLog:
            // OpenCine NLog.decode: code=1023*x (10-bit reference); below 452 ^3, above exp.
            let code = x * 1023
            return code < 452 ? pow(code / 650, 3) - 0.0075 : exp((code - 619) / 150)
        case .log3G10:
            // OpenCine Log3G10.decode: a .224282, b 155.975327, c .01, g 15.1927.
            return (pow(10, x / 0.224282) - 1) / 155.975327 - 0.01
        case .sLog3:
            // Sony S-Log3 inverse OETF (normalized 10-bit code): 18% grey is code 420 / 1023 =
            // 0.41056 and decodes to linear 0.18. Linear toe below 171.21029 code, log above.
            let code = x * 1023
            if code >= 171.2102946929 {
                return pow(10, (code - 420) / 261.5) * 0.18
            }
            return (code - 95) * 0.01125 / (171.2102946929 - 95)
        }
    }

    /// Scene-linear source white, from the respective log decoding at code 1.0.
    public var sceneWhite: Double { decode(1.0) }

    private func displayCode(_ linear: Double) -> Double {
        // OpenCine MonitorSceneToneMap: anchor 18% grey at Rec.709 mid grey (0.42
        // display-linear), with gentle highlight roll-off to the log curve's scene-white
        // ceiling. Matches the OpenCine Nikon N-Log/Log3G10 display transform.
        let contrast = 1.1
        let whitePoint = max(sceneWhite / 0.18, 0.000001)
        let middleGrey = pow(0.42, 2.4)
        let contrastedWhite = pow(whitePoint, contrast)
        let whiteContribution = 1 / (contrastedWhite * contrastedWhite)
        let gain = max(0.000001, (middleGrey - whiteContribution) / (1 - middleGrey))
        let x = max(0, linear) / 0.18
        let contrasted = gain * pow(x, contrast)
        let white = gain * contrastedWhite
        let mapped = contrasted * (1 + contrasted / (white * white)) / (1 + contrasted)
        return pow(min(1, max(0, mapped)), 1 / 2.4)
    }
}
