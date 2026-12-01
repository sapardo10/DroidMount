import AppKit
import ServiceManagement

/// Preferences shared by the menu code and the Settings window.
enum Prefs {
    static let autoMountKey = "autoMount"
    static let showInFinderKey = "showInFinderAfterConnect"

    static var autoMount: Bool {
        get { UserDefaults.standard.object(forKey: autoMountKey) as? Bool ?? true }
        set { UserDefaults.standard.set(newValue, forKey: autoMountKey) }
    }
    /// Open the phone drive in Finder after it connects. Default off (a notification says it is ready).
    static var showInFinder: Bool {
        get { UserDefaults.standard.object(forKey: showInFinderKey) as? Bool ?? false }
        set { UserDefaults.standard.set(newValue, forKey: showInFinderKey) }
    }
    static var launchAtLoginAvailable: Bool {
        if #available(macOS 13.0, *) { return true }
        return false
    }
    static var launchAtLogin: Bool {
        if #available(macOS 13.0, *) { return SMAppService.mainApp.status == .enabled }
        return false
    }
    static func setLaunchAtLogin(_ on: Bool) throws {
        if #available(macOS 13.0, *) {
            if on { try SMAppService.mainApp.register() } else { try SMAppService.mainApp.unregister() }
        }
    }
}

final class SettingsWindowController: NSObject, NSWindowDelegate {
    static let shared = SettingsWindowController()
    private var window: NSWindow?
    private var autoBox: NSButton!
    private var loginBox: NSButton!
    private var finderBox: NSButton!
    /// Called after a setting changes so the menu can follow.
    var onChange: (() -> Void)?

    func show() {
        if window == nil { build() }
        autoBox.state = Prefs.autoMount ? .on : .off
        loginBox.state = Prefs.launchAtLogin ? .on : .off
        finderBox.state = Prefs.showInFinder ? .on : .off
        NSApp.activate(ignoringOtherApps: true)
        window?.makeKeyAndOrderFront(nil)
    }

    private func build() {
        let w = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 420, height: 190),
                         styleMask: [.titled, .closable], backing: .buffered, defer: false)
        w.title = "DroidMount Settings"
        w.isReleasedWhenClosed = false
        w.delegate = self
        w.center()

        autoBox = NSButton(checkboxWithTitle: "Connect my phone automatically", target: self, action: #selector(changed(_:)))
        loginBox = NSButton(checkboxWithTitle: "Open DroidMount when I log in", target: self, action: #selector(changed(_:)))
        finderBox = NSButton(checkboxWithTitle: "Show the phone in Finder after it connects", target: self, action: #selector(changed(_:)))
        loginBox.isEnabled = Prefs.launchAtLoginAvailable

        let stack = NSStackView(views: [autoBox, loginBox, finderBox])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 14
        stack.edgeInsets = NSEdgeInsets(top: 24, left: 24, bottom: 24, right: 24)
        stack.translatesAutoresizingMaskIntoConstraints = false
        let content = NSView()
        content.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: content.leadingAnchor),
            stack.trailingAnchor.constraint(lessThanOrEqualTo: content.trailingAnchor),
            stack.topAnchor.constraint(equalTo: content.topAnchor),
            stack.bottomAnchor.constraint(equalTo: content.bottomAnchor),
        ])
        w.contentView = content
        window = w
    }

    @objc private func changed(_ sender: NSButton) {
        let on = sender.state == .on
        if sender === autoBox { Prefs.autoMount = on }
        else if sender === finderBox { Prefs.showInFinder = on }
        else if sender === loginBox {
            do { try Prefs.setLaunchAtLogin(on) } catch {
                NSLog("DroidMount: launch at login failed: %@", error.localizedDescription)
                sender.state = Prefs.launchAtLogin ? .on : .off
                let a = NSAlert()
                a.messageText = "Couldn't change this setting. You can change it in System Settings → General → Login Items."
                a.runModal()
            }
        }
        onChange?()
    }
}
