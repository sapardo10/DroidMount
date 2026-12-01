import Foundation

/// State of the phone as seen through `adb devices`.
enum PhoneState: Equatable {
    case none
    case unauthorized
    case offline
    case noPermission
    case ready(model: String)
}

/// Checks that the tools DroidMount needs are present. Pure logic, no UI.
/// Test overrides: DM_FAKE_NO_FUSET=1 and DM_FAKE_NO_ADB=1 make the checks fail.
enum SetupCheck {
    /// The daemon links @rpath/libfuse-t.dylib with rpath /usr/local/lib.
    static let fuseLibPath = "/usr/local/lib/libfuse-t.dylib"

    static let fuseSentence = "DroidMount needs FUSE-T to show your phone in Finder."
    static let adbSentence = "DroidMount needs Android platform-tools (adb)."
    static let unauthorizedSentence = "Unlock your phone and tap Allow on the “Allow USB debugging?” prompt."
    static let offlineSentence = "Unplug the cable and plug it in again."
    static let noPermissionSentence = "Your phone is connected but this Mac cannot use it. Unplug the cable, plug it in again and choose File Transfer on the phone."

    private static func fake(_ key: String) -> Bool {
        ProcessInfo.processInfo.environment[key] == "1"
    }

    static func fuseTInstalled() -> Bool {
        if fake("DM_FAKE_NO_FUSET") { return false }
        return FileManager.default.fileExists(atPath: fuseLibPath)
    }

    /// Fixed locations, then PATH, then common Homebrew/SDK locations.
    static func findAdb() -> String? {
        if fake("DM_FAKE_NO_ADB") { return nil }
        let env = ProcessInfo.processInfo.environment
        let home = NSHomeDirectory()
        var candidates = [
            "\(home)/Library/Android/sdk/platform-tools/adb",
            "/opt/homebrew/bin/adb",
            "/usr/local/bin/adb",
            "/usr/bin/adb",
        ]
        candidates += (env["PATH"] ?? "").split(separator: ":").map { "\($0)/adb" }
        candidates += [
            "/opt/homebrew/share/android-commandlinetools/platform-tools/adb",
            "/usr/local/share/android-commandlinetools/platform-tools/adb",
            "/opt/homebrew/Caskroom/android-platform-tools/platform-tools/adb",
        ]
        for key in ["ANDROID_HOME", "ANDROID_SDK_ROOT"] {
            if let sdk = env[key], !sdk.isEmpty { candidates.append("\(sdk)/platform-tools/adb") }
        }
        return candidates.first { FileManager.default.isExecutableFile(atPath: $0) }
    }

    /// Plain sentence for a missing tool (FUSE-T first), or nil when both exist.
    static func toolProblem() -> String? {
        if !fuseTInstalled() { return fuseSentence }
        if findAdb() == nil { return adbSentence }
        return nil
    }

    static func isToolProblem(_ message: String) -> Bool {
        message == fuseSentence || message == adbSentence
    }

    /// Plain sentence for a phone that is attached but not usable.
    static func phoneProblem(_ state: PhoneState) -> String? {
        switch state {
        case .unauthorized: return unauthorizedSentence
        case .offline: return offlineSentence
        case .noPermission: return noPermissionSentence
        case .none, .ready: return nil
        }
    }

    /// Map an `adb devices` state column to a PhoneState (nil for unknown states).
    static func phoneState(adbState: String) -> PhoneState? {
        switch adbState {
        case "unauthorized": return .unauthorized
        case "offline": return .offline
        case "no permissions": return .noPermission
        default: return nil
        }
    }
}
