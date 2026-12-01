import AppKit

/// Fast bulk copy that bypasses the FUSE mount entirely, driving `adb pull`/`push`
/// directly. Auto-detects direction from the current Finder selection: paths inside
/// the mounted volume are phone files (→ pull to Mac); everything else is local Mac
/// files (→ push to phone).
///
/// Items are grouped into batches (≤ `batchSize`) so one `adb` call copies many files
/// at once, and up to `maxConcurrent` batches run in parallel. Progress comes from
/// adb's own per-file stderr lines (`<path>: 1 file pulled/pushed, ...`), which
/// arrive as each file completes — no extra adb calls and no polling sleep.
final class BulkTransfer {
    enum Direction { case phoneToMac, macToPhone }

    enum SelectionResult {
        case empty
        case mixed                  // selection straddles the mount boundary
        case phone([String])        // device-absolute paths (e.g. /sdcard/DCIM/x.jpg)
        case mac([String])          // local POSIX paths
    }

    /// Files copied per `adb` invocation. Big enough to amortize the process
    /// spawn, small enough to keep argv and error granularity reasonable.
    static let batchSize = 16

    /// Batches (adb calls) allowed in flight at once. Each opens its own
    /// connection to the device; running several at once overlaps per-call
    /// setup with transfer and keeps the link busy. Bandwidth-bound single
    /// huge files see no change; many-file jobs see the biggest win.
    static let maxConcurrent = 4

    /// How a job ended. Counts are top-level items (files or folders).
    enum Outcome: Equatable {
        case success
        case cancelled(done: Int, total: Int, leftover: [String])
        case disconnected(done: Int, total: Int)
        case failed(String)
    }

    struct BatchResult {
        var ok = false
        var error: String? = nil
        var bytes: Int64 = 0
        var filesDone = 0
        var leftover: [String] = []     // partial folders we could not safely remove
    }

    /// Cleanup rule for an interrupted batch. Pure, so dmtest can check it.
    /// Only a target adb created itself may be deleted; anything that existed
    /// before the batch started is the user's data and is never removed.
    enum PartialCleanup {
        static func shouldRemove(existedBefore: Bool) -> Bool { !existedBefore }
    }

    // MARK: - Plain-language messages (pure, unit-testable)

    private static func items(_ n: Int) -> String { n == 1 ? "1 item" : "\(n) items" }

    static func cancelMessage(done: Int, total: Int, leftover: [String] = []) -> String {
        var m = "Copy cancelled \u{2014} \(done) of \(total) \(total == 1 ? "item was" : "items were") copied."
        if !leftover.isEmpty {
            m += " These may be incomplete or unchanged: \(leftover.joined(separator: ", "))."
        }
        return m
    }

    static func disconnectMessage(done: Int, total: Int) -> String {
        "The phone was disconnected. \(done) of \(total) \(total == 1 ? "item was" : "items were") copied."
    }

    /// True when adb's error text means the device went away (cable pulled, USB reset).
    static func isDisconnectError(_ text: String) -> Bool {
        let t = text.lowercased()
        return ["device offline", "no devices/emulators found", "device not found",
                "no devices found", "protocol fault", "connection reset",
                "error: closed", "device disconnected"].contains { t.contains($0) }
            || (t.contains("device '") && t.contains("not found"))
    }

    /// True when osascript was refused permission to control Finder (error -1743).
    static func isAutomationDenied(_ text: String) -> Bool {
        let t = text.lowercased()
        return t.contains("-1743") || t.contains("not authorized")
    }

    static let automationSettingsURL =
        "x-apple.systempreferences:com.apple.preference.security?Privacy_Automation"
    static let automationDeniedMessage =
        "DroidMount is not allowed to read your Finder selection. Open System Settings > Privacy & Security > Automation and turn on Finder under DroidMount, then try again."

    struct Item {
        let path: String            // source path (device-absolute or local POSIX)
        let totalBytes: Int64?      // known size in bytes, or nil if unknown
    }

    let adb: String
    let serial: String
    let mountPoint: String

    private let lock = NSLock()
    private var activeProcesses: [Process] = []
    private(set) var cancelled = false

    init?(serial: String) {
        guard let adb = MountController.adbPath() else { return nil }
        self.adb = adb
        self.serial = serial
        self.mountPoint = MountController.mountPoint
    }

