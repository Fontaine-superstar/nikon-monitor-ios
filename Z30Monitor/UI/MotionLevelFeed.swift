import Foundation
import CoreMotion
import UIKit

/// Device roll for the on-screen electronic level (spec "水平仪"). In landscape the phone's
/// gravity vector projects onto the screen's horizontal axis; roll = atan2(gx, gy) rotated by
/// the interface orientation. Samples are pushed on the main thread at 15 Hz and stored in a
/// static that `CompositionOverlay` reads while drawing.
enum MotionLevelFeed {
    private static let manager = CMMotionManager()
    private static var started = false

    static func start() {
        guard !started, manager.isDeviceMotionAvailable else { return }
        started = true
        manager.deviceMotionUpdateInterval = 1.0 / 15.0
        manager.startDeviceMotionUpdates(to: .main) { motion, _ in
            guard let g = motion?.gravity else { return }
            let angle: Double
            switch UIApplication.shared.windows.first?.windowScene?.interfaceOrientation {
            case .landscapeLeft: angle = atan2(Double(g.y), Double(g.x)) - .pi / 2
            case .landscapeRight: angle = atan2(Double(-g.y), Double(-g.x)) - .pi / 2
            default: angle = atan2(Double(-g.x), Double(g.y))
            }
            CompositionOverlay.rollRadians = CGFloat(normalize(angle))
        }
    }

    static func stop() {
        guard started else { return }
        manager.stopDeviceMotionUpdates()
        started = false
    }

    private static func normalize(_ a: Double) -> Double {
        var v = a
        while v > .pi { v -= 2 * .pi }
        while v < -.pi { v += 2 * .pi }
        return v
    }
}
