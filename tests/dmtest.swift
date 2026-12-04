// CLI harness that exercises the real BulkTransfer engine (same source files as
// the app) without the menu-bar UI. Usage:
//   dmtest <serial> <phoneToMac|macToPhone> <destDir> <src>...
// Prints cumulative progress as it arrives and exits 0 on success.
import Foundation

let args = CommandLine.arguments

// Pure-logic self test (no device): `dmtest --selftest`.
if args.count == 2 && args[1] == "--selftest" {
    var bad = 0
    func check(_ ok: Bool, _ what: String) { if !ok { bad += 1; print("FAIL: \(what)") } }
    check(BulkTransfer.cancelMessage(done: 3, total: 10) == "Copy cancelled \u{2014} 3 of 10 items were copied.", "cancel text")
    check(BulkTransfer.cancelMessage(done: 0, total: 1) == "Copy cancelled \u{2014} 0 of 1 item was copied.", "cancel singular")
    check(BulkTransfer.cancelMessage(done: 1, total: 2, leftover: ["DCIM"]).contains("DCIM"), "cancel names folder")
    check(!BulkTransfer.PartialCleanup.shouldRemove(existedBefore: true), "never remove a pre-existing target")
    check(BulkTransfer.PartialCleanup.shouldRemove(existedBefore: false), "remove a target adb created")
    check(BulkTransfer.cancelMessage(done: 1, total: 2, leftover: ["a.txt"]).contains("incomplete or unchanged"), "cancel lists leftovers")
    check(!BulkTransfer.cancelMessage(done: 3, total: 10).contains("Copied"), "no success wording")
    check(BulkTransfer.disconnectMessage(done: 2, total: 5) == "The phone was disconnected. 2 of 5 items were copied.", "disconnect text")
    check(BulkTransfer.isDisconnectError("adb: error: device offline"), "offline")
    check(BulkTransfer.isDisconnectError("error: device 'emulator-5570' not found"), "not found")
    check(BulkTransfer.isDisconnectError("adb: no devices/emulators found"), "no devices")
    check(!BulkTransfer.isDisconnectError("adb: error: remote secure_mkdirs failed: Permission denied"), "permission is not disconnect")
    check(BulkTransfer.isAutomationDenied("execution error: Not authorized to send Apple events to Finder. (-1743)"), "automation denied")
    check(!BulkTransfer.isAutomationDenied("syntax error"), "other osascript error")
    // DM-4: icon states and plain wording.
    let a = Device(serial: "SER111", model: "Galaxy S25")
    let b = Device(serial: "SER222", model: "Galaxy S25")
    let c = Device(serial: "SER333", model: "Pixel 8")
    let pend = [PendingDevice(serial: "SER444", state: .unauthorized)]
    func icon(_ tp: String? = nil, m: MountController.State = .unmounted, d: [Device] = [],
              p: [PendingDevice] = [], copying: Bool = false) -> IconState {
        MenuText.iconState(toolProblem: tp, mount: m, devices: d, pending: p, copying: copying)
    }
    func head(_ tp: String? = nil, m: MountController.State = .unmounted, d: [Device] = [],
              p: [PendingDevice] = [], copying: Bool = false) -> String {
        MenuText.header(toolProblem: tp, mount: m, devices: d, pending: p, copying: copying)
    }
    check(icon() == .noPhone, "icon no phone")
    check(icon(d: [a]) == .ready, "icon ready")
    check(icon(m: .mounted(serial: "SER111"), d: [a]) == .mounted, "icon mounted")
    check(icon(m: .mounting(serial: "SER111"), d: [a]) == .busy, "icon mounting is busy")
    check(icon(d: [a], copying: true) == .busy, "icon copying is busy")
    check(icon(m: .error(.daemonExited), d: [a]) == .problem, "icon error")
    check(icon(SetupCheck.fuseSentence) == .problem, "icon tool problem")
    check(icon(p: pend) == .problem, "icon unauthorized phone")
    check(Set([IconState.noPhone, .ready, .mounted, .busy, .problem].map(\.symbol)).count == 5, "five distinct symbols")
    check(head(m: .mounted(serial: "SER111"), d: [a]) == "Galaxy S25 is ready in Finder", "mounted header")
    check(head(d: [a, c]) == "2 phones connected", "several header")
    check(head(m: .error(.daemonExited), d: [a]) == "\u{26A0} " + MountError.daemonExited.sentence, "error is plain")
    check(head(m: .error(.fuseTMissing), d: [a]) == "\u{26A0} " + SetupCheck.fuseSentence, "tool sentence kept")
    check(MountError.timeout.sentence != MountError.daemonExited.sentence, "cause named in sentence")
    check(head(m: .recovering(serial: "SER111"), d: [a]) == "Reconnecting Galaxy S25\u{2026}", "recovering header")
    check(icon(m: .recovering(serial: "SER111"), d: [a]) == .busy, "recovering icon is busy")
    // DM-5: recovery policy, adopt choice.
    let dev = true
    check(RecoveryPolicy.decide(error: .daemonExited, failures: 1, deviceConnected: dev) == .retry(after: 1), "crash retries at once")
    check(RecoveryPolicy.decide(error: .timeout, failures: 5, deviceConnected: dev) == .retry(after: 5), "fifth retry")
    check(RecoveryPolicy.decide(error: .timeout, failures: 6, deviceConnected: dev) == .giveUp, "gives up after budget")
    check(RecoveryPolicy.delays.reduce(0, +) <= 15, "retry budget within 15 s")
    check(RecoveryPolicy.decide(error: .fuseTMissing, failures: 1, deviceConnected: dev) == .ignore, "FUSE-T missing: no retry")
    check(RecoveryPolicy.decide(error: .adbMissing, failures: 1, deviceConnected: dev) == .ignore, "adb missing: no retry")
    check(RecoveryPolicy.decide(error: .daemonExited, failures: 2, deviceConnected: false) == .abandon, "unplugged: abandon")
    check(RecoveryPolicy.decide(error: .deviceGone, failures: 1, deviceConnected: dev) == .abandon, "device gone: abandon")
    check(RecoveryPolicy.decide(error: .daemonMissing, failures: 1, deviceConnected: dev) == .giveUp, "no daemon: no retry")
    check(RecoveryPolicy.serial(fromPsLine: "/x/adbfs -f -o rootdir=/sdcard /m PATH=/a:/b ANDROID_SERIAL=emulator-5570 HOME=/h") == "emulator-5570", "ps serial")
    check(RecoveryPolicy.serial(fromPsLine: "/bin/zsh ANDROID_SERIAL=zzz") == nil, "ps ignores non-adbfs")
    check(RecoveryPolicy.adoptSerial(fromDaemon: "B", saved: "A", connected: ["A", "B"]) == "B", "adopt the mounted phone")
    check(RecoveryPolicy.adoptSerial(fromDaemon: nil, saved: "B", connected: ["A", "B"]) == "B", "adopt saved phone")
    check(RecoveryPolicy.adoptSerial(fromDaemon: "Z", saved: nil, connected: ["A"]) == "A", "adopt the only phone")
    check(RecoveryPolicy.adoptSerial(fromDaemon: nil, saved: nil, connected: ["A", "B"]) == nil, "ambiguous: no adopt")
    check(MenuText.mountFailed("X", .fuseTMissing) == SetupCheck.fuseSentence, "tool failure text")
    let texts = [head(m: .mounted(serial: "SER111"), d: [a]), head(d: [a, c]), head(p: pend), head(m: .error(.launchFailed), d: [a]),
                 MenuText.readyInFinder("Galaxy S25"), MenuText.unplugged("Galaxy S25"), MenuText.mountFailed("Galaxy S25", .timeout), MenuText.transferFailed]
    check(texts.allSatisfy { !$0.contains("SER") && !$0.contains("emulator-") && !$0.contains("~/DroidMount") && !$0.contains("read/write") }, "no serials or jargon")
    check(MenuText.names([a, b, c])["SER111"] == "Galaxy S25" && MenuText.names([a, b, c])["SER222"] == "Galaxy S25 (2)", "duplicate models told apart")
    check(MenuText.cleanModel("  \n") == "Android phone" && MenuText.cleanModel(nil) == "Android phone", "model fallback")
    check(MenuText.cleanModel("Galaxy S25\n") == "Galaxy S25", "model trimmed")
    check(DeviceMonitor.parse("List of devices attached\nSER111 device usb:1 model:SM_S931B\n").first?.serial == "SER111", "parse serial")
    check(DeviceMonitor.parse("SER111 device usb:1\n").first?.model == "Android phone", "parse fallback")
    // DM-11: adb resolver (system first, then bundled).
    let present: Set<String> = ["/opt/homebrew/bin/adb", "/app/Resources/adb"]
    let ex: (String) -> Bool = { present.contains($0) }
    check(SetupCheck.resolveAdb(system: ["/x/adb", "/opt/homebrew/bin/adb"], bundled: "/app/Resources/adb", isExecutable: ex) == "/opt/homebrew/bin/adb", "system adb preferred")
    check(SetupCheck.resolveAdb(system: ["/x/adb"], bundled: "/app/Resources/adb", isExecutable: ex) == "/app/Resources/adb", "bundled adb fallback")
    check(SetupCheck.resolveAdb(system: ["/x/adb"], bundled: "/y/adb", isExecutable: ex) == nil, "none found")
    check(SetupCheck.resolveAdb(system: [], bundled: nil, isExecutable: ex) == nil, "no bundled")
    check(UpdateChecker.isNewer("v1.2.0", than: "1.1.1") && UpdateChecker.isNewer("1.10.0", than: "1.9.9"), "newer detected")
    check(!UpdateChecker.isNewer("1.1.1", than: "1.1.1") && !UpdateChecker.isNewer("v1.1", than: "1.1.1") && !UpdateChecker.isNewer("1.0.9", than: "1.1.1"), "same or older is not newer")
    check(UpdateChecker.isNewer("2", than: "1.9.9") && !UpdateChecker.isNewer("junk", than: "1.0.0") && !UpdateChecker.isNewer("1.0.0", than: "junk"), "short and bad versions")
    check(UpdateChecker.parse("v1.2.3-beta") == [1, 2, 3], "suffix ignored")
    check(UpdateChecker.evaluate(json: Data("{\"tag_name\":\"v9.0.0\",\"html_url\":\"https://x.test/r\"}".utf8), current: "1.1.1") == .newer(version: "9.0.0", page: URL(string: "https://x.test/r")!), "release json newer")
    check(UpdateChecker.evaluate(json: Data("{\"tag_name\":\"v1.1.1\"}".utf8), current: "1.1.1") == .upToDate, "release json same")
    check(UpdateChecker.evaluate(json: Data("{}".utf8), current: "1.1.1") == .failed && UpdateChecker.evaluate(json: Data("x".utf8), current: "1.1.1") == .failed, "release json bad")
    // PrefsMigration: old values copy over; values already in the new domain win; unknown keys stay out.
    let mig = PrefsMigration.valuesToCopy(
        old: ["autoMount": false, "setupCompleted": true, "lastMountedSerial": "A1", "other": 1],
        new: ["lastMountedSerial": "B2"])
    check(mig["autoMount"] as? Bool == false && mig["setupCompleted"] as? Bool == true, "migration copies old values")
    check(mig["lastMountedSerial"] == nil && mig["other"] == nil && mig.count == 2, "migration keeps new values, skips unknown keys")
    check(PrefsMigration.valuesToCopy(old: [:], new: [:]).isEmpty, "migration with no old settings")
    print(bad == 0 ? "selftest OK" : "selftest FAILED")
    exit(bad == 0 ? 0 : 1)
}