    // MARK: - Finder selection

    /// Current Finder selection as POSIX paths (empty if none / Finder not scriptable).
    static func finderSelection() -> (paths: [String], denied: Bool) {
        let script = """
        set AppleScript's text item delimiters to linefeed
        tell application "Finder"
            set out to {}
            repeat with i in (get selection)
                set end of out to POSIX path of (i as alias)
            end repeat
            return out as text
        end tell
        """
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
        p.arguments = ["-e", script]
        let pipe = Pipe()
        p.standardOutput = pipe
        let errPipe = Pipe()
        p.standardError = errPipe
        do { try p.run() } catch { return ([], false) }
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        let errData = errPipe.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        let out = String(data: data, encoding: .utf8) ?? ""
        let errText = String(data: errData, encoding: .utf8) ?? ""
        let paths = out.split(separator: "\n").map(String.init).filter { !$0.isEmpty }
        return (paths, paths.isEmpty && p.terminationStatus != 0 && isAutomationDenied(errText))
    }

    /// Classify the selection relative to the mount boundary.
    func classify(_ paths: [String]) -> SelectionResult {
        guard !paths.isEmpty else { return .empty }
        let prefix = mountPoint.hasSuffix("/") ? mountPoint : mountPoint + "/"
        let onPhone = paths.filter { $0 == mountPoint || $0.hasPrefix(prefix) }
        let onMac = paths.filter { !($0 == mountPoint || $0.hasPrefix(prefix)) }
        if !onPhone.isEmpty && !onMac.isEmpty { return .mixed }
        if !onPhone.isEmpty {
            // Map mount path -> device-absolute path by stripping the mountpoint.
            let devicePaths = onPhone.map { mp -> String in
                var rel = String(mp.dropFirst(mountPoint.count))
                if !rel.hasPrefix("/") { rel = "/" + rel }
                return rel
            }
            return .phone(devicePaths)
        }
        return .mac(onMac)
    }

    // MARK: - Transfer

