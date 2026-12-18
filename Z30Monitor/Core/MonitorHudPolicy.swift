import Foundation

/// Pure visibility rules for the live-monitor HUD. Kept in Core so the "temporarily hide while a
/// right-side menu is open, then restore the user's settings" invariant is unit tested.
///
/// `userEnabled` is the persisted HUD switch. Opening a menu never mutates it; visibility is
/// derived as userEnabled && !rightMenuOpen. Closing the menu therefore restores exactly the
/// prior user state (including a previously disabled HUD staying disabled).
public enum MonitorHudPolicy {
    /// Whether an individual HUD item may draw.
    public static func itemVisible(userEnabled: Bool, rightMenuOpen: Bool) -> Bool {
        userEnabled && !rightMenuOpen
    }

    /// Whether the whole chrome (top bar, bottom tiles, status badges, connection prompt) hides.
    /// `manualHidden` is the second tap on 画面: it needs a frame to apply, but remains in effect
    /// after the menu closes; the menu's own hiding never changes that flag.
    public static func hidden(userEnabled: Bool, rightMenuOpen: Bool, chromeHidden: Bool, hasFrame: Bool) -> Bool {
        !itemVisible(userEnabled: userEnabled, rightMenuOpen: rightMenuOpen)
            || (chromeHidden && hasFrame)
    }

    /// Whether a menu event should restore the HUD. There is no snapshot to roll back: closing
    /// the only cause of temporary hiding makes the derived visibility true again automatically.
    public static func restored(afterClosingMenuFor userEnabled: Bool) -> Bool {
        itemVisible(userEnabled: userEnabled, rightMenuOpen: false)
    }
}
