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
    check(!BulkTransfer.cancelMessage(done: 3, total: 10).contains("Copied"), "no success wording")
    check(BulkTransfer.disconnectMessage(done: 2, total: 5) == "The phone was disconnected. 2 of 5 items were copied.", "disconnect text")
    check(BulkTransfer.isDisconnectError("adb: error: device offline"), "offline")
    check(BulkTransfer.isDisconnectError("error: device 'emulator-5570' not found"), "not found")
    check(BulkTransfer.isDisconnectError("adb: no devices/emulators found"), "no devices")
    check(!BulkTransfer.isDisconnectError("adb: error: remote secure_mkdirs failed: Permission denied"), "permission is not disconnect")
    check(BulkTransfer.isAutomationDenied("execution error: Not authorized to send Apple events to Finder. (-1743)"), "automation denied")
    check(!BulkTransfer.isAutomationDenied("syntax error"), "other osascript error")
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