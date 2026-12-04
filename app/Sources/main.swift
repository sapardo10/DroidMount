import AppKit
import ServiceManagement

final class AppDelegate: NSObject, NSApplicationDelegate {
    private var statusItem: NSStatusItem!
    private let monitor = DeviceMonitor()
    private let mounter = MountController()
    private var transfer: BulkTransfer?      // retained during an active transfer
    private var progressWin: ProgressWindow?
    private var selectingDestination = false  // phone-folder picker is open

    private var lastDevices: [Device] = []
    private var lastMountState: MountController.State = .unmounted
    private var adoptInFlight = false
    private var switching = false   // suppress the "removed from Finder" notice on a switch
    /// Latest message that could not be shown as a notification (denied): the
    /// menu shows the same text until the user dismisses it.
    private var suppressedNotice: String?
    /// Consecutive failed mount attempts per serial (see RecoveryPolicy).
    private var mountFailures: [String: Int] = [:]
    /// Phones whose mounted drive dropped and is being reconnected quietly.
    private var dropped: Set<String> = []
    /// Phone of the latest mount attempt (to clear a stale warning on unplug).
    private var attemptSerial: String?
    private let lastMountedKey = "lastMountedSerial"

    // MARK: - Preferences

    private let blockedKey = "blockedAutoMountSerials"

