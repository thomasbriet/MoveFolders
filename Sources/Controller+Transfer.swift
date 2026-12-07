import Cocoa
import Darwin
import NetFS
import ServiceManagement

extension Controller {
    func loadResumeJob() -> ResumableTransferJob? {
        guard let data = recentSourceDefaults.data(forKey: resumeJobDefaultsKey) else { return nil }
        guard let stored = try? JSONDecoder().decode(ResumableTransferJob.self, from: data) else { return nil }
        return prunedResumeJob(stored, logChanges: true)
    }

    // Items waarvan de bronmap niet meer bestaat, bijvoorbeeld na een afgeronde verplaatsing,
    // horen niet meer bij een hervatbare opdracht.
    func prunedResumeJob(_ job: ResumableTransferJob, logChanges: Bool) -> ResumableTransferJob? {
        let fileManager = FileManager.default
        // Een onbereikbare bronmap, bijvoorbeeld een losgekoppelde netwerkschijf, mag niets laten vervallen.
        guard fileManager.fileExists(atPath: job.srcPath) else { return job }
        let available = job.items.filter {
            fileManager.fileExists(atPath: (job.srcPath as NSString).appendingPathComponent($0))
        }
        guard available.count != job.items.count else { return job }

        let vanished = job.items.filter { !available.contains($0) }
        if logChanges {
            log("Hervatbare opdracht opgeschoond: \(vanished.joined(separator: ", ")) bestaat niet meer in \(job.srcPath)")
        }
        guard !available.isEmpty else { return nil }
        return ResumableTransferJob(
            srcPath: job.srcPath,
            dstPath: job.dstPath,
            items: available,
            options: job.options,
            reason: job.reason,
            createdAt: job.createdAt
        )
    }

    func uniqueResumeItems(_ items: [String]) -> [String] {
        var seen = Set<String>()
        var unique: [String] = []
        for item in items {
            guard !item.isEmpty, !seen.contains(item) else { continue }
            seen.insert(item)
            unique.append(item)
        }
        return unique
    }

    func makeResumeJob(srcPath: String, dstPath: String, items: [String], options: TransferOptions, reason: String, createdAt: Date) -> ResumableTransferJob? {
        let unique = uniqueResumeItems(items)
        guard !unique.isEmpty else { return nil }
        return ResumableTransferJob(
            srcPath: srcPath,
            dstPath: dstPath,
            items: unique,
            options: options,
            reason: reason,
            createdAt: createdAt
        )
    }

    func storeResumeJob(_ job: ResumableTransferJob?, logChange: Bool = true) {
        resumeStateQueue.sync {
            if let job = job, let data = try? JSONEncoder().encode(job) {
                recentSourceDefaults.set(data, forKey: resumeJobDefaultsKey)
            } else {
                recentSourceDefaults.removeObject(forKey: resumeJobDefaultsKey)
            }
            recentSourceDefaults.synchronize()
        }

        let applyState = {
            self.lastResumeJob = job
            self.updateResumeButton()
        }
        if Thread.isMainThread {
            applyState()
        } else {
            DispatchQueue.main.async(execute: applyState)
        }

        guard logChange else { return }
        if let job = job {
            log("Hervatbare overdracht opgeslagen: \(job.items.joined(separator: ", "))")
        } else {
            log("Geen hervatbare overdracht opgeslagen")
        }
    }

    func updateResumeButton() {
        guard resumeButton != nil else { return }
        let count = lastResumeJob?.items.count ?? 0
        // Tijdens een lopende overdracht verwijst de bewaarde opdracht naar de items die nu worden
        // verwerkt; hervatten zou die dubbel kopiëren.
        resumeButton.isEnabled = count > 0 && !transferInProgress
        if transferInProgress {
            resumeButton.toolTip = "Beschikbaar zodra de lopende overdracht klaar is"
        } else {
            resumeButton.toolTip = count > 0 ? "Hervat \(count) item(s) van de vorige mislukte of geannuleerde overdracht" : "Geen mislukte of geannuleerde overdracht om te hervatten"
        }
    }

    func resetXattrRuntimeChoices() {
        xattrsDisabledForJob = false
        xattrsDisabledMaps.removeAll()
    }

    func shouldUseXattrs(forMap mapName: String) -> Bool {
        guard effectiveTransferOptions().copyXattrsEnabled else { return false }
        if xattrsDisabledForJob { return false }
        if xattrsDisabledMaps.contains(mapName) { return false }
        return true
    }

    func extractXattrPath(from output: String) -> String? {
        for raw in output.split(separator: "\n") {
            let line = String(raw)
            guard line.contains("lsetxattr(\"") else { continue }
            guard let start = line.range(of: "lsetxattr(\"")?.upperBound else { continue }
            guard let end = line[start...].firstIndex(of: "\"") else { continue }
            return String(line[start..<end])
        }
        return nil
    }

    func promptXattrChoice(mapName: String, output: String) -> XattrChoice {
        let showAlert = {
            let alert = NSAlert()
            alert.alertStyle = .warning
            alert.messageText = "Bestandsattributen (xattrs) geweigerd"
            var info = "Doelschijf weigert xattr metadata (Permission denied).\nMap: \(mapName)"
            if let path = self.extractXattrPath(from: output) {
                info += "\nBestand: \(path)"
            }
            info += "\n\nWat wil je doen?"
            alert.informativeText = info
            alert.addButton(withTitle: "Uitschakelen voor deze map")
            alert.addButton(withTitle: "Uitschakelen voor hele opdracht")
            alert.addButton(withTitle: "Doorgaan met xattrs")
            alert.addButton(withTitle: "Annuleer overdracht")
            let resp = alert.runModal()
            switch resp {
            case .alertFirstButtonReturn: return XattrChoice.disableMap
            case .alertSecondButtonReturn: return XattrChoice.disableJob
            case .alertThirdButtonReturn: return XattrChoice.continueWithXattrs
            default: return XattrChoice.cancelTransfer
            }
        }
        if Thread.isMainThread { return showAlert() }
        return DispatchQueue.main.sync { showAlert() }
    }

