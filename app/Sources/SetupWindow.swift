import AppKit

/// "Welcome to DroidMount" window: three rows (FUSE-T, adb, phone), re-checked every 2 s.
final class SetupWindowController: NSObject, NSWindowDelegate {
    static let completedKey = "setupCompleted"
    static let shared = SetupWindowController()

    private var window: NSWindow?
    private var rows = NSStackView()
    private var timer: Timer?
    private weak var monitor: DeviceMonitor?
    private var urls: [NSButton: URL] = [:]
    /// Called when the window refreshes, so the menu can follow the checks.
    var onRefresh: (() -> Void)?

    static var isCompleted: Bool { UserDefaults.standard.bool(forKey: completedKey) }

    func show(monitor: DeviceMonitor) {
        self.monitor = monitor
        if window == nil { buildWindow() }
        refresh()
        timer?.invalidate()
        timer = Timer.scheduledTimer(withTimeInterval: 2.0, repeats: true) { [weak self] _ in
            self?.refresh()
        }
        NSApp.activate(ignoringOtherApps: true)
        window?.makeKeyAndOrderFront(nil)
    }

    func windowWillClose(_ notification: Notification) {
        timer?.invalidate(); timer = nil
    }

    // MARK: - Layout

    private func buildWindow() {
        let w = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 520, height: 420),
                         styleMask: [.titled, .closable], backing: .buffered, defer: false)
        w.title = "Welcome to DroidMount"
        w.isReleasedWhenClosed = false
        w.delegate = self
        w.center()

        let title = NSTextField(labelWithString: "Welcome to DroidMount")
        title.font = .systemFont(ofSize: 22, weight: .semibold)
        let sub = NSTextField(wrappingLabelWithString: "Three things must be ready before your phone shows up in Finder.")
        sub.textColor = .secondaryLabelColor

        rows.orientation = .vertical
        rows.alignment = .leading
        rows.spacing = 16

        let outer = NSStackView(views: [title, sub, rows])
        outer.orientation = .vertical
        outer.alignment = .leading
        outer.spacing = 14
        outer.edgeInsets = NSEdgeInsets(top: 24, left: 24, bottom: 24, right: 24)
        outer.translatesAutoresizingMaskIntoConstraints = false

        let content = NSView()
        content.addSubview(outer)
        NSLayoutConstraint.activate([
            outer.leadingAnchor.constraint(equalTo: content.leadingAnchor),
            outer.trailingAnchor.constraint(equalTo: content.trailingAnchor),
            outer.topAnchor.constraint(equalTo: content.topAnchor),
            outer.bottomAnchor.constraint(equalTo: content.bottomAnchor),
            content.widthAnchor.constraint(equalToConstant: 520),
        ])
        w.contentView = content
        window = w
    }

    // MARK: - Checks

    private struct Row {
        var title: String
        var ok: Bool
        var detail: String          // empty when ok
        var buttonTitle: String? = nil
        var url: URL? = nil
        var selectable: String? = nil
    }

    private func refresh() {
        guard let monitor else { return }
        let fuseOK = SetupCheck.fuseTInstalled()
        let adbOK = SetupCheck.findAdb() != nil
        let phone = monitor.phoneState

        var list: [Row] = []
        list.append(fuseOK
            ? Row(title: "Drive component (FUSE-T)", ok: true, detail: "")
            : Row(title: "Drive component (FUSE-T)", ok: false, detail: SetupCheck.fuseSentence,
                  buttonTitle: "Get FUSE-T", url: URL(string: "https://www.fuse-t.org")))
        list.append(adbOK
            ? Row(title: "Phone link (adb)", ok: true, detail: "")
            : Row(title: "Phone link (adb)", ok: false,
                  detail: SetupCheck.adbSentence + "\nIf you use Homebrew, run this in Terminal:",
                  buttonTitle: "How to Install",
                  url: URL(string: "https://developer.android.com/tools/releases/platform-tools"),
                  selectable: "brew install android-platform-tools"))

        let phoneTitle = "Your phone"
        if !adbOK {
            list.append(Row(title: phoneTitle, ok: false, detail: "Install the phone link first."))
        } else if case .ready(let model) = phone {
            list.append(Row(title: phoneTitle, ok: true, detail: "\(model) is connected."))
        } else if let problem = SetupCheck.phoneProblem(phone) {
            list.append(Row(title: phoneTitle, ok: false, detail: problem))
        } else {
            list.append(Row(title: phoneTitle, ok: false, detail:
                "Turn on USB debugging on your phone:\n"
                + "1. Open Settings → About phone.\n"
                + "2. Tap Build number 7 times.\n"
                + "3. Open Developer options and turn on USB debugging.\n"
                + "4. Connect the phone to this Mac with a USB cable."))
        }

        let allOK = fuseOK && adbOK && { if case .ready = phone { return true } else { return false } }()
        if allOK { UserDefaults.standard.set(true, forKey: Self.completedKey) }
        render(list, allOK: allOK)
        onRefresh?()
    }

    private func render(_ list: [Row], allOK: Bool) {
        for v in rows.arrangedSubviews { rows.removeArrangedSubview(v); v.removeFromSuperview() }
        urls.removeAll()
        for r in list { rows.addArrangedSubview(makeRow(r)) }
        if allOK {
            let done = NSTextField(labelWithString: "You're all set")
            done.font = .systemFont(ofSize: 16, weight: .semibold)
            let btn = NSButton(title: "Done", target: self, action: #selector(doneTapped))
            btn.keyEquivalent = "\r"
            btn.bezelStyle = .rounded
            let row = NSStackView(views: [done, btn])
            row.spacing = 14
            rows.addArrangedSubview(row)
        }
    }

    private func makeRow(_ r: Row) -> NSView {
        let icon = NSImageView()
        let name = r.ok ? "checkmark.circle.fill" : "exclamationmark.triangle.fill"
        icon.image = NSImage(systemSymbolName: name, accessibilityDescription: r.ok ? "Ready" : "Needs attention")
        icon.contentTintColor = r.ok ? .systemGreen : .systemOrange
        icon.setContentHuggingPriority(.required, for: .horizontal)
        icon.widthAnchor.constraint(equalToConstant: 24).isActive = true

        let title = NSTextField(labelWithString: r.title)
        title.font = .systemFont(ofSize: 13, weight: .semibold)
        var text: [NSView] = [title]
        if !r.detail.isEmpty {
            let d = NSTextField(wrappingLabelWithString: r.detail)
            d.preferredMaxLayoutWidth = 430
            d.textColor = .secondaryLabelColor
            text.append(d)
        }
        if let cmd = r.selectable {
            let f = NSTextField(string: cmd)
            f.isEditable = false
            f.isSelectable = true
            f.isBordered = false
            f.drawsBackground = false
            f.font = .monospacedSystemFont(ofSize: 12, weight: .regular)
            text.append(f)
        }
        if let t = r.buttonTitle, let url = r.url {
            let b = NSButton(title: t, target: self, action: #selector(openURL(_:)))
            b.bezelStyle = .rounded
            urls[b] = url
            text.append(b)
        }
        let col = NSStackView(views: text)
        col.orientation = .vertical
        col.alignment = .leading
        col.spacing = 4
        let row = NSStackView(views: [icon, col])
        row.orientation = .horizontal
        row.alignment = .top
        row.spacing = 10
        return row
    }

    @objc private func openURL(_ sender: NSButton) {
        if let url = urls[sender] { NSWorkspace.shared.open(url) }
    }

    @objc private func doneTapped() { window?.close() }
}