    /// Run a transfer. `progress` receives CUMULATIVE counts: `bytes` is everything
    /// copied so far (finished batches plus in-flight partials) against the grand
    /// `totalBytes`, so the bar fills monotonically across the whole job.
    /// `done`/`total` count items (batches complete out of order under
    /// parallelism, so `done` jumps in batch-sized steps).
    func run(direction: Direction,
             items: [String],
             destination: String,
             progress: @escaping (Int, Int, String, Int64, Int64?) -> Void,
             completion: @escaping (Outcome) -> Void) {
        DispatchQueue.global(qos: .userInitiated).async {
            guard !self.cancelled else { completion(.cancelled(done: 0, total: items.count, leftover: [])); return }

            // Pre-compute byte totals (one adb call for phone files, local stat for
            // Mac files) so the progress bar knows the grand total up front.
            let sizes: [Int64?]
            if direction == .phoneToMac {
                sizes = self.remoteSizes(items)
            } else {
                sizes = items.map { self.localSize($0) }
            }
            let items = zip(items, sizes).map { Item(path: $0.0, totalBytes: $0.1) }
            let total = items.count
            let grandTotal = items.reduce(Int64(0)) { $0 + ($1.totalBytes ?? 0) }
            progress(0, total, "", 0, grandTotal > 0 ? grandTotal : nil)

            // Multi-source `adb push` requires the destination dir to already exist
            // (single-source push would create it). Make sure it does.
            if direction == .macToPhone,
               let dirErr = self.ensureRemoteDir(destination) {
                completion(.failed("Can't copy to \(destination) on the phone: \(dirErr)"))
                return
            }
            // `adb pull` also wants an existing destination directory on the Mac.
            if direction == .phoneToMac {
                var isDir: ObjCBool = false
                if !FileManager.default.fileExists(atPath: destination, isDirectory: &isDir)
                    || !isDir.boolValue {
                    do {
                        try FileManager.default.createDirectory(
                            atPath: destination, withIntermediateDirectories: true)
                    } catch {
                        completion(.failed("Can't create destination \(destination): \(error.localizedDescription)"))
                        return
                    }
                }
            }

            let batches = Self.chunk(items, size: Self.batchSize)

            // Shared job state; all fields read/written under self.lock.
            var next = 0                  // next batch index to start
            var inFlight = 0              // started, not yet finished
            var doneItems = 0
            var completedBytes: Int64 = 0
            var inflightBytes: Int64 = 0  // partial bytes of running batches
            var firstError: String? = nil
            var leftover: [String] = []
            var lastEmit = Date.distantPast
            var lastLabel = ""
            var finished = false

            func emit(_ force: Bool) {
                self.lock.lock()
                if finished { self.lock.unlock(); return }
                let bytes = completedBytes + inflightBytes
                let now = Date()
                if !force, now.timeIntervalSince(lastEmit) < 0.25 {
                    self.lock.unlock(); return
                }
                lastEmit = now
                let (label, done) = (lastLabel, doneItems)
                self.lock.unlock()
                progress(done, total, label, bytes, grandTotal > 0 ? grandTotal : nil)
            }

            let group = DispatchGroup()
            for _ in 0..<min(Self.maxConcurrent, max(batches.count, 1)) {
                group.enter()
                DispatchQueue.global(qos: .userInitiated).async {
                    while true {
                        // Claim the next batch (or observe that nothing is left).
                        let idx: Int
                        self.lock.lock()
                        if self.cancelled || firstError != nil {
                            idx = -1                       // stop starting new work
                        } else if next < batches.count {
                            idx = next; next += 1
                            lastLabel = self.batchLabel(for: batches[idx])
                        } else {
                            idx = -1
                        }
                        self.lock.unlock()

                        if idx < 0 {
                            self.lock.lock()
                            let drained = inFlight == 0
                            self.lock.unlock()
                            if drained { break }
                            Thread.sleep(forTimeInterval: 0.05)
                            continue
                        }

                        self.lock.lock()
                        inFlight += 1
                        self.lock.unlock()

                        var lastPolled: Int64 = 0
                        let pollLock = NSLock()   // poll() may come from two threads
                        let result = self.runBatch(
                            direction, batches[idx], destination: destination) { bytes in
                            pollLock.lock()
                            let delta = bytes - lastPolled
                            lastPolled = bytes
                            pollLock.unlock()
                            if delta != 0 {
                                self.lock.lock()
                                inflightBytes += delta
                                self.lock.unlock()
                                emit(false)
                            }
                        }

                        self.lock.lock()
                        inFlight -= 1
                        inflightBytes -= lastPolled
                        if result.ok {
                            completedBytes += result.bytes
                            doneItems += batches[idx].count
                        } else {
                            doneItems += result.filesDone   // files finished before the stop
                            leftover += result.leftover
                        }
                        if !result.ok, let error = result.error, firstError == nil { firstError = error }
                        self.lock.unlock()
                        emit(true)
                    }
                    group.leave()
                }
            }
            group.wait()

            self.lock.lock()
            finished = true
            let finalBytes = completedBytes + inflightBytes
            let error = firstError
            let (doneCount, left) = (doneItems, leftover)
            self.lock.unlock()

            if doneCount >= total && error == nil {
                progress(total, total, "", finalBytes, grandTotal > 0 ? grandTotal : nil)
                completion(.success)          // cancel came too late to matter
            } else if self.cancelled {
                progress(doneCount, total, "", finalBytes, grandTotal > 0 ? grandTotal : nil)
                completion(.cancelled(done: doneCount, total: total, leftover: left))
            } else if let error {
                NSLog("DroidMount transfer error: %@", error)   // raw adb text goes to the log only
                if Self.isDisconnectError(error) {
                    completion(.disconnected(done: doneCount, total: total))
                } else {
                    completion(.failed(error))
                }
            } else {
                progress(total, total, "", finalBytes, grandTotal > 0 ? grandTotal : nil)
                completion(.success)
            }
        }
    }

    private func batchLabel(for batch: [Item]) -> String {
        let first = (batch[0].path as NSString).lastPathComponent
        return batch.count == 1 ? first : "\(batch.count) items (first: \(first))"
    }

