import Foundation

struct Device: Equatable {
    let serial: String
    let model: String       // phone model name, e.g. "Pixel 7"; "Android phone" when unknown
    var isEmulator: Bool { serial.hasPrefix("emulator-") }
}

/// A device adb sees but cannot be mounted yet (unauthorized, offline, no permissions).
struct PendingDevice: Equatable {
    let serial: String
    let state: PhoneState
}

/// Polls `adb devices -l` on a timer and reports the attached devices.
/// A generation counter discards results from superseded polls, and a watchdog
/// kills adb calls that hang, so a wedged adb can never stall the device list.
final class DeviceMonitor {
    private(set) var devices: [Device] = []
    var onChange: (([Device]) -> Void)?
    /// Attached devices that are not ready (never offered for mounting).
    private(set) var pending: [PendingDevice] = []
    var onPendingChange: (() -> Void)?

    /// Phone state for the setup guide: ready wins, then the first pending one.
    var phoneState: PhoneState {
        if let d = devices.first { return .ready(model: d.model) }
        return pending.first?.state ?? .none
    }

    private var timer: Timer?
    private let lock = NSLock()
    private var generation = 0

    func start(interval: TimeInterval = 2.0) {
        poll()
        timer = Timer.scheduledTimer(withTimeInterval: interval, repeats: true) { [weak self] _ in
            self?.poll()
        }
    }

    func stop() { timer?.invalidate(); timer = nil }

    private func poll() {
        guard let adb = MountController.adbPath() else {
            update([]); updatePending([]); return
        }
        lock.lock()
        generation += 1
        let gen = generation
        lock.unlock()

        DispatchQueue.global(qos: .background).async { [weak self] in
            let p = Process()
            p.executableURL = URL(fileURLWithPath: adb)
            p.arguments = ["devices", "-l"]
            let pipe = Pipe()
            p.standardOutput = pipe
            p.standardError = FileHandle.nullDevice
            var out = ""
            do {
                try p.run()
                // Watchdog: kill a hung adb so the next timer tick can supersede it.
                let watchdog = DispatchWorkItem { if p.isRunning { p.terminate() } }
                DispatchQueue.global().asyncAfter(deadline: .now() + 8, execute: watchdog)
                p.waitUntilExit()
                watchdog.cancel()
                out = String(data: pipe.fileHandleForReading.readDataToEndOfFile(),
                             encoding: .utf8) ?? ""
            } catch {
                out = ""
            }
            // Ignore results from superseded polls (slow adb, next tick already ran).
            guard let self, self.isCurrent(gen) else { return }
            let parsed = DeviceMonitor.parse(out).map {
                Device(serial: $0.serial, model: self.modelName(adb: adb, serial: $0.serial))
            }
            let pend = DeviceMonitor.parsePending(out)
            DispatchQueue.main.async { self.update(parsed); self.updatePending(pend) }
        }
    }

    private var modelCache: [String: String] = [:]
    private var modelFailedAt: [String: Date] = [:]

    /// Model name from `getprop ro.product.model`, cached per serial. A failed
    /// lookup is retried after 20 s; until then the phone shows as "Android phone".
    private func modelName(adb: String, serial: String) -> String {
        lock.lock()
        if let m = modelCache[serial] { lock.unlock(); return m }
        if let t = modelFailedAt[serial], Date().timeIntervalSince(t) < 20 {
            lock.unlock(); return MenuText.fallbackModel
        }
        lock.unlock()
        let p = Process()
        p.executableURL = URL(fileURLWithPath: adb)
        p.arguments = ["-s", serial, "shell", "getprop", "ro.product.model"]
        let pipe = Pipe()
        p.standardOutput = pipe
        p.standardError = FileHandle.nullDevice
        var raw = ""
        do {
            try p.run()
            let watchdog = DispatchWorkItem { if p.isRunning { p.terminate() } }
            DispatchQueue.global().asyncAfter(deadline: .now() + 5, execute: watchdog)
            p.waitUntilExit()
            watchdog.cancel()
            raw = String(data: pipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
        } catch {}
        let name = MenuText.cleanModel(raw)
        lock.lock()
        if name == MenuText.fallbackModel { modelFailedAt[serial] = Date() }
        else { modelCache[serial] = name; modelFailedAt[serial] = nil }
        lock.unlock()
        return name
    }

    private func isCurrent(_ gen: Int) -> Bool {
        lock.lock(); defer { lock.unlock() }
        return generation == gen
    }

    private func update(_ new: [Device]) {
        guard new != devices else { return }
        devices = new
        onChange?(new)
    }

    private func updatePending(_ new: [PendingDevice]) {
        guard new != pending else { return }
        pending = new
        onPendingChange?()
    }

    /// Parse the non-ready lines (unauthorized / offline / no permissions).
    static func parsePending(_ output: String) -> [PendingDevice] {
        var result: [PendingDevice] = []
        for line in output.split(separator: "\n") {
            let cols = line.split(separator: " ", omittingEmptySubsequences: true)
            guard cols.count >= 2 else { continue }
            let state = (cols[1] == "no" && cols.count >= 3 && cols[2].hasPrefix("permissions"))
                ? "no permissions" : String(cols[1])
            if let ps = SetupCheck.phoneState(adbState: state) {
                result.append(PendingDevice(serial: String(cols[0]), state: ps))
            }
        }
        return result
    }

    /// Parse `adb devices -l` output into Device values (state == "device" only).
    static func parse(_ output: String) -> [Device] {
        var result: [Device] = []
        for line in output.split(separator: "\n") {
            let cols = line.split(separator: " ", omittingEmptySubsequences: true)
            guard cols.count >= 2, cols[1] == "device" else { continue }
            let serial = String(cols[0])
            // Placeholder name; the monitor replaces it with getprop ro.product.model.
            var model = MenuText.fallbackModel
            for col in cols where col.hasPrefix("model:") {
                model = MenuText.cleanModel(String(col.dropFirst("model:".count)).replacingOccurrences(of: "_", with: " "))
            }
            result.append(Device(serial: serial, model: model))
        }
        return result
    }
}