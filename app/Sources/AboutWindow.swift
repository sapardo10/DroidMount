import AppKit

enum AboutInfo {
    static var version: String {
        Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "unknown"
    }
    /// Present only when the bundle ships the adb license text.
    static var noticeURL: URL? {
        Bundle.main.url(forResource: "NOTICE-adb", withExtension: "txt")
    }
    static let adbLine = "Includes Android platform-tools (adb), Apache License 2.0"
    static var logURL: URL {
        URL(fileURLWithPath: (NSHomeDirectory() as NSString).appendingPathComponent("Library/Logs/DroidMount/daemon.log"))
    }
}

enum AboutWindow {
    static func show() {
        NSApp.activate(ignoringOtherApps: true)
        let a = NSAlert()
        a.messageText = "DroidMount"
        var text = "Version \(AboutInfo.version)\nYour Android phone as a drive in Finder.\n\(UpdateChecker.repoURL.absoluteString)"
        if AboutInfo.noticeURL != nil { text += "\n\n" + AboutInfo.adbLine }
        a.informativeText = text
        a.icon = NSApp.applicationIconImage
        a.addButton(withTitle: "OK")
        a.addButton(withTitle: "Open Website")
        if AboutInfo.noticeURL != nil { a.addButton(withTitle: "View License") }
        switch a.runModal() {
        case .alertSecondButtonReturn: NSWorkspace.shared.open(UpdateChecker.repoURL)
        case .alertThirdButtonReturn: if let u = AboutInfo.noticeURL { NSWorkspace.shared.open(u) }
        default: break
        }
    }
}
