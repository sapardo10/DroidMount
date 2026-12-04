import Foundation

/// One-time copy of settings from the old bundle id `com.local.droidmount` (1.2.0 and
/// earlier) to the present one (`com.iziapps.droidmount`). UserDefaults are stored per
/// bundle id, so without this an update would reset every setting and show the Setup
/// Guide again. The old file stays in place (the Homebrew cask zap removes it).
/// Login-item state, notification and Finder-automation permissions are NOT settings:
/// macOS keys them to the bundle id, so the user grants them again (see CHANGELOG).
enum PrefsMigration {
    static let oldDomain = "com.local.droidmount"
    static let doneKey = "migratedFromComLocal"
    /// Keys the app stores. Keep in step with Prefs, AppDelegate and SetupWindowController.
    static let keys = ["autoMount", "showInFinderAfterConnect", "blockedAutoMountSerials",
                       "lastMountedSerial", "setupCompleted"]

    /// Pure: the values to copy. A key already set in the new domain is kept.
    static func valuesToCopy(old: [String: Any], new: [String: Any]) -> [String: Any] {
        var out: [String: Any] = [:]
        for k in keys where new[k] == nil {
            if let v = old[k] { out[k] = v }
        }
        return out
    }

    /// Runs once per user. Safe when the old domain does not exist.
    static func run(defaults: UserDefaults = .standard) {
        guard !defaults.bool(forKey: doneKey) else { return }
        defer { defaults.set(true, forKey: doneKey) }
        guard let id = Bundle.main.bundleIdentifier, id != oldDomain,
              let old = defaults.persistentDomain(forName: oldDomain) else { return }
        let new = defaults.persistentDomain(forName: id) ?? [:]
        for (k, v) in valuesToCopy(old: old, new: new) { defaults.set(v, forKey: k) }
    }
}