    /// Auto-mount newly attached devices. Default on — the point of a menu-bar
    /// drive agent is "plug in, it's there".
    private var autoMountEnabled: Bool {
        get { Prefs.autoMount }
        set { Prefs.autoMount = newValue }
    }
    /// Serials the user manually unmounted — skip auto-mounting them (until they
    /// physically reconnect, or the user mounts them again explicitly).
    private var blockedSerials: [String] {
        get { UserDefaults.standard.stringArray(forKey: blockedKey) ?? [] }
        set { UserDefaults.standard.set(newValue, forKey: blockedKey) }
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        PrefsMigration.run()                    // before any setting is read
        NSApp.setActivationPolicy(.accessory)   // menu-bar agent, no Dock icon
        AppUpdater.start()                      // Sparkle builds only; no-op otherwise

        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        updateIcon(.noPhone)

        Notifier.shared.requestAuthorization()
        Notifier.shared.onSuppressed = { [weak self] text in
            self?.suppressedNotice = text
            self?.rebuildMenu()
        }
        monitor.onChange = { [weak self] new in self?.handleDeviceChange(new) }
        mounter.onStateChange = { [weak self] s in self?.handleMountStateChange(s) }
        monitor.onPendingChange = { [weak self] in self?.rebuildMenu() }
        SetupWindowController.shared.onRefresh = { [weak self] in self?.rebuildMenu() }
        SettingsWindowController.shared.onChange = { [weak self] in self?.rebuildMenu() }
        monitor.start()
        rebuildMenu()
        if !SetupWindowController.isCompleted { showSetupGuide() }

        // Re-adopt a mount that was already active (app relaunched with the drive up).
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) { [weak self] in
            guard let self, self.mounter.isMounted() else { return }
            // Pick the phone the running daemon serves, not just the first one.
            let connected = self.monitor.devices.map(\.serial)
            let saved = UserDefaults.standard.string(forKey: self.lastMountedKey)
            if let serial = RecoveryPolicy.adoptSerial(fromDaemon: MountController.daemonSerial(),
                                                       saved: saved, connected: connected) {
                self.adoptInFlight = true   // suppress the "mounted" notification
                self.mounter.adopt(serial: serial)
            } else {
                self.mounter.unmount()      // orphaned mount: clear it for a clean state
            }
        }
    }

    func applicationWillTerminate(_ notification: Notification) {
        transfer?.cancel()
        if mounter.isMounted() { mounter.unmountSync() }
    }

    // MARK: - Device / mount reactions

    private func handleDeviceChange(_ new: [Device]) {
        let oldSerials = Set(lastDevices.map(\.serial))
        let newSerials = Set(new.map(\.serial))

        // Devices that left: reset their unmount-block (a physical reconnect is a
        // fresh session), and unmount a drive whose device just vanished.
        for dev in lastDevices where !newSerials.contains(dev.serial) {
            if blockedSerials.contains(dev.serial) {
                blockedSerials = blockedSerials.filter { $0 != dev.serial }
            }
            mountFailures[dev.serial] = nil
            if case .mounted(let s) = mounter.state, s == dev.serial {
                mounter.unmount()   // state handler posts the disconnect notification
            } else if attemptSerial == dev.serial {
                // Retrying or failed for a phone that is now gone: back to "No phone connected".
                switch mounter.state {
                case .error, .recovering:
                    if dropped.remove(dev.serial) != nil {
                        Notifier.shared.post("disconnected", title: "DroidMount",
                                             message: MenuText.unplugged(phoneName(dev.serial)))
                    }
                    mounter.reset()
                default: break
                }
            }
        }

        // Newly attached devices: auto-mount, unless the user blocked this one
        // (manual unmount) or the master switch is off, or something's mounted.
        if autoMountEnabled {
            for dev in new where !oldSerials.contains(dev.serial) {
                if blockedSerials.contains(dev.serial) { continue }
                if case .mounted = mounter.state { continue }
                mounter.mount(serial: dev.serial)
            }
        }
        lastDevices = new
    }

    private func handleMountStateChange(_ s: MountController.State) {
        let adopting = adoptInFlight
        adoptInFlight = false
        defer { lastMountState = s }
        switch s {
        case .mounted(let serial):
            mountFailures[serial] = 0
            attemptSerial = serial
            UserDefaults.standard.set(serial, forKey: lastMountedKey)
            // A quiet reconnect after a drop says nothing; first mounts and adopts as before.
            let quiet = dropped.remove(serial) != nil
            if !adopting && !quiet {
                Notifier.shared.post("mounted", title: "DroidMount",
                                     message: MenuText.readyInFinder(phoneName(serial)))
                if Prefs.showInFinder { mounter.revealInFinder() }
            }
        case .unmounted:
            if case .mounted(let serial) = lastMountState {
                let name = phoneName(serial)
                if monitor.devices.contains(where: { $0.serial == serial }) {
                    if !switching {
                        Notifier.shared.post("unmounted", title: "DroidMount",
                                             message: MenuText.ejected(name))
                    }
                    switching = false
                } else {
                    Notifier.shared.post("disconnected", title: "DroidMount",
                                         message: MenuText.unplugged(name))
                }
            }
        case .error(let err):
            handleMountError(err)
        case .mounting(let serial), .recovering(let serial):
            attemptSerial = serial
        }
        rebuildMenu()
    }

    /// A mount attempt failed or the drive dropped: reconnect quietly, or tell the user.
    private func handleMountError(_ err: MountError) {
        let serial: String?
        var wasMounted = false
        switch lastMountState {
        case .mounted(let s): serial = s; wasMounted = true
        case .mounting(let s), .recovering(let s): serial = s
        default: serial = attemptSerial
        }
        guard let serial else {
            NSLog("DroidMount: mount failed: %@", String(describing: err))
            if !err.isToolProblem {
                Notifier.shared.post("mount-error", title: "DroidMount", message: err.sentence)
            }
            return
        }
        attemptSerial = serial
        if wasMounted { dropped.insert(serial) }
        let failures = (mountFailures[serial] ?? 0) + 1
        mountFailures[serial] = failures
        let connected = monitor.devices.contains { $0.serial == serial }
        NSLog("DroidMount: mount error %@ (failure %d, phone connected: %d)",
              String(describing: err), failures, connected ? 1 : 0)
        switch RecoveryPolicy.decide(error: err, failures: failures, deviceConnected: connected) {
        case .retry(let delay):
            mounter.markRecovering(serial: serial)
            scheduleMountRetry(serial, after: delay)
        case .abandon:
            if dropped.remove(serial) != nil {
                Notifier.shared.post("disconnected", title: "DroidMount",
                                     message: MenuText.unplugged(phoneName(serial)))
            }
            mounter.reset()
        case .giveUp:
            dropped.remove(serial)
            Notifier.shared.post("mount-error", title: "DroidMount",
                                 message: MenuText.mountFailed(phoneName(serial), err))
        case .ignore:
            dropped.remove(serial)
            mountFailures[serial] = nil   // menu header and Setup Guide explain it
        }
    }

    private func phoneName(_ serial: String) -> String {
        MenuText.names(monitor.devices)[serial] ?? "Your phone"
    }

    private func updateIcon(_ state: IconState) {
        guard let button = statusItem.button else { return }
        let img = NSImage(systemSymbolName: state.symbol, accessibilityDescription: state.label)
            ?? NSImage(systemSymbolName: "iphone.gen3", accessibilityDescription: state.label)
        img?.isTemplate = true
        button.image = img
        button.toolTip = state.label
    }

    private var copying: Bool { transfer != nil || selectingDestination }

    private func scheduleMountRetry(_ serial: String, after delay: TimeInterval) {
        DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
            guard let self else { return }
            // Only continue if nothing else happened meanwhile (unplug, eject, other mount).
            guard case .recovering(let s) = self.mounter.state, s == serial else { return }
            guard self.monitor.devices.contains(where: { $0.serial == serial }) else {
                self.mounter.reset()
                return
            }
            self.mounter.mount(serial: serial)
        }
    }

    // MARK: - Menu

    private func rebuildMenu() {
        let toolProblem = SetupCheck.toolProblem()
        let icon = MenuText.iconState(toolProblem: toolProblem, mount: mounter.state,
                                      devices: monitor.devices, pending: monitor.pending,
                                      copying: copying)
        updateIcon(icon)

        let menu = NSMenu()
        menu.addItem(disabledItem(MenuText.header(toolProblem: toolProblem, mount: mounter.state,
                                                  devices: monitor.devices, pending: monitor.pending,
                                                  copying: copying)))
        // Pending phones (not ready) and any message hidden by denied notifications.
        for p in monitor.pending {
            if let sentence = SetupCheck.phoneProblem(p.state),
               !(monitor.devices.isEmpty && monitor.pending.first == p) {
                menu.addItem(disabledItem("⚠ " + sentence))
            }
        }
        if let notice = suppressedNotice {
            menu.addItem(disabledItem("⚠ " + notice))
            menu.addItem(actionItem("Dismiss Message", #selector(dismissNotice)))
        }
        menu.addItem(.separator())

        let names = MenuText.names(monitor.devices)
        if monitor.devices.count == 1 {
            for item in phoneItems(monitor.devices[0], names: names) { menu.addItem(item) }
        } else {
            // Several phones: each one listed with its state and its own submenu.
            for device in monitor.devices {
                let name = names[device.serial] ?? device.model
                let top = NSMenuItem(title: "\(name) — \(stateWord(device.serial))",
                                     action: nil, keyEquivalent: "")
                let sub = NSMenu()
                for item in phoneItems(device, names: names) { sub.addItem(item) }
                top.submenu = sub
                menu.addItem(top)
            }
        }

        menu.addItem(.separator())
        menu.addItem(actionItem("Settings…", #selector(openSettings)))
        menu.addItem(actionItem("Setup Guide…", #selector(openSetupGuide)))
        menu.addItem(actionItem("Help", #selector(openHelp)))
        menu.addItem(actionItem("Show Log", #selector(showLog)))
        menu.addItem(actionItem("Check for Updates…", #selector(checkForUpdates)))
        menu.addItem(actionItem("About DroidMount", #selector(showAbout)))
        menu.addItem(.separator())
        let quit = actionItem("Quit DroidMount", #selector(quit))
        quit.keyEquivalent = "q"
        quit.keyEquivalentModifierMask = .command
        menu.addItem(quit)
        statusItem.menu = menu
    }

    private func stateWord(_ serial: String) -> String {
        switch mounter.state {
        case .mounted(let s) where s == serial: return "in Finder"
        case .mounting(let s) where s == serial, .recovering(let s) where s == serial: return "connecting"
        default: return "ready"
        }
    }

    /// Actions for one phone: show in Finder / open / eject, and copy files.
    private func phoneItems(_ device: Device, names: [String: String]) -> [NSMenuItem] {
        let name = names[device.serial] ?? device.model
        var items: [NSMenuItem] = []
        switch mounter.state {
        case .mounted(let s) where s == device.serial:
            items.append(actionItem("Open “\(name)” in Finder", #selector(openFinder)))
            items.append(actionItem("Eject “\(name)”", #selector(unmount)))
        case .mounting(let s) where s == device.serial, .recovering(let s) where s == device.serial:
            items.append(disabledItem("Connecting “\(name)”…"))
        case .mounting, .recovering:
            items.append(disabledItem("Wait for the other phone to finish connecting"))
        default:
            let title = mounter.state.isMounted
                ? "Switch to “\(name)” in Finder" : "Show “\(name)” in Finder"
            let item = actionItem(title, #selector(mountDevice(_:)))
            item.representedObject = device.serial
            items.append(item)
        }
        let copy = actionItem("Copy Selected Files…", #selector(sendFinderSelection(_:)))
        copy.representedObject = device.serial
        copy.toolTip = MenuText.copyExplanation
        items.append(copy)
        items.append(disabledItem("  Select files in Finder first: phone → Mac or Mac → phone"))
        return items
    }

    private func disabledItem(_ title: String) -> NSMenuItem {
        let item = NSMenuItem(title: title, action: nil, keyEquivalent: "")
        item.isEnabled = false
        return item
    }

    @objc private func dismissNotice() {
        suppressedNotice = nil
        rebuildMenu()
    }

    private func actionItem(_ title: String, _ sel: Selector) -> NSMenuItem {
        let item = NSMenuItem(title: title, action: sel, keyEquivalent: "")
        item.target = self
        return item
    }

    // MARK: - Actions

    @objc private func mountDevice(_ sender: NSMenuItem) {
        guard let serial = sender.representedObject as? String else { return }
        blockedSerials = blockedSerials.filter { $0 != serial }   // explicit mount wins
        mountFailures[serial] = 0
        if case .mounted(let old) = mounter.state, old != serial {
            // Switch: eject the current phone (and keep it from auto-reconnecting).
            if !blockedSerials.contains(old) { blockedSerials = blockedSerials + [old] }
            switching = true            // cleared by the state handler
            mounter.unmount { [weak self] in self?.mounter.mount(serial: serial) }
            return
        }
        mounter.mount(serial: serial)
    }

    @objc private func unmount() {
        // Remember the user said "no" to this device until it reconnects.
        if case .mounted(let serial) = mounter.state, !blockedSerials.contains(serial) {
            blockedSerials = blockedSerials + [serial]
        }
        mounter.unmount()
    }

    @objc private func openFinder() { mounter.revealInFinder() }

    @objc private func openSetupGuide() { showSetupGuide() }

    private func showSetupGuide() {
        SetupWindowController.shared.show(monitor: monitor)
    }

    @objc private func openSettings() { SettingsWindowController.shared.show() }

    @objc private func openHelp() { NSWorkspace.shared.open(UpdateChecker.helpURL) }

    @objc private func showAbout() { AboutWindow.show() }

    @objc private func showLog() {
        let url = AboutInfo.logURL
        if FileManager.default.fileExists(atPath: url.path) {
            NSWorkspace.shared.activateFileViewerSelecting([url])
        } else {
            alert("There is no log yet. It appears after DroidMount first connects a phone.")
        }
    }

    @objc private func checkForUpdates() {
        if AppUpdater.checkForUpdates() { return }   // Sparkle: download, install, relaunch
        UpdateChecker.check(current: AboutInfo.version) { [weak self] result in
            guard let self else { return }
            NSApp.activate(ignoringOtherApps: true)
            switch result {
            case .upToDate:
                self.alert("You're up to date. DroidMount \(AboutInfo.version) is the latest version.")
            case .failed:
                self.alert(UpdateChecker.failureText)
            case .newer(let version, let page):
                let a = NSAlert()
                a.messageText = "DroidMount \(version) is available"
                a.informativeText = "You have version \(AboutInfo.version)."
                a.addButton(withTitle: "Download")
                a.addButton(withTitle: "Not Now")
                if a.runModal() == .alertFirstButtonReturn { NSWorkspace.shared.open(page) }
            }
        }
    }

    @objc private func quit() {
        NSApp.terminate(nil)     // applicationShouldTerminate asks first if a copy is running
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard let bt = transfer else { return .terminateNow }
        NSApp.activate(ignoringOtherApps: true)
        let a = NSAlert()
        a.messageText = "A copy is in progress. Quit anyway?"
        a.informativeText = "Items not yet copied will be left out."
        a.addButton(withTitle: "Quit")
        a.addButton(withTitle: "Keep Copying")
        guard a.runModal() == .alertFirstButtonReturn else { return .terminateCancel }
        bt.cancel()            // stops the adb children
        return .terminateNow
    }

    // MARK: - Bulk transfer (fast path, bypasses FUSE)

    @objc private func sendFinderSelection(_ sender: NSMenuItem) {
        sendFinderSelection(serial: sender.representedObject as? String)
    }

    private func sendFinderSelection(serial chosen: String?) {
        // A copy is already running: show its window, never start a second job.
        if transfer != nil || selectingDestination {
            progressWin?.show()
            return
        }
        guard let serial = chosen ?? activeSerial() else { alert("Plug in your phone first."); return }
        guard var bt = BulkTransfer(serial: serial) else { alert(SetupCheck.adbSentence); return }

        let selection = BulkTransfer.finderSelection()
        if selection.denied { showAutomationDenied(); return }
        switch bt.classify(selection.paths) {
        case .empty:
            alert("Select files in Finder first.\n\n• Phone → Mac: select items inside the mounted phone.\n• Mac → Phone: select files in any Mac folder.")
        case .mixed:
            alert("Your selection mixes phone and Mac files. Select one side or the other.")
        case .phone(let devicePaths):
            // Files inside the Finder drive live on the phone that is mounted.
            if case .mounted(let m) = mounter.state, m != serial, let other = BulkTransfer(serial: m) {
                bt = other
            }
            guard let dest = chooseMacFolder() else { return }
            startTransfer(bt, .phoneToMac, items: devicePaths, dest: dest, verb: "Copying to Mac")
        case .mac(let localPaths):
            selectingDestination = true
            rebuildMenu()
            choosePhoneFolder(serial: serial) { [weak self] dest in
                guard let self else { return }
                self.selectingDestination = false
                self.rebuildMenu()
                guard let dest = dest else { return }
                self.startTransfer(bt, .macToPhone, items: localPaths, dest: dest, verb: "Copying to phone")
            }
        }
    }

    private func startTransfer(_ bt: BulkTransfer, _ dir: BulkTransfer.Direction,
                               items: [String], dest: String, verb: String) {
        let plural = items.count == 1 ? "" : "s"
        let win = ProgressWindow(title: "\(verb) — \(items.count) item\(plural)", total: items.count)
        win.onCancel = { bt.cancel() }
        transfer = bt
        progressWin = win
        win.show()
        rebuildMenu()
        bt.run(direction: dir, items: items, destination: dest,
               progress: { done, total, label, bytes, totalBytes in
                   win.update(done: done, total: total, label: label,
                              bytes: bytes, totalBytes: totalBytes)
               },
               completion: { [weak self] outcome in
                   DispatchQueue.main.async {
                       self?.transfer = nil
                       self?.progressWin = nil
                       self?.rebuildMenu()
                       switch outcome {
                       case .failed, .cancelled, .disconnected:
                           let (text, title): (String, String)
                           switch outcome {
                           case .cancelled(let d, let t, let left):
                               text = BulkTransfer.cancelMessage(done: d, total: t, leftover: left)
                               title = "DroidMount: copy cancelled"
                           case .disconnected(let d, let t):
                               text = BulkTransfer.disconnectMessage(done: d, total: t)
                               title = "DroidMount: copy stopped"
                           case .failed(let e):
                               NSLog("DroidMount: transfer failed: %@", e)
                               text = MenuText.transferFailed
                               title = "DroidMount: copy failed"
                           case .success:
                               return
                           }
                           win.finish()
                           Notifier.shared.post("transfer-error", title: title, message: text)
                           self?.alert(text)
                       case .success:
                           let noun = dir == .phoneToMac ? "Mac" : "phone"
                           let msg = "Copied \(items.count) item\(plural) to \(noun)."
                           win.done(message: msg)
                           Notifier.shared.post("transfer-done", title: "DroidMount", message: msg)
                           if dir == .phoneToMac {
                               NSWorkspace.shared.selectFile(nil, inFileViewerRootedAtPath: dest)
                           }
                       }
                   }
               })
    }

    /// Serial to use: the mounted device if any, else the single/first attached device.
    private func activeSerial() -> String? {
        if case .mounted(let s) = mounter.state { return s }
        return monitor.devices.first?.serial
    }

    private func chooseMacFolder() -> String? {
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.canCreateDirectories = true
        panel.prompt = "Copy Here"
        panel.message = "Choose where to save on your Mac"
        NSApp.activate(ignoringOtherApps: true)
        return panel.runModal() == .OK ? panel.url?.path : nil
    }

    /// Ask for a phone destination, listing the REAL top-level folders on the device
    /// (fetched over adb) so the combo box matches what's actually there.
    private func choosePhoneFolder(serial: String, _ completion: @escaping (String?) -> Void) {
        let fallback = [
            "/sdcard/Download", "/sdcard/DCIM/Camera", "/sdcard/Movies",
            "/sdcard/Pictures", "/sdcard/Music",
        ]
        guard let adb = MountController.adbPath() else {
            presentPhoneFolderPicker(fallback, completion: completion)
            return
        }
        DispatchQueue.global(qos: .userInitiated).async {
            let (status, out) = Self.runADBShell(adb: adb, serial: serial,
                                                 script: "find /sdcard -maxdepth 1 -mindepth 1 -type d 2>/dev/null")
            var dirs = status == 0
                ? out.split(separator: "\n").map(String.init).filter { $0.hasPrefix("/sdcard/") }
                : []
            if dirs.isEmpty { dirs = fallback }
            let missing = fallback.filter { !dirs.contains($0) }
            dirs = missing + dirs.sorted()
            DispatchQueue.main.async {
                self.presentPhoneFolderPicker(dirs, completion: completion)
            }
        }
    }

    private func presentPhoneFolderPicker(_ options: [String],
                                         completion: @escaping (String?) -> Void) {
        NSApp.activate(ignoringOtherApps: true)
        let alert = NSAlert()
        alert.messageText = "Copy to which folder on the phone?"
        alert.informativeText = "Pick or type a destination on the device."
        let combo = NSComboBox(frame: NSRect(x: 0, y: 0, width: 320, height: 26))
        combo.addItems(withObjectValues: options)
        combo.stringValue = options.contains("/sdcard/Download")
            ? "/sdcard/Download" : (options.first ?? "")
        alert.accessoryView = combo
        alert.addButton(withTitle: "Copy")
        alert.addButton(withTitle: "Cancel")
        guard alert.runModal() == .alertFirstButtonReturn else {
            completion(nil)
            return
        }
        let v = combo.stringValue.trimmingCharacters(in: .whitespaces)
        completion(v.isEmpty ? nil : v)
    }

    private static func runADBShell(adb: String, serial: String, script: String) -> (Int32, String) {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: adb)
        p.arguments = ["-s", serial, "shell", script]
        let pipe = Pipe()
        p.standardOutput = pipe
        p.standardError = FileHandle.nullDevice
        do { try p.run() } catch { return (-1, "") }
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        return (p.terminationStatus, String(data: data, encoding: .utf8) ?? "")
    }

    private func showAutomationDenied() {
        let a = NSAlert()
        a.messageText = "DroidMount"
        a.informativeText = BulkTransfer.automationDeniedMessage
        a.addButton(withTitle: "Open Automation Settings")
        a.addButton(withTitle: "Cancel")
        NSApp.activate(ignoringOtherApps: true)
        if a.runModal() == .alertFirstButtonReturn,
           let url = URL(string: BulkTransfer.automationSettingsURL) {
            NSWorkspace.shared.open(url)
        }
    }

    private func alert(_ msg: String) {
        let a = NSAlert()
        a.messageText = "DroidMount"
        a.informativeText = msg
        NSApp.activate(ignoringOtherApps: true)
        a.runModal()
    }
}

// MARK: - Signal cleanup
//
// An accessory app launched from a terminal dies on SIGTERM via the default
// disposition — AppKit never runs applicationWillTerminate, so the FUSE mount
// and its daemon would be orphaned (the mount entry sticks around). Install a
// handler that best-effort unmounts by replacing the process with
// `umount <mountpoint>`; the daemon's fuse loop then sees ENOTCONN and exits
// on its own. (The menu Quit path goes through terminate: and does the full
// unmount with the diskutil force fallback.)

var gUmountCmd: UnsafeMutablePointer<CChar>? = nil
var gUmountArgv: [UnsafeMutablePointer<CChar>?] = []

func installSignalCleanup(mountPoint: String) {
    gUmountCmd = strdup("/sbin/umount")
    let mp = strdup(mountPoint)
    let name = strdup("umount")
    gUmountArgv = [name, mp, nil]
    guard gUmountCmd != nil, mp != nil, name != nil else { return }
    let handler: @convention(c) (Int32) -> Void = { _ in
        execv(gUmountCmd, &gUmountArgv)   // replaces the process image
        _exit(1)                          // exec failed: just die
    }
    signal(SIGTERM, handler)
    signal(SIGINT, handler)
    signal(SIGHUP, handler)
}

let app = NSApplication.shared
let delegate = AppDelegate()
app.delegate = delegate
installSignalCleanup(mountPoint: MountController.mountPoint)
app.run()