    func resetTransferCancellation() {
        transferControlQueue.sync {
            transferCancelRequested = false
            activeTransferProcess = nil
        }
    }

    // Teller die stilstaat terwijl de Mac slaapt. Met de gewone klok telde sluimerstand mee als
    // inactiviteit van rsync, waardoor een overdracht na het ontwaken werd afgebroken.
    func activeUptimeSeconds() -> TimeInterval {
        Double(clock_gettime_nsec_np(CLOCK_UPTIME_RAW)) / 1_000_000_000
    }

    func isTransferCancelRequested() -> Bool {
        transferControlQueue.sync { transferCancelRequested }
    }

    func setActiveTransferProcess(_ process: Process?) {
        transferControlQueue.sync {
            activeTransferProcess = process
        }
    }

    func requestTransferCancellation() {
        let proc: Process? = transferControlQueue.sync {
            transferCancelRequested = true
            return activeTransferProcess
        }
        guard let process = proc, process.isRunning else { return }
        log("Annuleren: SIGTERM naar proces \(process.processIdentifier)")
        process.terminate()
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + commandKillGrace) {
            if process.isRunning {
                self.log("Annuleren: proces \(process.processIdentifier) reageert niet, SIGKILL")
                kill(process.processIdentifier, SIGKILL)
            }
        }
    }

    func schedulePendingDeleteCleanup(basePath: String) {
        let base = basePath.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !base.isEmpty else { return }
        pendingCleanupStateQueue.async {
            if self.pendingCleanupPaths.contains(base) { return }
            self.pendingCleanupPaths.insert(base)
            DispatchQueue.global(qos: .utility).async {
                defer {
                    self.pendingCleanupStateQueue.async {
                        self.pendingCleanupPaths.remove(base)
                    }
                }
                self.cleanupPendingDeleteQueue(basePath: base)
            }
        }
    }

    func cleanupPendingDeleteQueue(basePath: String) {
        let fm = FileManager.default
        let queueDir = (basePath as NSString).appendingPathComponent(".MoveFolders_pending_delete")
        var isDir: ObjCBool = false
        guard fm.fileExists(atPath: queueDir, isDirectory: &isDir), isDir.boolValue else { return }

        guard let entries = try? fm.contentsOfDirectory(atPath: queueDir) else {
            log("Pending-delete: kan map niet lezen: \(queueDir)")
            return
        }
        if entries.isEmpty {
            try? fm.removeItem(atPath: queueDir)
            return
        }

        var removed = 0
        var stillBusy = 0
        var failed = 0
        for name in entries where !name.hasPrefix(".") {
            let path = (queueDir as NSString).appendingPathComponent(name)
            do {
                try fm.removeItem(atPath: path)
                removed += 1
            } catch {
                let ns = error as NSError
                let busy = (ns.domain == NSPOSIXErrorDomain && ns.code == Int(EBUSY))
                    || ((ns.userInfo[NSUnderlyingErrorKey] as? NSError).map { $0.domain == NSPOSIXErrorDomain && $0.code == Int(EBUSY) } ?? false)
                    || ns.localizedDescription.lowercased().contains("resource busy")
                if busy {
                    stillBusy += 1
                } else {
                    failed += 1
                }
                log("Pending-delete skip \(path): \(ns.domain):\(ns.code) \(error.localizedDescription)")
            }
        }

        if removed > 0 || stillBusy > 0 || failed > 0 {
            log("Pending-delete cleanup \(queueDir): verwijderd \(removed), busy \(stillBusy), fout \(failed)")
        }

        if let left = try? fm.contentsOfDirectory(atPath: queueDir), left.isEmpty {
            do {
                try fm.removeItem(atPath: queueDir)
                log("Pending-delete map verwijderd: \(queueDir)")
            } catch {
                log("Pending-delete map kon niet verwijderd worden: \(queueDir) (\(error.localizedDescription))")
            }
        }
    }

    func isRetryableCopyFailure(exitCode: Int32, output: String, timedOut: Bool) -> Bool {
        guard timedOut == false else { return false }
        let lower = output.lowercased()
        if exitCode == 11 {
            if lower.contains("resource busy (16)") { return true }
            if lower.contains("input/output error (5)") { return true }
            if lower.contains("broken pipe (32)") { return true }
        }
        if exitCode == 23 {
            if lower.contains("read errors mapping") { return true }
            if lower.contains("input/output error (5)") { return true }
        }
        return false
    }

    func isXattrPermissionFailure(exitCode: Int32, output: String, timedOut: Bool) -> Bool {
        guard timedOut == false else { return false }
        guard exitCode == 23 || exitCode == 13 || exitCode == 1 else { return false }
        let lower = output.lowercased()
        if lower.contains("rsync_xal_set") && lower.contains("permission denied (13)") { return true }
        if lower.contains("com.apple.provenance") && lower.contains("permission denied (13)") { return true }
        return false
    }

    func copySingleItem(name: String, srcBase: String, dstBase: String, index: Int, total: Int) -> CopyResult {
        let transferredPathsQueue = DispatchQueue(label: "MoveFolders.copy.transferredPaths")
        var transferredPaths: Set<String> = []

        func registerTransferredPath(_ rawPath: String) {
            var relativePath = rawPath.trimmingCharacters(in: .whitespacesAndNewlines)
            if relativePath.hasPrefix("./") { relativePath.removeFirst(2) }
            while relativePath.hasPrefix("/") { relativePath.removeFirst() }
            guard !relativePath.isEmpty, relativePath != ".", !relativePath.hasSuffix("/") else { return }

            let sourcePath = (srcBase as NSString).appendingPathComponent(relativePath)
            var isDirectory: ObjCBool = false
            guard FileManager.default.fileExists(atPath: sourcePath, isDirectory: &isDirectory), !isDirectory.boolValue else { return }
            let inserted = transferredPathsQueue.sync { transferredPaths.insert(relativePath).inserted }
            if inserted {
                recordTransferLog(status: "OVERGEZET", relativePath: relativePath, srcBase: srcBase, dstBase: dstBase)
            }
        }

        func logFilesNotTransferred(reason: String) {
            let copied = transferredPathsQueue.sync { transferredPaths }
            let sourceRoot = (srcBase as NSString).appendingPathComponent(name)
            var isDirectory: ObjCBool = false
            guard FileManager.default.fileExists(atPath: sourceRoot, isDirectory: &isDirectory) else {
                recordTransferLog(status: "NIET OVERGEZET", relativePath: name, srcBase: srcBase, dstBase: dstBase, detail: "bron niet meer bereikbaar; \(reason)")
                return
            }

            if !isDirectory.boolValue {
                if !copied.contains(name) {
                    recordTransferLog(status: "NIET OVERGEZET", relativePath: name, srcBase: srcBase, dstBase: dstBase, detail: reason)
                }
                return
            }

            guard let enumerator = FileManager.default.enumerator(atPath: sourceRoot) else {
                recordTransferLog(status: "NIET OVERGEZET", relativePath: name, srcBase: srcBase, dstBase: dstBase, detail: "bronmap kon niet voor het log worden gelezen; \(reason)")
                return
            }
            for case let child as String in enumerator {
                if child == ".DS_Store" || child.hasSuffix("/.DS_Store") { continue }
                let fullPath = (sourceRoot as NSString).appendingPathComponent(child)
                var childIsDirectory: ObjCBool = false
                guard FileManager.default.fileExists(atPath: fullPath, isDirectory: &childIsDirectory), !childIsDirectory.boolValue else { continue }
                let relativePath = (name as NSString).appendingPathComponent(child)
                if !copied.contains(relativePath) {
                    recordTransferLog(status: "NIET OVERGEZET", relativePath: relativePath, srcBase: srcBase, dstBase: dstBase, detail: reason)
                }
            }
        }

        func runAttempt(useInplace: Bool, includeXattrs: Bool, attempt: Int, maxAttempts: Int) -> (ok: Bool, exitCode: Int32, output: String, timedOut: Bool) {
            if self.isTransferCancelRequested() {
                return (false, 130, "Geannuleerd door gebruiker", false)
            }
            let srcFull = "\(srcBase)/\(name)"
            let flags = rsyncFlags(includeUpdate: true, includePartial: true, includeInplace: useInplace, includeProgress: true, includePerFileProgress: true, includeXattrs: includeXattrs, outFormatMarker: rsyncOutFormatMarker)
            let cmd = "\(shellQuote(rsyncPath)) \(flags) \(shellQuote(srcFull)) \(shellQuote(dstBase))"
            let baseMode = useInplace ? "fallback --inplace" : "standaard"
            let mode = includeXattrs ? baseMode : "\(baseMode), zonder xattrs"
            log("Copy rsync start: \(name) (\(attempt)/\(maxAttempts), \(mode))")

            let task = Process()
            task.launchPath = "/bin/sh"
            task.arguments = ["-c", cmd]
            let pipe = Pipe()
            task.standardOutput = pipe
            task.standardError = pipe

            let streamOutput = StreamingProcessOutput(captureLimit: streamingOutputCaptureLimit)
            let sem = DispatchSemaphore(value: 0)
            let lastOutputQueue = DispatchQueue(label: "MoveFolders.copy.lastOutput")
            var lastOutput = self.activeUptimeSeconds()
            let timeoutQueue = DispatchQueue(label: "MoveFolders.copy.timeout")
            var didTimeout = false
            let heartbeatTimer = DispatchSource.makeTimerSource(queue: DispatchQueue.global(qos: .utility))
            heartbeatTimer.schedule(deadline: .now() + 5, repeating: 5)
            heartbeatTimer.setEventHandler {
                let since = lastOutputQueue.sync { self.activeUptimeSeconds() - lastOutput }
                if since >= 5 {
                    self.log("Copy running, no output for \(Int(since))s")
                }
                if self.isTransferCancelRequested() {
                    if task.isRunning {
                        self.log("Copy annuleren: stop actief rsync-proces")
                        task.terminate()
                    }
                    return
                }
                if self.copyTimeout > 0 && since >= self.copyTimeout {
                    let alreadyTimedOut = timeoutQueue.sync { didTimeout }
                    if alreadyTimedOut { return }
                    timeoutQueue.sync { didTimeout = true }
                    self.log("Copy idle timeout after \(Int(self.copyTimeout))s, sending SIGTERM")
                    if task.isRunning {
                        task.terminate()
                        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + self.commandKillGrace) {
                            if task.isRunning {
                                self.log("Copy still running after \(Int(self.commandKillGrace))s, sending SIGKILL")
                                kill(task.processIdentifier, SIGKILL)
                            }
                        }
                    }
                }
            }

            func processCopyRecord(_ record: String) {
                let trimmed = record.trimmingCharacters(in: .whitespaces)
                if !trimmed.isEmpty {
                    var logLine = trimmed
                    if logLine.hasPrefix(self.rsyncOutFormatMarker) {
                        let rel = String(logLine.dropFirst(self.rsyncOutFormatMarker.count)).trimmingCharacters(in: .whitespaces)
                        registerTransferredPath(rel)
                        logLine = rel.isEmpty ? "bestandsupdate" : "bestandsupdate: \(rel)"
                    } else if !self.rsyncConfig.supportsOutFormat {
                        registerTransferredPath(logLine)
                    }
                    self.log("rsync: \(logLine)")
                }
                if let metrics = self.rsyncProgressMetrics(from: trimmed) {
                    self.updateProgressMetrics(speed: metrics.speed, eta: metrics.eta)
                    self.updateCurrentFileProgress(percent: metrics.percent)
                    self.updateProgressFromRsync(toChk: metrics.toCheck)
                } else if !trimmed.isEmpty, !self.rsyncMessageLine(trimmed) {
                    self.updateCurrentFile(from: trimmed, srcBase: srcBase, dstBase: dstBase, taskName: name)
                }
            }

            pipe.fileHandleForReading.readabilityHandler = { handle in
                streamOutput.readAvailable(
                    from: handle,
                    onData: { lastOutputQueue.sync { lastOutput = self.activeUptimeSeconds() } },
                    onRecord: processCopyRecord
                )
            }

            task.terminationHandler = { _ in
                pipe.fileHandleForReading.readabilityHandler = nil
                heartbeatTimer.cancel()
                self.setActiveTransferProcess(nil)
                streamOutput.finishReading(from: pipe.fileHandleForReading, onRecord: processCopyRecord)
                sem.signal()
            }

            do { try task.run() } catch {
                pipe.fileHandleForReading.readabilityHandler = nil
                streamOutput.stopWithoutDraining()
                heartbeatTimer.cancel()
                let output = "Kan rsync niet starten: \(error.localizedDescription)"
                self.log(output)
                return (false, 1, output, false)
            }
            self.setActiveTransferProcess(task)
            log("Copy command pid: \(task.processIdentifier)")
            heartbeatTimer.resume()
            sem.wait()
            self.setActiveTransferProcess(nil)

            let timedOut = timeoutQueue.sync { didTimeout }
            let outputSnapshot = streamOutput.snapshot()
            var output = String(decoding: outputSnapshot.data, as: UTF8.self)
            if outputSnapshot.wasTruncated {
                output = "[Eerdere rsync-uitvoer weggelaten; laatste 4 MB getoond]\n" + output
            }
            for outputLine in output.replacingOccurrences(of: "\r", with: "\n").split(separator: "\n") {
                let trimmed = outputLine.trimmingCharacters(in: .whitespaces)
                if trimmed.hasPrefix(self.rsyncOutFormatMarker) {
                    let rel = String(trimmed.dropFirst(self.rsyncOutFormatMarker.count)).trimmingCharacters(in: .whitespaces)
                    registerTransferredPath(rel)
                } else if !self.rsyncConfig.supportsOutFormat {
                    registerTransferredPath(trimmed)
                }
            }
            if task.terminationStatus != 0 {
                let extra = timedOut ? " (timeout)" : ""
                self.log("rsync fout \(name): code \(task.terminationStatus)\(extra)")
            }
            return (task.terminationStatus == 0 && timedOut == false, task.terminationStatus, output, timedOut)
        }

        var maxAttempts = 3
        var finalOutput = ""
        var finalExitCode: Int32 = 1
        var finalTimedOut = false
        var includeXattrs = shouldUseXattrs(forMap: name)

        for attempt in 1...maxAttempts {
            if isTransferCancelRequested() {
                log("Kopie geannuleerd: \(name)")
                logFilesNotTransferred(reason: "overdracht geannuleerd")
                return .cancelled
            }
            let useInplace = attempt >= 2
            let result = runAttempt(useInplace: useInplace, includeXattrs: includeXattrs, attempt: attempt, maxAttempts: maxAttempts)
            if isTransferCancelRequested() {
                log("Kopie geannuleerd tijdens rsync: \(name)")
                logFilesNotTransferred(reason: "overdracht geannuleerd")
                return .cancelled
            }
            if result.ok {
                logFilesNotTransferred(reason: "rsync heeft het bestand overgeslagen; het was al gelijk of het doel was nieuwer")
                return .success
            }
            finalOutput = result.output
            finalExitCode = result.exitCode
            finalTimedOut = result.timedOut

            if includeXattrs && isXattrPermissionFailure(exitCode: result.exitCode, output: result.output, timedOut: result.timedOut) {
                let choice = promptXattrChoice(mapName: name, output: result.output)
                switch choice {
                case .disableMap:
                    xattrsDisabledMaps.insert(name)
                    includeXattrs = false
                    if attempt >= maxAttempts { maxAttempts += 1 }
                    log("Xattrs uitgeschakeld voor map \(name); herstart kopie zonder xattrs")
                    continue
                case .disableJob:
                    xattrsDisabledForJob = true
                    includeXattrs = false
                    if attempt >= maxAttempts { maxAttempts += 1 }
                    log("Xattrs uitgeschakeld voor hele opdracht; herstart kopie zonder xattrs")
                    continue
                case .continueWithXattrs:
                    log("Doorgaan met xattrs na permissiefout in map \(name)")
                case .cancelTransfer:
                    log("Gebruiker annuleerde overdracht na xattr-permissiefout")
                    requestTransferCancellation()
                    logFilesNotTransferred(reason: "overdracht geannuleerd na xattr-fout")
                    return .cancelled
                }
            }

            let retryable = isRetryableCopyFailure(exitCode: result.exitCode, output: result.output, timedOut: result.timedOut)
            if retryable && attempt < maxAttempts {
                let waitTime = Double(attempt)
                log("Retry kopie \(name) na fout \(result.exitCode), wachten \(Int(waitTime))s")
                Thread.sleep(forTimeInterval: waitTime)
                continue
            }
            break
        }

        if finalExitCode == 23 && finalTimedOut == false {
            let lower = finalOutput.lowercased()
            var warning = "Rsync waarschuwing (code 23): niet alle files/attrs gekopieerd; bron blijft staan."
            if lower.contains("read errors mapping") || lower.contains("[sender] read errors") {
                warning += " Bronbestand gaf een leesfout op de netwerkschijf."
            }
            log("Kopie waarschuwing \(name): \(warning)")
            logFilesNotTransferred(reason: "niet bevestigd als overgezet; rsync eindigde met waarschuwing code 23")
            return .warning(warning)
        }

        let extra = finalTimedOut ? " (timeout)" : ""
        let lower = finalOutput.lowercased()
        var hint = ""
        if lower.contains("read errors mapping") || lower.contains("[sender] read errors") {
            hint = " | bronbestand gaf een leesfout op de netwerkschijf"
        }
        let failMsg = "Kopie mislukt (code \(finalExitCode)\(extra)\(hint))"
        log("Kopie fout \(name): \(failMsg)")
        logFilesNotTransferred(reason: "niet bevestigd als overgezet; \(failMsg)")
        return .failed(failMsg)
    }

    @objc func startCopy() {
        let idxs = srcTable.selectedRowIndexes
        guard idxs.count > 0 else {
            alert("Geen selectie in de bron.")
            return
        }
        let srcPath = srcField.stringValue
        let dstPath = dstField.stringValue
        let items = idxs.compactMap { i -> String? in
            guard i >= 0 && i < srcAdapter.items.count else { return nil }
            return srcAdapter.items[i].name
        }
        requestTransfer(items: items, srcPath: srcPath, dstPath: dstPath, resumed: false, options: currentTransferOptions())
    }

    @objc func resumeLastTransfer() {
        guard !transferInProgress else {
            alert("Er loopt al een overdracht. Wacht tot deze klaar is voordat je hervat.")
            return
        }
        guard let job = lastResumeJob, !job.items.isEmpty else {
            alert("Er is geen mislukte of geannuleerde overdracht om te hervatten.")
            return
        }
        let alert = NSAlert()
        alert.messageText = "Overdracht hervatten?"
        alert.informativeText = "Bron: \(job.srcPath)\nDoel: \(job.dstPath)\nItems: \(summarizeList(job.items))\nReden: \(job.reason)"
        alert.addButton(withTitle: "Hervat")
        alert.addButton(withTitle: "Annuleer")
        guard alert.runModal() == .alertFirstButtonReturn else { return }

        resumeTransferJob(job)
    }

    // Hervat een concrete opdracht: direct wanneer niets loopt, anders achteraan in de wachtrij.
    func resumeTransferJob(_ job: ResumableTransferJob) {
        guard !job.items.isEmpty else { return }
        guard let job = prunedResumeJob(job, logChanges: true) else {
            storeResumeJob(nil)
            alert("Deze overdracht is niet meer te hervatten: de bronmappen staan niet meer op de bronlocatie. De vermelding is verwijderd.")
            return
        }
        if transferInProgress {
            enqueueTransfer(items: job.items, srcPath: job.srcPath, dstPath: job.dstPath, options: job.options, resumed: true)
            return
        }
        setSrcPath(job.srcPath, rememberRecent: true)
        setDstPath(job.dstPath, rememberRecent: true)
        applyTransferOptions(job.options)
        startTransfer(items: job.items, srcPath: job.srcPath, dstPath: job.dstPath, resumed: true, options: job.options)
    }

    // Enige ingang voor nieuwe overdrachtsopdrachten: start direct of zet achteraan in de wachtrij.
    func requestTransfer(items: [String], srcPath: String, dstPath: String, resumed: Bool, options: TransferOptions) {
        guard !items.isEmpty else { return }
        if transferInProgress {
            enqueueTransfer(items: items, srcPath: srcPath, dstPath: dstPath, options: options, resumed: resumed)
            return
        }
        startTransfer(items: items, srcPath: srcPath, dstPath: dstPath, resumed: resumed, options: options)
    }

    func enqueueTransfer(items: [String], srcPath: String, dstPath: String, options: TransferOptions, resumed: Bool) {
        let request = QueuedTransferRequest(
            id: UUID().uuidString,
            srcPath: srcPath,
            dstPath: dstPath,
            items: items,
            options: options,
            resumed: resumed,
            queuedAt: Date()
        )
        pendingTransferQueue.append(request)
        rememberRecentSource(srcPath)
        rememberRecentDestination(dstPath)
        let position = pendingTransferQueue.count
        log("In wachtrij gezet (positie \(position)): \(items.joined(separator: ", ")) | bron: \(srcPath) | doel: \(dstPath)")
        recordTransferLog(
            status: "IN WACHTRIJ",
            relativePath: summarizeList(items),
            detail: "positie \(position) | bronmap: \(srcPath) | doelmap: \(dstPath)"
        )
        updateQueueUI()
    }

    func startTransfer(items: [String], srcPath: String, dstPath: String, resumed: Bool, options: TransferOptions) {
        guard !items.isEmpty else { return }
        // Vangnet: nooit twee overdrachten tegelijk laten lopen, ook niet bij een onverwachte aanroep.
        guard !transferInProgress else {
            enqueueTransfer(items: items, srcPath: srcPath, dstPath: dstPath, options: options, resumed: resumed)
            return
        }
        transferInProgress = true
        activeTransferOptions = options
        updateResumeButton()
        updateQueueUI()
        let optionsAtStart = options
        let resumeCreatedAt = Date()
        let activeResumeReason = resumed ? "Hervatte overdracht actief" : "Overdracht actief"
        func remainingItems(from index: Int) -> [String] {
            guard index < items.count else { return [] }
            return Array(items[index..<items.count])
        }
        func remainingItems(after index: Int) -> [String] {
            remainingItems(from: index + 1)
        }
        func persistResumeSnapshot(_ snapshotItems: [String], reason: String, logChange: Bool = false) {
            let job = makeResumeJob(
                srcPath: srcPath,
                dstPath: dstPath,
                items: snapshotItems,
                options: optionsAtStart,
                reason: reason,
                createdAt: resumeCreatedAt
            )
            storeResumeJob(job, logChange: logChange)
        }

        rememberRecentSource(srcPath)
        rememberRecentDestination(dstPath)
        resetTransferCancellation()
        resetXattrRuntimeChoices()
        persistResumeSnapshot(items, reason: activeResumeReason, logChange: true)
        let summary = items.prefix(3).joined(separator: ", ") + (items.count > 3 ? " … (+\(items.count - 3) meer)" : "")
        log("\(resumed ? "Hervat copy" : "Start copy"): \(items.joined(separator: ", "))")
        log("Instelling lege mappen overslaan: \(optionsAtStart.skipEmptyFoldersEnabled ? "aan" : "uit")")
        log("Instelling xattrs: \(optionsAtStart.copyXattrsEnabled ? "aan" : "uit")")
        recordTransferLog(
            status: resumed ? "OPDRACHT HERVAT" : "OPDRACHT GESTART",
            relativePath: summary,
            detail: "bronmap: \(srcPath) | doelmap: \(dstPath)"
        )
        DispatchQueue.main.async {
            self.showProgress("Bezig met overdracht...", detail: summary)
            self.setPhase("Controle bron")
            self.progressTaskOrder = items
            self.progressTaskFileTotals = [:]
            self.progressOverallFileTotal = nil
        }

        DispatchQueue.global(qos: .userInitiated).async {
            var summaries: [TransferSummary] = []
            var didCancel = false
            var resumeItems: [String] = []
            var resumeReason = ""
            var preScannedFileCounts: [String: Int] = [:]
            if optionsAtStart.preScanEnabled {
                var totalAll = 0
                for (idx, name) in items.enumerated() {
                    if self.isTransferCancelRequested() {
                        didCancel = true
                        resumeItems = items
                        resumeReason = "Geannuleerd tijdens pre-scan"
                        persistResumeSnapshot(resumeItems, reason: resumeReason, logChange: true)
                        break
                    }
                    DispatchQueue.main.async { self.setPhase("Pre-scan \(idx + 1)/\(items.count): \(name)") }
                    let total = self.countFiles(in: [name], base: srcPath) { count, last in
                        DispatchQueue.main.async {
                            self.progressDetail?.stringValue = "Tellen: \(count) | \(last)"
                        }
                    }
                    if self.isTransferCancelRequested() {
                        didCancel = true
                        resumeItems = items
                        resumeReason = "Geannuleerd tijdens pre-scan"
                        persistResumeSnapshot(resumeItems, reason: resumeReason, logChange: true)
                        break
                    }
                    preScannedFileCounts[name] = total
                    totalAll += total
                    DispatchQueue.main.async {
                        self.progressDetail?.stringValue = "Bestanden totaal: \(total) (map) | Totaal: \(totalAll)"
                    }
                }
                DispatchQueue.main.async {
                    self.progressTaskFileTotals = preScannedFileCounts
                    self.progressOverallFileTotal = totalAll
                }
            }
            transferLoop: for (idx, name) in items.enumerated() {
                if self.isTransferCancelRequested() {
                    didCancel = true
                    resumeItems = self.uniqueResumeItems(resumeItems + remainingItems(from: idx))
                    resumeReason = "Geannuleerd voor \(name)"
                    persistResumeSnapshot(resumeItems, reason: resumeReason, logChange: true)
                    break
                }
                // Controleer lege bronmappen voordat de doelmap wordt beoordeeld.
                DispatchQueue.main.async { self.setPhase("Controle bron \(idx + 1)/\(items.count): \(name)") }
                if optionsAtStart.skipEmptyFoldersEnabled && self.sourceItemIsDirectory(name, base: srcPath) {
                    let hasFiles: Bool
                    if let preScannedCount = preScannedFileCounts[name] {
                        hasFiles = preScannedCount > 0
                    } else {
                        DispatchQueue.main.async {
                            self.setPhase("Controle lege map \(idx + 1)/\(items.count): \(name)")
                            self.progressDetail?.stringValue = "Lege map controleren: \(name)"
                        }
                        hasFiles = self.sourceFolderContainsAnyFile(name, base: srcPath)
                    }
                    if self.isTransferCancelRequested() {
                        didCancel = true
                        resumeItems = self.uniqueResumeItems(resumeItems + remainingItems(from: idx))
                        resumeReason = "Geannuleerd tijdens lege-mapcontrole"
                        persistResumeSnapshot(resumeItems, reason: resumeReason, logChange: true)
                        break
                    }
                    if !hasFiles {
                        self.log("Lege map overgeslagen: \(name)")
                        self.recordTransferLog(status: "OVERGESLAGEN", relativePath: name, srcBase: srcPath, dstBase: dstPath, detail: "lege map")
                        summaries.append(TransferSummary(name: name, status: .warning("Overgeslagen: lege map")))
                        persistResumeSnapshot(self.uniqueResumeItems(resumeItems + remainingItems(after: idx)), reason: activeResumeReason)
                        DispatchQueue.main.async {
                            self.progressDetail?.stringValue = "Overgeslagen: lege map \(name)"
                            self.refreshSrc()
                            self.refreshDst()
                        }
                        continue
                    }
                }

                DispatchQueue.main.async { self.setPhase("Controle doel \(idx + 1)/\(items.count): \(name)") }
                let dstItem = (dstPath as NSString).appendingPathComponent(name)
                let dstStatus = self.destinationStatus(path: dstItem)
                let statusText: String
                switch dstStatus {
                case .missing: statusText = "ontbreekt"
                case .empty: statusText = "leeg"
                case .hasContent: statusText = "bevat bestanden"
                case .notDirectory: statusText = "geen map"
                }
                self.log("Doelstatus \(name): \(statusText)")
                if dstStatus == .notDirectory {
                    let msg = "Doelpad bestaat al als bestand"
                    self.recordTransferLog(status: "NIET OVERGEZET", relativePath: name, srcBase: srcPath, dstBase: dstPath, detail: msg)
                    summaries.append(TransferSummary(name: name, status: .failed(msg)))
                    resumeItems.append(name)
                    if resumeReason.isEmpty { resumeReason = msg }
                    persistResumeSnapshot(self.uniqueResumeItems(resumeItems + remainingItems(after: idx)), reason: resumeReason)
                    DispatchQueue.main.async {
                        self.alert("Doelpad bestaat al als bestand:\n\(dstItem)\nKies een andere doelmap.")
                    }
                    continue
                }
                if dstStatus == .hasContent {
                    self.log("Doelmap bestaat al, automatisch doorgaan: \(dstItem)")
                }

                if optionsAtStart.preScanEnabled {
                    let total = preScannedFileCounts[name] ?? 0
                    self.log("Pre-scan count \(name): \(total) bestanden")
                    DispatchQueue.main.async {
                        if let overall = self.progressOverallFileTotal {
                            self.progressDetail?.stringValue = "Bestanden totaal: \(total) (map) | Totaal: \(overall)"
                        } else {
                            self.progressDetail?.stringValue = "Bestanden totaal: \(total)"
                        }
                    }
                }

                // Kopiëren per map
                DispatchQueue.main.async {
                    self.setPhase("Kopiëren \(idx + 1)/\(items.count): \(name)")
                    self.updateProgressTask(index: idx + 1, total: items.count, name: name)
                    self.progressIndicator?.doubleValue = 0
                }
                let copyResult = self.copySingleItem(name: name, srcBase: srcPath, dstBase: dstPath, index: idx + 1, total: items.count)
                switch copyResult {
                case .failed(let msg):
                    self.log("Kopie mislukt: \(name)")
                    summaries.append(TransferSummary(name: name, status: .failed(msg)))
                    resumeItems.append(name)
                    if resumeReason.isEmpty { resumeReason = "Kopie mislukt" }
                    persistResumeSnapshot(self.uniqueResumeItems(resumeItems + remainingItems(after: idx)), reason: resumeReason)
                    DispatchQueue.main.async {
                        self.refreshDst()
                        self.refreshSrc()
                    }
                    continue
                case .warning(let msg):
                    self.log("Kopie met waarschuwing: \(name)")
                    summaries.append(TransferSummary(name: name, status: .warning(msg)))
                    resumeItems.append(name)
                    if resumeReason.isEmpty { resumeReason = "Kopie met waarschuwing" }
                    persistResumeSnapshot(self.uniqueResumeItems(resumeItems + remainingItems(after: idx)), reason: resumeReason)
                    DispatchQueue.main.async {
                        self.refreshDst()
                        self.refreshSrc()
                    }
                    continue
                case .cancelled:
                    self.log("Kopie geannuleerd: \(name)")
                    didCancel = true
                    resumeItems = self.uniqueResumeItems(resumeItems + remainingItems(from: idx))
                    resumeReason = "Geannuleerd tijdens kopiëren"
                    persistResumeSnapshot(resumeItems, reason: resumeReason, logChange: true)
                    break transferLoop
                case .success:
                    break
                }

                if self.isTransferCancelRequested() {
                    didCancel = true
                    resumeItems = self.uniqueResumeItems(resumeItems + remainingItems(from: idx))
                    resumeReason = "Geannuleerd na kopiëren"
                    persistResumeSnapshot(resumeItems, reason: resumeReason, logChange: true)
                    break
                }
                // Post-verify + opschonen per map
                DispatchQueue.main.async { self.setPhase("Post-verify \(idx + 1)/\(items.count): \(name)") }
                let summary = self.postCopyCheck(items: [name], srcBase: srcPath, dstBase: dstPath)
                summaries.append(summary)
                if case .failed(let msg) = summary.status {
                    resumeItems.append(name)
                    if resumeReason.isEmpty { resumeReason = msg }
                }
                persistResumeSnapshot(self.uniqueResumeItems(resumeItems + remainingItems(after: idx)), reason: resumeReason.isEmpty ? activeResumeReason : resumeReason)
                DispatchQueue.main.async {
                    self.refreshDst()
                    self.refreshSrc()
                }
            }
            if didCancel {
                summaries.append(TransferSummary(name: "Overdracht", status: .warning("Geannuleerd door gebruiker")))
            }
            let uniqueResumeItems = self.uniqueResumeItems(resumeItems)
            var okCount = 0
            var warningCount = 0
            var failedCount = 0
            for summary in summaries {
                switch summary.status {
                case .success: okCount += 1
                case .warning: warningCount += 1
                case .failed: failedCount += 1
                }
            }
            self.recordTransferLog(
                status: didCancel ? "OPDRACHT GEANNULEERD" : "OPDRACHT KLAAR",
                relativePath: items.joined(separator: ", "),
                detail: "OK: \(okCount) | waarschuwingen: \(warningCount) | fouten: \(failedCount)"
            )
            DispatchQueue.main.async {
                var finishedResumeJob: ResumableTransferJob?
                if uniqueResumeItems.isEmpty {
                    self.storeResumeJob(nil)
                } else {
                    let job = ResumableTransferJob(
                        srcPath: srcPath,
                        dstPath: dstPath,
                        items: uniqueResumeItems,
                        options: optionsAtStart,
                        reason: resumeReason.isEmpty ? "Mislukte of geannuleerde items" : resumeReason,
                        createdAt: Date()
                    )
                    self.storeResumeJob(job)
                    finishedResumeJob = job
                }
                self.hideProgress()
                self.transferInProgress = false
                self.activeTransferOptions = nil
                self.updateResumeButton()

                self.queueRunSummaries.append(contentsOf: summaries)
                if let finishedResumeJob { self.queueRunResumeJobs.append(finishedResumeJob) }
                self.queueRunJobCount += 1

                // Bij een gevulde wachtrij gaat de volgende opdracht direct verder; de samenvatting
                // van alle opdrachten volgt pas wanneer de wachtrij leeg is.
                if !self.pendingTransferQueue.isEmpty {
                    self.log("Wachtrij gaat verder; samenvatting volgt na de laatste opdracht")
                    self.startNextQueuedTransferIfIdle()
                    return
                }

                let combinedSummaries = self.queueRunSummaries
                let combinedResumeJobs = self.queueRunResumeJobs
                let jobCount = self.queueRunJobCount
                self.queueRunSummaries = []
                self.queueRunResumeJobs = []
                self.queueRunJobCount = 0
                self.showSummary(combinedSummaries, dstPath: dstPath, resumeJobs: combinedResumeJobs, jobCount: jobCount)
            }
        }
    }

    func summarizeList(_ items: [String], maxItems: Int = 5) -> String {
        guard !items.isEmpty else { return "-" }
        let shown = items.prefix(maxItems).joined(separator: ", ")
        if items.count > maxItems {
            return "\(shown) (+\(items.count - maxItems) meer)"
        }
        return shown
    }

    func showSummary(_ summaries: [TransferSummary], dstPath: String? = nil, resumeJobs: [ResumableTransferJob] = [], jobCount: Int = 1) {
        guard !summaries.isEmpty else { return }
        var ok: [String] = []
        var warn: [String] = []
        var fail: [String] = []

        for s in summaries {
            switch s.status {
            case .success:
                ok.append(s.name)
            case .warning(let msg):
                warn.append("\(s.name): \(msg)")
            case .failed(let msg):
                fail.append("\(s.name): \(msg)")
            }
        }

        var lines: [String] = []
        lines.append("Samenvatting overdrachten:")
        lines.append("OK: \(summarizeList(ok))")
        lines.append("Waarschuwingen: \(summarizeList(warn))")
        lines.append("Fouten: \(summarizeList(fail))")

        let resumable = resumeJobs.filter { !$0.items.isEmpty }
        if !resumable.isEmpty {
            lines.append("")
            let resumableItems = resumable.flatMap { $0.items }
            lines.append("Hervatbaar: \(summarizeList(resumableItems))")
        }

        let cleanups = currentPendingSourceCleanups()
        if let blocked = queueBlockedReason, !pendingTransferQueue.isEmpty {
            lines.append("")
            lines.append("Wachtrij wacht: \(blocked) — \(pendingTransferQueue.count) opdracht(en) blijven klaarstaan.")
        }
        if !cleanups.isEmpty {
            let folderCount = cleanups.reduce(0) { $0 + $1.readOnlyDirectories.count }
            lines.append("")
            lines.append("Bron niet opgeruimd: \(summarizeList(cleanups.map(\.itemName))) — \(folderCount) alleen-lezen map(pen) blokkeren het verwijderen.")
        }

        let alert = NSAlert()
        alert.messageText = jobCount > 1 ? "Samenvatting van \(jobCount) overdrachten" : "Samenvatting overdrachten"
        alert.informativeText = lines.dropFirst().joined(separator: "\n")

        var actions: [String] = []
        if !cleanups.isEmpty {
            alert.addButton(withTitle: "Bron alsnog opruimen")
            actions.append("cleanupSource")
        }
        if !resumable.isEmpty {
            alert.addButton(withTitle: resumable.count > 1 ? "Hervat alles" : "Hervat")
            actions.append("resume")
        }
        if dstPath != nil {
            alert.addButton(withTitle: "Open doelmap")
            actions.append("openDestination")
        }
        alert.addButton(withTitle: "Toon log")
        actions.append("showLog")
        alert.addButton(withTitle: "Sluit")
        actions.append("close")

        let response = alert.runModal()
        let first = NSApplication.ModalResponse.alertFirstButtonReturn.rawValue
        let selectedIndex = response.rawValue - first
        guard selectedIndex >= 0 && selectedIndex < actions.count else { return }
        switch actions[selectedIndex] {
        case "cleanupSource":
            startPendingSourceCleanup(cleanups)
        case "resume":
            // De eerste start direct, de rest komt automatisch achter elkaar in de wachtrij.
            for job in resumable { resumeTransferJob(job) }
        case "openDestination":
            if let dstPath = dstPath {
                NSWorkspace.shared.open(URL(fileURLWithPath: dstPath))
            }
        case "showLog":
            showTransferLogWindow()
        default:
            break
        }
    }
}
