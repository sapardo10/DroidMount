import Foundation

/// Why a mount failed. Raw detail goes to the log only; the user sees `sentence`.
enum MountError: Equatable {
    case timeout, daemonExited, fuseTMissing, adbMissing, deviceGone
    case daemonMissing      // bundled adbfs not found
    case launchFailed       // adbfs could not be started

    /// FUSE-T / adb missing: fix is in the Setup Guide, retrying cannot help.
    var isToolProblem: Bool { self == .fuseTMissing || self == .adbMissing }

    /// Short cause, used inside longer sentences.
    var cause: String {
        switch self {
        case .timeout: return "The phone took too long to answer."
        case .daemonExited: return "The connection to the phone stopped."
        case .deviceGone: return "The phone was unplugged."
        case .daemonMissing, .launchFailed: return "DroidMount's drive component could not start. Reinstall DroidMount."
        case .fuseTMissing: return SetupCheck.fuseSentence
        case .adbMissing: return SetupCheck.adbSentence
        }
    }

    /// Full plain sentence for the menu: names the cause and the next action.
    var sentence: String {
        switch self {
        case .fuseTMissing, .adbMissing: return cause
        case .deviceGone: return "The phone was unplugged. Plug it back in to use it again."
        case .daemonMissing, .launchFailed: return cause
        case .timeout, .daemonExited:
            return "DroidMount couldn't show your phone in Finder. \(cause) Unplug the cable, plug it in again, then choose Show in Finder."
        }
    }
}

enum RecoveryAction: Equatable {
    case retry(after: TimeInterval)   // reconnect quietly
    case giveUp                       // tell the user, keep the warning
    case abandon                      // phone gone: back to "No phone connected"
    case ignore                       // tool problem or nothing to retry: shown by the menu
}

/// Retry decision after a failed or dropped mount. Pure, so dmtest can check it.
enum RecoveryPolicy {
    /// Total of the delays is 15 s: the drive is back within 15 s or the user is told.
    static let delays: [TimeInterval] = [1, 2, 3, 4, 5]

    /// `failures` counts failures in a row, including this one (first failure = 1).
    static func decide(error: MountError, failures: Int, deviceConnected: Bool) -> RecoveryAction {
        if error.isToolProblem { return .ignore }
        if !deviceConnected || error == .deviceGone { return .abandon }
        if error == .daemonMissing || error == .launchFailed { return .giveUp }
        guard failures >= 1, failures <= delays.count else { return .giveUp }
        return .retry(after: delays[failures - 1])
    }

    /// Serial of the mounted phone from one `ps eww` line of the adbfs daemon.
    static func serial(fromPsLine line: String) -> String? {
        guard line.contains("adbfs"), let r = line.range(of: "ANDROID_SERIAL=") else { return nil }
        let rest = line[r.upperBound...]
        let s = rest.prefix { !$0.isWhitespace }
        return s.isEmpty ? nil : String(s)
    }

    /// Which phone an already-mounted drive belongs to when the app relaunches.
    static func adoptSerial(fromDaemon daemon: String?, saved: String?, connected: [String]) -> String? {
        for c in [daemon, saved] { if let c, connected.contains(c) { return c } }
        return connected.count == 1 ? connected[0] : nil
    }
}