    /// Copy one batch with a single `adb` call. Progress derives from adb's
    /// per-file stderr lines (each `<source>: 1 file pulled/pushed, ...` marks
    /// that file done) plus a periodic partial measurement (local file sizes
    /// for pulls — free; one remote stat call per second for pushes).
    /// Returns (ok, errorMessage, bytesCopied). A cancelled transfer returns
    /// (false, nil, 0).
    private func runBatch(_ direction: Direction, _ batch: [Item], destination: String,
                          poll: @escaping (Int64) -> Void) -> BatchResult {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: self.adb)
        let names = batch.map { ($0.path as NSString).lastPathComponent }
        let targets = names.map { (destination as NSString).appendingPathComponent($0) }
        switch direction {
        case .phoneToMac:
            // adb -s <serial> pull -a src1 src2 ... dest/
            p.arguments = ["-s", self.serial, "pull", "-a"] + batch.map(\.path) + [destination + "/"]
        case .macToPhone:
            // adb -s <serial> push src1 src2 ... dest
            // NOTE: no trailing slash — with an existing dest dir, a bare dest makes
            // directory sources land under their own names (Finder semantics). A
            // trailing slash would merge a directory's CONTENTS into dest instead.
            p.arguments = ["-s", self.serial, "push"] + batch.map(\.path) + [destination]
        }
        // Record which destinations already exist, before adb touches anything.
        let existedBefore: [Bool]
        switch direction {
        case .phoneToMac:
            existedBefore = targets.map { FileManager.default.fileExists(atPath: $0) }
        case .macToPhone:
            existedBefore = self.remoteExists(targets)
        }
        let err = Pipe()
        p.standardOutput = FileHandle.nullDevice
        p.standardError = err
        let errorLock = NSLock()
        var errorData = Data()
        let done = DispatchGroup()

        // Incremental stderr reader: accumulates the full output (for error
        // messages) and parses per-file completion lines as they arrive.
        let progressLock = NSLock()
        var lineBuffer = Data()
        var eventBytes: Int64 = 0
        var completedSources = Set<String>()
        let sizeBySource = Dictionary(uniqueKeysWithValues:
            batch.map { ($0.path, $0.totalBytes ?? 0) })

        done.enter()
        DispatchQueue.global(qos: .utility).async {
            let handle = err.fileHandleForReading
            while true {
                let chunk = handle.availableData
                if chunk.isEmpty { break }   // EOF
                errorLock.lock()
                errorData.append(chunk)
                errorLock.unlock()

                progressLock.lock()
                lineBuffer.append(chunk)
                var lines: [String] = []
                while let nl = lineBuffer.firstIndex(of: 0x0A) {
                    let lineData = lineBuffer.subdata(in: lineBuffer.startIndex..<nl)
                    lineBuffer.removeSubrange(lineBuffer.startIndex...nl)
                    if let s = String(data: lineData, encoding: .utf8) {
                        lines.append(s)
                    }
                }
                var gained: Int64 = 0
                for line in lines {
                    for source in batch.map(\.path) where !completedSources.contains(source) {
                        if line.hasPrefix(source + ": "),
                           line.contains("1 file ") || line.contains("file ") {
                            completedSources.insert(source)
                            gained += sizeBySource[source] ?? 0
                            break
                        }
                    }
                }
                if gained != 0 { eventBytes += gained }
                let totalBytes = eventBytes
                progressLock.unlock()

                if gained != 0 { poll(totalBytes) }
            }
            done.leave()
        }

        do { try p.run() } catch {
            err.fileHandleForReading.closeFile()
            return BatchResult(error: "Failed to launch adb: \(error.localizedDescription)")
        }
        lock.lock()
        activeProcesses.append(p)
        lock.unlock()
        defer {
            lock.lock()
            activeProcesses.removeAll { $0 === p }
            lock.unlock()
        }

        // Wait for exit on a fine-grained loop (0.1 s), measuring partial
        // progress at a slower cadence so the work is worth doing.
        let measureInterval: TimeInterval = (direction == .macToPhone) ? 1.0 : 0.5
        var lastMeasure = Date()
        while p.isRunning {
            Thread.sleep(forTimeInterval: 0.1)
            if self.cancelled {
                p.terminate()
                let deadline = Date().addingTimeInterval(3)
                while p.isRunning && Date() < deadline { Thread.sleep(forTimeInterval: 0.1) }
                // adb ignored SIGTERM: force it so the window cannot hang on "Cancelling".
                if p.isRunning { kill(p.processIdentifier, SIGKILL) }
                break
            }
            guard Date().timeIntervalSince(lastMeasure) >= measureInterval else { continue }
            lastMeasure = Date()

            var partial: Int64 = 0
            switch direction {
            case .phoneToMac:
                // adb pull writes the local target incrementally — measure locally.
                partial = zip(batch, targets).reduce(Int64(0)) { acc, pair in
                    let measured = self.localSize(pair.1) ?? 0
                    return acc + min(measured, pair.0.totalBytes ?? measured)
                }
            case .macToPhone:
                // Measure on the phone — one adb call sizes the whole batch.
                let sizes = self.remoteSizes(targets)
                partial = zip(batch, sizes).reduce(Int64(0)) { acc, pair in
                    let measured = pair.1 ?? 0
                    return acc + min(measured, pair.0.totalBytes ?? measured)
                }
            }
            progressLock.lock()
            let events = eventBytes
            progressLock.unlock()
            poll(max(events, partial))
        }
        p.waitUntilExit()
        done.wait()

