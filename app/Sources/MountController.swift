import Foundation
import AppKit

/// Locates adb and the bundled adbfs daemon, and manages the mount lifecycle.
final class MountController {
    enum State: Equatable {
        case unmounted
        case mounting(serial: String)
        case mounted(serial: String)
        case recovering(serial: String)   // silent reconnect pending
        case error(MountError)
    }

    private(set) var state: State = .unmounted
    private var daemon: Process?

    /// Where the device is mounted. Under the home dir so no root is needed.
    static let mountPoint = (NSHomeDirectory() as NSString).appendingPathComponent("DroidMount")

    var onStateChange: ((State) -> Void)?

    // MARK: - Tool resolution

    /// Resolve the adb binary path, preferring the Android SDK location.
    static func adbPath() -> String? {
        SetupCheck.findAdb()
    }

    /// Resolve the adbfs daemon: bundled in Resources, or the dev build under bin/.
    static func adbfsPath() -> String? {
        if let res = Bundle.main.resourcePath {
            let bundled = (res as NSString).appendingPathComponent("adbfs")
            if FileManager.default.isExecutableFile(atPath: bundled) { return bundled }
        }
        // Dev fallback: <repo>/bin/adbfs relative to the executable.
        let exec = Bundle.main.executablePath ?? ""
        let devGuess = (exec as NSString)
            .deletingLastPathComponent + "/../../../../bin/adbfs"
        if FileManager.default.isExecutableFile(atPath: devGuess) { return devGuess }
        return nil
    }

    // MARK: - Mount / unmount

    /// Serial queue for the blocking umount/diskutil calls (never on the main thread).
    private let queue = DispatchQueue(label: "droidmount.mount")
    private var epoch = 0            // bumped by unmount/abort so stale work gives up
    private var unmounting = false

    /// Re-adopt a mount that is already active (e.g. the app was relaunched while
    /// the drive was up).
    func adopt(serial: String) {
        guard daemon == nil, isMounted() else { return }
        setState(.mounted(serial: serial))
    }

    /// Serial the running adbfs daemon was started for (read from its environment).
    static func daemonSerial() -> String? {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/bin/ps")
        p.arguments = ["-axeww", "-o", "command="]
        let pipe = Pipe()
        p.standardOutput = pipe
        p.standardError = FileHandle.nullDevice
        do { try p.run() } catch { return nil }
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        let out = String(data: data, encoding: .utf8) ?? ""
        for line in out.split(separator: "\n") {
            if let s = RecoveryPolicy.serial(fromPsLine: String(line)) { return s }
        }
        return nil
    }

    /// Back to idle after a failure whose phone is gone (clears the stale warning).
    func reset() {
        switch state {
        case .error, .mounting, .recovering: setState(.unmounted)
        default: break
        }
    }

    /// A silent retry is pending for this phone.
    func markRecovering(serial: String) {
        setState(.recovering(serial: serial))
    }

    func mount(serial: String) {
        guard daemon == nil, !unmounting else { return }
        if case .mounting = state { return }
        // Missing tools fail at once with a plain sentence (no daemon launch, no retry).
        if !SetupCheck.fuseTInstalled() { setState(.error(.fuseTMissing)); return }
        guard let adb = MountController.adbPath() else { setState(.error(.adbMissing)); return }
        guard let adbfs = MountController.adbfsPath() else {
            NSLog("DroidMount: adbfs daemon not found")
            setState(.error(.daemonMissing)); return
        }

        try? FileManager.default.createDirectory(
            atPath: MountController.mountPoint, withIntermediateDirectories: true)
        setState(.mounting(serial: serial))
        epoch += 1
        let myEpoch = epoch
        // Clear a stale mount entry (orphaned daemon, previous run) off the main thread.
        queue.async { [weak self] in
            self?.umountBlocking()
            DispatchQueue.main.async {
                guard let self, self.epoch == myEpoch, self.daemon == nil else { return }
                self.launch(serial: serial, adb: adb, adbfs: adbfs, epoch: myEpoch)
            }
        }
    }

    private func launch(serial: String, adb: String, adbfs: String, epoch myEpoch: Int) {
        let platformTools = (adb as NSString).deletingLastPathComponent
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: adbfs)
        // -o rootdir=/sdcard: mount the phone's user storage as the volume root,
        // not the device root (which has tiny, mostly read-only partitions).
        proc.arguments = ["-f", "-o", "rootdir=/sdcard", MountController.mountPoint]
        var env = ProcessInfo.processInfo.environment
        env["ANDROID_SERIAL"] = serial                       // pin the device
        env["PATH"] = platformTools + ":" + (env["PATH"] ?? "/usr/bin:/bin")
        proc.environment = env

