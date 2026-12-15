import SwiftUI
import UIKit

/// Screen orientation preference picked from the orientation button / Settings:
/// locked landscape, locked portrait, or free rotation ("自动").
enum OrientationMode: String, CaseIterable, Identifiable {
    case landscape, portrait, auto

    var id: String { rawValue }

    var title: String {
        switch self {
        case .landscape: return "横屏"
        case .portrait: return "竖屏"
        case .auto: return "自动"
        }
    }

    var subtitle: String {
        switch self {
        case .landscape: return "锁定为横向显示"
        case .portrait: return "锁定为纵向显示"
        case .auto: return "跟随设备自动旋转"
        }
    }

    /// Interface orientations this mode allows (fed to UIKit via the app delegate).
    /// The UI is built to the landscape-only spec, so every mode resolves to landscape; the
    /// portrait / auto cases remain only so a previously saved preference still decodes.
    var mask: UIInterfaceOrientationMask { .landscape }
}

/// App-wide orientation lock.
///
/// `AppDelegate.application(_:supportedInterfaceOrientationsFor:)` returns `mask`, so every
/// screen, sheet and alert in the app follows the same allowed set. `set(_:)` persists the choice
/// and asks the active window scene to rotate immediately instead of waiting for the next device
/// rotation.
final class OrientationManager: ObservableObject {
    static let shared = OrientationManager()
    private static let storageKey = "ui.orientationMode"

    @Published private(set) var mode: OrientationMode
    /// Receives diagnostic lines; wired to the app's DiagnosticLog by ContentView.
    var logHandler: ((String) -> Void)?

    private init() {
        // Landscape is the only layout; any saved portrait / auto preference is migrated.
        mode = .landscape
    }

    var mask: UIInterfaceOrientationMask { mode.mask }

    /// Selects a mode, persists it and rotates the foreground scene to match.
    func set(_ newMode: OrientationMode) {
        mode = newMode
        UserDefaults.standard.set(newMode.rawValue, forKey: Self.storageKey)
        log("方向: 选择「\(newMode.title)」")
        apply()
    }

    /// Rotates the foreground scene to match `mode`.
    ///
    /// UIKit's rotation pipeline on iOS 16+:
    /// 1. the app delegate reports the new mask via `supportedInterfaceOrientationsFor`;
    /// 2. every view controller must be told to re-query that mask
    ///    (`setNeedsUpdateOfSupportedInterfaceOrientations`) — without this the scene keeps the
    ///    cached supported set and rejects the request;
    /// 3. `requestGeometryUpdate` must be given a **single concrete orientation** when forcing a
    ///    turn: requesting the two-sided `.landscape` mask while the scene sits in portrait can be
    ///    treated as already satisfied, so nothing moves. The lock mask may still allow both
    ///    landscape sides — once turned, the device can flip 180° freely.
    /// If the first request is rejected (stale orientation cache), refresh and retry once.
    func apply() { apply(attempt: 0) }

    private func apply(attempt: Int) {
        let work: () -> Void = { [weak self] in
            guard let self else { return }
            guard let scene = Self.activeScene() else {
                self.log("方向: 未找到前台 UIWindowScene")
                return
            }
            let target = self.requestedOrientations(for: scene)
            self.refreshSupportedOrientations(in: scene)
            if attempt == 0 {
                self.log("方向: 请求 \(Self.describe(target))（当前界面 \(Self.describe(scene.interfaceOrientation))，模式 \(self.mode.title)）")
            }
            scene.requestGeometryUpdate(.iOS(interfaceOrientations: target)) { [weak self] error in
                guard let self else { return }
                self.log("方向: 第 \(attempt + 1) 次请求被拒 — \(error.localizedDescription)")
                if attempt < 1 {
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.12) { self.apply(attempt: attempt + 1) }
                }
            }
            // Some iOS versions only honour the request once the controllers are re-queried after
            // the rotation request has been queued as well.
            DispatchQueue.main.async { [weak self] in self?.refreshSupportedOrientations(in: scene) }
        }
        if Thread.isMainThread { work() } else { DispatchQueue.main.async(execute: work) }
    }

    /// What to hand to `requestGeometryUpdate` for the current mode.
    private func requestedOrientations(for scene: UIWindowScene) -> UIInterfaceOrientationMask {
        switch mode {
        case .landscape, .portrait, .auto:
            // Keep whichever landscape side the scene is already on; otherwise turn to
            // landscapeRight. The delegate mask (.landscape) still permits both sides.
            return scene.interfaceOrientation == .landscapeLeft ? .landscapeLeft : .landscapeRight
        }
    }

    private static func activeScene() -> UIWindowScene? {
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        return scenes.first { $0.activationState == .foregroundActive }
            ?? scenes.first { $0.activationState == .foregroundInactive }
            ?? scenes.first
    }

    private func refreshSupportedOrientations(in scene: UIWindowScene) {
        for window in scene.windows {
            if let root = window.rootViewController { refresh(root) }
        }
    }

    private func refresh(_ controller: UIViewController) {
        controller.setNeedsUpdateOfSupportedInterfaceOrientations()
        controller.children.forEach { refresh($0) }
        if let presented = controller.presentedViewController { refresh(presented) }
    }

    // MARK: - Diagnostics

    private func log(_ text: String) {
        guard let logHandler else { return }
        if Thread.isMainThread {
            logHandler(text)
        } else {
            DispatchQueue.main.async { logHandler(text) }
        }
    }

    private static func describe(_ mask: UIInterfaceOrientationMask) -> String {
        switch mask {
        case .portrait: return "竖屏"
        case .portraitUpsideDown: return "竖屏倒置"
        case .landscapeLeft: return "横屏左"
        case .landscapeRight: return "横屏右"
        case .landscape: return "横屏"
        case .allButUpsideDown: return "全部（除倒置）"
        case .all: return "全部"
        default: return "mask(\(mask.rawValue))"
        }
    }

    private static func describe(_ orientation: UIInterfaceOrientation) -> String {
        switch orientation {
        case .portrait: return "竖屏"
        case .portraitUpsideDown: return "竖屏倒置"
        case .landscapeLeft: return "横屏左"
        case .landscapeRight: return "横屏右"
        default: return "未知"
        }
    }
}