        progressLock.lock()
        let finished = completedSources
        progressLock.unlock()
        var result = BatchResult(filesDone: finished.count)

        if self.cancelled || p.terminationStatus != 0 {
            // The first item adb had not finished is the one that was in flight:
            // remove its partial file; name it instead if it is a folder.
            if let stuckIdx = batch.firstIndex(where: { !finished.contains($0.path) }) {
                result.leftover = removePartial(direction, batch[stuckIdx], destination: destination,
                                                existedBefore: existedBefore[stuckIdx])
            }
        }
        if self.cancelled { return result }
        if p.terminationStatus != 0 {
            errorLock.lock()
            let msg = String(data: errorData, encoding: .utf8) ?? ""
            errorLock.unlock()
            let first = names.first ?? "?"
            result.error = "adb failed in a \(batch.count)-item batch (first: \(first)): " +
                msg.trimmingCharacters(in: .whitespacesAndNewlines)
            if !result.leftover.isEmpty {
                result.error! += " These may be incomplete or unchanged: \(result.leftover.joined(separator: ", "))."
            }
            return result
        }
        // Trust the pre-computed sizes as the final count (bar clamps at max anyway).
        let finalBytes = batch.reduce(Int64(0)) { $0 + ($1.totalBytes ?? 0) }
        result.ok = true
        result.bytes = finalBytes
        return result
    }

    /// Delete the half-copied target of an interrupted item, but only when it did
    /// not exist before the batch. Returns names left in place: folders (merged
    /// into an existing tree) and files that pre-dated the batch (may be
    /// incomplete or unchanged).
    private func removePartial(_ direction: Direction, _ item: Item, destination: String,
                               existedBefore: Bool) -> [String] {
        let name = (item.path as NSString).lastPathComponent
        let target = (destination as NSString).appendingPathComponent(name)
        var isDir: ObjCBool = false
        switch direction {
        case .phoneToMac:
            guard FileManager.default.fileExists(atPath: target, isDirectory: &isDir) else { return [] }
            if isDir.boolValue || !PartialCleanup.shouldRemove(existedBefore: existedBefore) { return [name] }
            try? FileManager.default.removeItem(atPath: target)
        case .macToPhone:
            if FileManager.default.fileExists(atPath: item.path, isDirectory: &isDir), isDir.boolValue {
                return [name]
            }
            if !PartialCleanup.shouldRemove(existedBefore: existedBefore) { return [name] }
            _ = runShell("rm -f \(shellQuote(target))")
        }
        return []
    }

    func cancel() {
        lock.lock()
        cancelled = true
        let procs = activeProcesses
        lock.unlock()
        procs.forEach { $0.terminate() }
    }

    // MARK: - Sizing helpers

    private func shellQuote(_ value: String) -> String {
        "'" + value.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    /// Size a list of DEVICE paths, in input order, with as few adb calls as
    /// possible (chunked by 48 so huge selections stay within argv limits). Each
    /// per-path stat/du runs in a background subshell on the device (`( … ) &` +
    /// `wait`), so the whole chunk costs about one process spawn instead of one
    /// per path. Files use `stat -c %s`, directories use `du -sk` (KB → bytes).
    /// Missing paths read 0.
    func remoteSizes(_ paths: [String]) -> [Int64?] {
        var result: [Int64?] = Array(repeating: nil, count: paths.count)
        for (offset, chunk) in Self.chunk(paths, size: 48).enumerated() {
            // Emit "<index> D <kb>" or "<index> F <bytes>" per path (in parallel);
            // the index keeps the mapping intact for paths that don't exist
            // (they still print, with 0).
            var script = "i=0; for f in " + chunk.map(shellQuote).joined(separator: " ")
            script += "; do i=$((i+1)); ( if [ -d \"$f\" ]; then "
            script += "s=$(du -sk \"$f\" 2>/dev/null | awk '{print $1}'); [ -n \"$s\" ] || s=0; "
            script += "echo \"$i D $s\"; else "
            script += "s=$(stat -c %s \"$f\" 2>/dev/null); [ -n \"$s\" ] || s=0; "
            script += "echo \"$i F $s\"; fi ) & done; wait"
            let (status, out) = self.runShell(script)
            guard status == 0 else { continue }
            for line in out.split(whereSeparator: \.isNewline) {
                let cols = line.split(whereSeparator: \.isWhitespace)
                // cols: [index, "D"|"F", value, (du's path column)]
                guard cols.count >= 3,
                      let idx = Int(cols[0]), idx >= 1, idx <= chunk.count,
                      let value = Int64(cols[2]) else { continue }
                let kind = cols[1]
                let pos = offset + idx - 1
                result[pos] = (kind == "D") ? value * 1024 : value
            }
        }
        return result
    }

    /// Whether each DEVICE path exists, in input order. If the check fails the
    /// answer is "exists": the safe side, so nothing is deleted later.
    func remoteExists(_ paths: [String]) -> [Bool] {
        var result = Array(repeating: true, count: paths.count)
        for (offset, chunk) in Self.chunk(paths, size: 48).enumerated() {
            let script = "for f in " + chunk.map(shellQuote).joined(separator: " ")
                + "; do if [ -e \"$f\" ]; then echo 1; else echo 0; fi; done"
            let (status, out) = self.runShell(script)
            let lines = out.split(whereSeparator: \.isNewline).map(String.init)
            guard status == 0, lines.count == chunk.count else { continue }
            for (i, l) in lines.enumerated() { result[offset + i] = (l != "0") }
        }
        return result
    }

    /// `adb shell mkdir -p` the phone destination if it doesn't exist.
    /// Returns an error message, or nil on success.
    private func ensureRemoteDir(_ dest: String) -> String? {
        let q = shellQuote(dest)
        let p = Process()
        p.executableURL = URL(fileURLWithPath: adb)
        p.arguments = ["-s", serial, "shell", "[ -d \(q) ] || mkdir -p \(q) 2>&1"]
        let pipe = Pipe()
        p.standardOutput = pipe
        p.standardError = pipe   // merge: surface mkdir's error text
        do { try p.run() } catch { return "adb launch failed: \(error.localizedDescription)" }
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        let out = String(data: data, encoding: .utf8) ?? ""
        let trimmed = out.trimmingCharacters(in: .whitespacesAndNewlines)
        if p.terminationStatus != 0 {
            return trimmed.isEmpty ? "adb exit \(p.terminationStatus)" : trimmed
        }
        return nil
    }

    /// Run an `adb shell <script>` and return (exitStatus, stdout).
    private func runShell(_ script: String) -> (Int32, String) {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: adb)
        p.arguments = ["-s", serial, "shell", script]
        let output = Pipe()
        p.standardOutput = output
        p.standardError = FileHandle.nullDevice
        do { try p.run() } catch { return (-1, "") }
        let data = output.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        return (p.terminationStatus, String(data: data, encoding: .utf8) ?? "")
    }

    private func localSize(_ path: String) -> Int64? {
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: path, isDirectory: &isDirectory) else { return 0 }
        if !isDirectory.boolValue {
            return (try? FileManager.default.attributesOfItem(atPath: path)[.size] as? NSNumber)?.int64Value
        }
        guard let enumerator = FileManager.default.enumerator(
            at: URL(fileURLWithPath: path), includingPropertiesForKeys: [.isRegularFileKey, .fileSizeKey]) else {
            return nil
        }
        var total: Int64 = 0
        for case let url as URL in enumerator {
            guard let values = try? url.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey]),
                  values.isRegularFile == true else { continue }
            total += Int64(values.fileSize ?? 0)
        }
        return total
    }

    static func chunk<T>(_ items: [T], size: Int) -> [[T]] {
        guard !items.isEmpty, size > 0 else { return [] }
        return stride(from: 0, to: items.count, by: size).map {
            Array(items[$0 ..< min($0 + size, items.count)])
        }
    }
}