guard args.count >= 5 else {
    FileHandle.standardError.write("usage: dmtest <serial> <phoneToMac|macToPhone> <destDir> <src...>\n".data(using: .utf8)!)
    exit(2)
}
let serial = args[1]
let direction: BulkTransfer.Direction = args[2] == "phoneToMac" ? .phoneToMac : .macToPhone
let dest = args[3]
let items = Array(args[4...])

guard let bt = BulkTransfer(serial: serial) else {
    FileHandle.standardError.write("adb not found\n".data(using: .utf8)!)
    exit(3)
}

var lastBytes: Int64 = 0
let start = Date()
bt.run(direction: direction, items: items, destination: dest,
       progress: { done, total, label, bytes, totalBytes in
           // Only print when something changed, to keep output readable.
           guard bytes != lastBytes || label.hasPrefix("Finishing"), bytes != 0 || done > 0 else { return }
           lastBytes = bytes
           let pct = (totalBytes ?? 0) > 0 ? Int(Double(bytes) / Double(totalBytes!) * 100) : -1
           let ts = Date().timeIntervalSince(start)
           print(String(format: "t=%4.1fs done=%d/%d bytes=%lld/%lld pct=%d%%  %@",
                        ts, done, total, bytes, totalBytes ?? 0, pct, label))
       },
       completion: { outcome in
           let secs = Date().timeIntervalSince(start)
           switch outcome {
           case .success:
               print("OK in \(secs)s")
               exit(0)
           case .cancelled(let d, let t, let left):
               print(BulkTransfer.cancelMessage(done: d, total: t, leftover: left)); exit(1)
           case .disconnected(let d, let t):
               print(BulkTransfer.disconnectMessage(done: d, total: t)); exit(1)
           case .failed(let err):
               print("FAILED after \(secs)s: \(err)")
               exit(1)
           }
       })
RunLoop.main.run()