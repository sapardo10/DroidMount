import Foundation

/// Menu-bar icon state. Pure logic (no AppKit) so dmtest --selftest can check it.
enum IconState: Equatable {
    case noPhone, ready, mounted, busy, problem

    /// SF Symbol drawn as a template image (dark-mode friendly).
    var symbol: String {
        switch self {
        case .noPhone: return "iphone.slash"
        case .ready: return "iphone.gen3"
        case .mounted: return "externaldrive.fill"
        case .busy: return "arrow.triangle.2.circlepath"
        case .problem: return "exclamationmark.triangle"
        }
    }

    var label: String {
        switch self {
        case .noPhone: return "DroidMount: no phone"
        case .ready: return "DroidMount: phone ready"
        case .mounted: return "DroidMount: phone in Finder"
        case .busy: return "DroidMount: working"
        case .problem: return "DroidMount: needs attention"
        }
    }
}

/// Plain-language text for the menu and notifications. No serials, no raw errors.
enum MenuText {
    static let fallbackModel = "Android phone"
    static let genericMountProblem = "DroidMount couldn't show your phone in Finder. Unplug the cable, plug it in again, then choose Show in Finder."

    /// Model name for display: trimmed, "Android phone" when unknown.
    static func cleanModel(_ raw: String?) -> String {
        let t = (raw ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        return t.isEmpty ? fallbackModel : t
    }

    /// Display names by serial. Phones with the same model get " (2)", " (3)".
    static func names(_ devices: [Device]) -> [String: String] {
        var seen: [String: Int] = [:]
        var total: [String: Int] = [:]
        for d in devices { total[d.model, default: 0] += 1 }
        var out: [String: String] = [:]
        for d in devices {
            seen[d.model, default: 0] += 1
            let n = seen[d.model]!
            out[d.serial] = (total[d.model] ?? 1) > 1 && n > 1 ? "\(d.model) (\(n))" : d.model
        }
        return out
    }

    static func iconState(toolProblem: String?, mount: MountController.State,
                          devices: [Device], pending: [PendingDevice], copying: Bool) -> IconState {
        if copying { return .busy }
        switch mount {
        case .mounting: return .busy
        case .mounted: return .mounted
        case .error: return .problem
        case .unmounted: break
        }
        if toolProblem != nil { return .problem }
        if devices.isEmpty { return pending.isEmpty ? .noPhone : .problem }
        return .ready
    }

    /// Turn a raw mount error into a sentence that names the next action.
    /// Tool problems (FUSE-T, adb) are already plain sentences and pass through.
    static func plainMountError(_ raw: String) -> String {
        SetupCheck.isToolProblem(raw) ? raw : genericMountProblem
    }

    static func header(toolProblem: String?, mount: MountController.State,
                       devices: [Device], pending: [PendingDevice], copying: Bool) -> String {
        let names = MenuText.names(devices)
        func name(_ serial: String) -> String { names[serial] ?? "Your phone" }
        switch mount {
        case .mounting(let s): return "Connecting \(name(s))…"
        case .mounted(let s): return copying ? "Copying files…" : "\(name(s)) is ready in Finder"
        case .error(let m): return "⚠ " + plainMountError(m)
        case .unmounted: break
        }
        if copying { return "Copying files…" }
        if let p = toolProblem { return "⚠ " + p }
        if devices.isEmpty {
            if let p = pending.first, let s = SetupCheck.phoneProblem(p.state) { return "⚠ " + s }
            return "No phone connected. Plug it in with a USB cable."
        }
        if devices.count == 1 { return "\(devices[0].model) is connected" }
        return "\(devices.count) phones connected"
    }

    // Notifications (each names what happened and, for problems, what to do).
    static func readyInFinder(_ name: String) -> String { "\(name) is ready in Finder." }
    static func ejected(_ name: String) -> String { "\(name) was removed from Finder." }
    static func unplugged(_ name: String) -> String { "\(name) was unplugged. Plug it back in to use it again." }
    static func mountFailed(_ name: String) -> String {
        "DroidMount couldn't show \(name) in Finder. Unplug the cable, plug it in again, then choose Show in Finder."
    }
    static let transferFailed = "The copy didn't finish. Make sure the phone is unlocked and has free space, then try again."
    static let copyExplanation = "Copy files between your Mac and the phone, much faster than dragging in Finder."
}

extension MountController.State {
    var isMounted: Bool { if case .mounted = self { return true }; return false }
}