        // Log the daemon's stdout/stderr to ~/Library/Logs/DroidMount/daemon.log
        // (fresh per mount attempt: ground truth for mount failures).
        let logDir = (NSHomeDirectory() as NSString).appendingPathComponent("Library/Logs/DroidMount")
        try? FileManager.default.createDirectory(atPath: logDir, withIntermediateDirectories: true)
        let logPath = (logDir as NSString).appendingPathComponent("daemon.log")
        try? FileManager.default.removeItem(atPath: logPath)
        FileManager.default.createFile(atPath: logPath, contents: nil)
        if let log = try? FileHandle(forWritingTo: URL(fileURLWithPath: logPath)) {
            proc.standardOutput = log
            proc.standardError = log
        } else {
            proc.standardOutput = FileHandle.nullDevice
            proc.standardError = FileHandle.nullDevice
        }

        proc.terminationHandler = { [weak self, weak proc] _ in
            DispatchQueue.main.async {
                // Only a daemon we still own counts; one we stopped ourselves is ignored.
                guard let self, let proc, self.daemon === proc else { return }
                self.daemon = nil
                NSLog("DroidMount: daemon exited (status %d)", proc.terminationStatus)
                switch self.state {
                case .mounted, .mounting:
                    self.setState(.error(.daemonExited))
                    self.queue.async { self.umountBlocking() }   // drop the stale mount entry
                default: break
                }
            }
        }

        do {
            try proc.run()
            daemon = proc
        } catch {
            NSLog("DroidMount: launch failed: %@", error.localizedDescription)
            setState(.error(.launchFailed))
            return
        }

        // Confirm the mount actually came up.
        confirmMount(serial: serial, attempt: 0, epoch: myEpoch)
    }

    private func confirmMount(serial: String, attempt: Int, epoch myEpoch: Int) {
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self] in
            guard let self = self, self.epoch == myEpoch, self.daemon != nil else { return }
            if self.isMounted() {
                self.setState(.mounted(serial: serial))
            } else if attempt < 12 {
                self.confirmMount(serial: serial, attempt: attempt + 1, epoch: myEpoch)
            } else {
                // Kill the stuck daemon so a retry can relaunch it.
                NSLog("DroidMount: mount timed out")
                let d = self.daemon
                self.daemon = nil
                d?.terminate()
                self.queue.async { self.umountBlocking() }
                self.setState(.error(.timeout))
            }
        }
    }

    /// Is our mountpoint currently an active mount?
    func isMounted() -> Bool {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/sbin/mount")
        let pipe = Pipe()
        p.standardOutput = pipe
        try? p.run()
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        let out = String(data: data, encoding: .utf8) ?? ""
        // FUSE-T mounts show as: fuse-t:/DroidMount on /Users/.../DroidMount (nfs,...)
        return out.contains(" \(MountController.mountPoint) ")
    }

    /// Blocking umount (+ forced diskutil fallback). Call off the main thread, or at quit.
    private func umountBlocking() {
        guard isMounted() else { return }
        let umount = Process()
        umount.executableURL = URL(fileURLWithPath: "/sbin/umount")
        umount.arguments = [MountController.mountPoint]
        try? umount.run()
        umount.waitUntilExit()
        if umount.terminationStatus != 0 {
            let force = Process()
            force.executableURL = URL(fileURLWithPath: "/usr/sbin/diskutil")
            force.arguments = ["unmount", "force", MountController.mountPoint]
            try? force.run()
            force.waitUntilExit()
        }
    }

    /// Unmount without blocking the main thread. `then` runs on main when done.
    func unmount(then: (() -> Void)? = nil) {
        guard !unmounting else { return }
        unmounting = true
        epoch += 1
        let d = daemon
        daemon = nil
        queue.async { [weak self] in
            self?.umountBlocking()
            DispatchQueue.main.async {
                d?.terminate()
                self?.unmounting = false
                self?.setState(.unmounted)
                then?()
            }
        }
    }

    /// Blocking variant for app quit only.
    func unmountSync() {
        epoch += 1
        queue.sync { umountBlocking() }
        daemon?.terminate()
        daemon = nil
        state = .unmounted
    }

    func revealInFinder() {
        NSWorkspace.shared.selectFile(nil, inFileViewerRootedAtPath: MountController.mountPoint)
    }

    private func setState(_ s: State) {
        state = s
        DispatchQueue.main.async { [weak self] in self?.onStateChange?(s) }
    }
}
