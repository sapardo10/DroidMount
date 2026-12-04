import AppKit
#if DM_SPARKLE
import Sparkle
#endif

/// Sparkle 2 auto-update. Compiled in only when app/build_app.sh embeds Sparkle.framework
/// (flag DM_SPARKLE; needs a public EdDSA key in app/sparkle-public-ed-key.txt). Feed URL,
/// public key and "check automatically" come from Info.plist (set by build_app.sh).
/// Without Sparkle, "Check for Updates…" falls back to UpdateChecker (opens the release page).
enum AppUpdater {
    #if DM_SPARKLE
    private static var controller: SPUStandardUpdaterController?
    #endif

    /// Starts the updater and its scheduled background checks. Call once at launch.
    static func start() {
        #if DM_SPARKLE
        guard controller == nil else { return }
        controller = SPUStandardUpdaterController(startingUpdater: true, updaterDelegate: nil,
                                                  userDriverDelegate: nil)
        #endif
    }

    /// Runs a user-started Sparkle check. False when this build has no Sparkle.
    static func checkForUpdates() -> Bool {
        #if DM_SPARKLE
        guard let controller else { return false }
        NSApp.activate(ignoringOtherApps: true)   // menu-bar app: bring Sparkle's window to front
        controller.checkForUpdates(nil)
        return true
        #else
        return false
        #endif
    }
}
