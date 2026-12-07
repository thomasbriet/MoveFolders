import Cocoa
import Darwin
import NetFS
import ServiceManagement

extension Controller {
    struct DryRunSummary {
        let newFiles: Int
        let changedFiles: Int
        let totalFiles: Int
        let exitCode: Int32
        let timedOut: Bool
    }

    func dryRunSummary(items: [String], srcBase: String, dstBase: String) -> DryRunSummary {
        let paths = items.map { shellQuote("\(srcBase)/\($0)") }.joined(separator: " ")
        let flags = rsyncFlags(includeUpdate: true, includeDryRun: true, includeItemize: true, includeProgress: true, includeStats: true)
        let cmd = "\(shellQuote(rsyncPath)) \(flags) \(paths) \(shellQuote(dstBase))"
        log("Pre-scan rsync start: \(items.joined(separator: ", "))")
        var newCount = 0
        var changedCount = 0
        let countQueue = DispatchQueue(label: "MoveFolders.prescan.count")
        let result = runCommandStreaming(cmd, timeout: preScanTimeout, killGrace: commandKillGrace) { line in
            let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { return }
            self.log("Pre-scan: \(trimmed)")
            countQueue.sync {
                if trimmed.hasPrefix(">f++++++++") { newCount += 1 }
                else if trimmed.hasPrefix(">f") { changedCount += 1 }
            }
        }
        let counts = countQueue.sync { (newCount, changedCount) }
        if result.exitCode == 0 && result.timedOut == false {
            let totalFiles = countFiles(in: items, base: srcBase)
            log("Pre-scan done: nieuw \(counts.0), gewijzigd \(counts.1), totaal \(totalFiles), exit \(result.exitCode), timeout \(result.timedOut)")
            return DryRunSummary(newFiles: counts.0, changedFiles: counts.1, totalFiles: totalFiles, exitCode: result.exitCode, timedOut: result.timedOut)
        }
        log("Pre-scan rsync failed (exit \(result.exitCode), timeout \(result.timedOut)). Fallback to local scan.")
        return localPreScanSummary(items: items, srcBase: srcBase, dstBase: dstBase, timeout: localPreScanTimeout)
    }

    func localPreScanSummary(items: [String], srcBase: String, dstBase: String, timeout: TimeInterval?) -> DryRunSummary {
        let start = Date()
        let fm = FileManager.default
        var totalFiles = 0
        var newFiles = 0
        var changedFiles = 0
        for nm in items {
            if isTransferCancelRequested() {
                log("Local pre-scan geannuleerd")
                return DryRunSummary(newFiles: newFiles, changedFiles: changedFiles, totalFiles: totalFiles, exitCode: 130, timedOut: false)
            }
            log("Local pre-scan start: \(nm)")
            let srcRoot = (srcBase as NSString).appendingPathComponent(nm)
            let dstRoot = (dstBase as NSString).appendingPathComponent(nm)
            if let en = fm.enumerator(atPath: srcRoot) {
                for case let rel as String in en {
                    if isTransferCancelRequested() {
                        log("Local pre-scan geannuleerd tijdens \(nm)")
                        return DryRunSummary(newFiles: newFiles, changedFiles: changedFiles, totalFiles: totalFiles, exitCode: 130, timedOut: false)
                    }
                    if let timeout = timeout, Date().timeIntervalSince(start) > timeout {
                        log("Local pre-scan timeout after \(Int(timeout))s")
                        return DryRunSummary(newFiles: newFiles, changedFiles: changedFiles, totalFiles: totalFiles, exitCode: 124, timedOut: true)
                    }
                    if rel.hasSuffix(".DS_Store") { continue }
                    let src = (srcRoot as NSString).appendingPathComponent(rel)
                    var isDir: ObjCBool = false
                    if fm.fileExists(atPath: src, isDirectory: &isDir), isDir.boolValue { continue }
                    totalFiles += 1
                    if totalFiles % 500 == 0 {
                        log("Local pre-scan \(nm): \(totalFiles) bestanden, laatste: \(rel)")
                    }
                    let dst = (dstRoot as NSString).appendingPathComponent(rel)
                    if !fm.fileExists(atPath: dst) {
                        newFiles += 1
                        continue
                    }
                    let srcDate = (try? fm.attributesOfItem(atPath: src)[.modificationDate] as? Date) ?? Date.distantPast
                    let dstDate = (try? fm.attributesOfItem(atPath: dst)[.modificationDate] as? Date) ?? Date.distantPast
                    if abs(srcDate.timeIntervalSince1970 - dstDate.timeIntervalSince1970) > timeTolerance {
                        changedFiles += 1
                    }
                }
            }
            log("Local pre-scan klaar: \(nm)")
        }
        log("Local pre-scan done: nieuw \(newFiles), gewijzigd \(changedFiles), totaal \(totalFiles)")
        return DryRunSummary(newFiles: newFiles, changedFiles: changedFiles, totalFiles: totalFiles, exitCode: 0, timedOut: false)
    }

    func countFiles(in items: [String], base: String, progress: ((Int, String) -> Void)? = nil) -> Int {
        let fm = FileManager.default
        var count = 0
        for nm in items {
            if isTransferCancelRequested() {
                log("Tellen geannuleerd")
                return count
            }
            log("Tellen in: \(nm)")
            let full = (base as NSString).appendingPathComponent(nm)
            if let en = fm.enumerator(atPath: full) {
                for case let name as String in en {
                    if isTransferCancelRequested() {
                        log("Tellen geannuleerd tijdens \(nm)")
                        return count
                    }
                    if name == ".DS_Store" { continue }
                    let p = (full as NSString).appendingPathComponent(name)
                    var isDir: ObjCBool = false
                    if fm.fileExists(atPath: p, isDirectory: &isDir), !isDir.boolValue {
                        count += 1
                        if count % 500 == 0 {
                            log("Tellen \(nm): \(count) bestanden, laatste: \(name)")
                            progress?(count, name)
                        }
                    }
                }
            }
            log("Tellen klaar: \(nm)")
        }
        return count
    }

    func sourceItemIsDirectory(_ name: String, base: String) -> Bool {
        let full = (base as NSString).appendingPathComponent(name)
        var isDir: ObjCBool = false
        return FileManager.default.fileExists(atPath: full, isDirectory: &isDir) && isDir.boolValue
    }

    func sourceFolderContainsAnyFile(_ name: String, base: String) -> Bool {
        let fm = FileManager.default
        let full = (base as NSString).appendingPathComponent(name)
        var isDir: ObjCBool = false
        guard fm.fileExists(atPath: full, isDirectory: &isDir), isDir.boolValue else {
            return true
        }
        guard let en = fm.enumerator(atPath: full) else {
            log("Lege-map controle kon niet lezen, kopie wordt niet overgeslagen: \(name)")
            return true
        }
        for case let rel as String in en {
            if isTransferCancelRequested() {
                return true
            }
            if rel == ".DS_Store" || rel.hasSuffix("/.DS_Store") { continue }
            let p = (full as NSString).appendingPathComponent(rel)
            var childIsDir: ObjCBool = false
            if fm.fileExists(atPath: p, isDirectory: &childIsDir), !childIsDir.boolValue {
                return true
            }
        }
        return false
    }

    func timestampsEqual(items: [String], srcBase: String, dstBase: String) -> (allEqual: Bool, firstMismatch: String?) {
        let fm = FileManager.default
        for nm in items {
            let srcRoot = (srcBase as NSString).appendingPathComponent(nm)
            let dstRoot = (dstBase as NSString).appendingPathComponent(nm)
            if let en = fm.enumerator(atPath: srcRoot) {
                for case let rel as String in en {
                    if rel.hasSuffix(".DS_Store") { continue }
                    let src = (srcRoot as NSString).appendingPathComponent(rel)
                    let dst = (dstRoot as NSString).appendingPathComponent(rel)
                    var isDir: ObjCBool = false
                    if fm.fileExists(atPath: src, isDirectory: &isDir), isDir.boolValue { continue }
                    let srcDate = (try? fm.attributesOfItem(atPath: src)[.modificationDate] as? Date) ?? Date.distantPast
                    let dstDate = (try? fm.attributesOfItem(atPath: dst)[.modificationDate] as? Date)
                    if dstDate == nil { return (false, (nm as NSString).appendingPathComponent(rel)) }
                    if let dstDate = dstDate, abs(srcDate.timeIntervalSince1970 - dstDate.timeIntervalSince1970) > timeTolerance {
                        return (false, (nm as NSString).appendingPathComponent(rel))
                    }
                }
            }
        }
        return (true, nil)
    }

    func collectMismatches(items: [String], srcBase: String, dstBase: String) -> [Mismatch] {
        let fm = FileManager.default
        var result: [Mismatch] = []
        for nm in items {
            let srcRoot = (srcBase as NSString).appendingPathComponent(nm)
            let dstRoot = (dstBase as NSString).appendingPathComponent(nm)
            if let en = fm.enumerator(atPath: srcRoot) {
                for case let rel as String in en {
                    if rel.hasSuffix(".DS_Store") { continue }
                    let src = (srcRoot as NSString).appendingPathComponent(rel)
                    let dst = (dstRoot as NSString).appendingPathComponent(rel)
                    var isDir: ObjCBool = false
                    if fm.fileExists(atPath: src, isDirectory: &isDir), isDir.boolValue { continue }
                    if !fm.fileExists(atPath: dst) {
                        result.append(Mismatch(kind: .missingDest, relPath: (nm as NSString).appendingPathComponent(rel)))
                        continue
                    }
                    let srcDate = (try? fm.attributesOfItem(atPath: src)[.modificationDate] as? Date) ?? Date.distantPast
                    let dstDate = (try? fm.attributesOfItem(atPath: dst)[.modificationDate] as? Date) ?? Date.distantPast
                    if abs(srcDate.timeIntervalSince1970 - dstDate.timeIntervalSince1970) > timeTolerance {
                        result.append(Mismatch(kind: .timeDiff, relPath: (nm as NSString).appendingPathComponent(rel)))
                    }
                }
            }
            if let en = fm.enumerator(atPath: dstRoot) {
                for case let rel as String in en {
                    if rel.hasSuffix(".DS_Store") { continue }
                    let dst = (dstRoot as NSString).appendingPathComponent(rel)
                    let src = (srcRoot as NSString).appendingPathComponent(rel)
                    var isDir: ObjCBool = false
                    if fm.fileExists(atPath: dst, isDirectory: &isDir), isDir.boolValue { continue }
                    if !fm.fileExists(atPath: src) {
                        result.append(Mismatch(kind: .extraDest, relPath: (nm as NSString).appendingPathComponent(rel)))
                    }
                }
            }
        }
        return result
    }

    func formatBytes(_ bytes: Int64?) -> String {
        guard let bytes = bytes else { return "-" }
        let formatter = ByteCountFormatter()
        formatter.allowedUnits = [.useBytes, .useKB, .useMB, .useGB]
        formatter.countStyle = .file
        return formatter.string(fromByteCount: bytes)
    }

    func formatDate(_ date: Date?) -> String {
        guard let date = date else { return "-" }
        return fileInfoFormatterQueue.sync { fileInfoFormatter.string(from: date) }
    }

    func fileInfoString(size: Int64?, date: Date?) -> String {
        if size == nil && date == nil { return "-" }
        return "\(formatBytes(size)) | \(formatDate(date))"
    }

    func modificationDate(atPath path: String) -> Date? {
        return try? FileManager.default.attributesOfItem(atPath: path)[.modificationDate] as? Date
    }

    func modificationDatesMatch(_ a: Date?, _ b: Date?) -> Bool {
        guard let a = a, let b = b else { return false }
        return abs(a.timeIntervalSince1970 - b.timeIntervalSince1970) <= timeTolerance
    }

    func touchTimestampString(for date: Date) -> String {
        return touchFormatterQueue.sync { touchFormatter.string(from: date) }
    }

    func runTouchModificationDate(path: String, date: Date) -> Bool {
        let task = Process()
        task.launchPath = "/usr/bin/touch"
        task.arguments = ["-mt", touchTimestampString(for: date), path]
        do {
            try task.run()
            task.waitUntilExit()
            return task.terminationStatus == 0
        } catch {
            log("touch -mt start mislukt voor \(path): \(error.localizedDescription)")
            return false
        }
    }

    func setModificationDate(path: String, date: Date) -> Bool {
        do {
            try FileManager.default.setAttributes([.modificationDate: date], ofItemAtPath: path)
            if modificationDatesMatch(modificationDate(atPath: path), date) { return true }
        } catch {
            log("mtime setAttributes mislukt voor \(path): \(error.localizedDescription)")
        }

        if runTouchModificationDate(path: path, date: date),
           modificationDatesMatch(modificationDate(atPath: path), date) {
            return true
        }
        log("mtime herstel mislukt voor \(path)")
        return false
    }

    func buildFileMap(items: [String], base: String, progress: ((Int, String) -> Void)? = nil) -> [String: FileEntry] {
        let fm = FileManager.default
        var result: [String: FileEntry] = [:]
        var scanned = 0
        for nm in items {
            let root = (base as NSString).appendingPathComponent(nm)
            guard let en = fm.enumerator(atPath: root) else {
                log("Kan map niet lezen: \(root)")
                continue
            }
            for case let rel as String in en {
                if rel.hasSuffix(".DS_Store") { continue }
                let full = (root as NSString).appendingPathComponent(rel)
                var isDir: ObjCBool = false
                if fm.fileExists(atPath: full, isDirectory: &isDir), isDir.boolValue { continue }
                let attrs = try? fm.attributesOfItem(atPath: full)
                let size = (attrs?[.size] as? NSNumber)?.int64Value
                let mod = attrs?[.modificationDate] as? Date
                let relFull = (nm as NSString).appendingPathComponent(rel)
                result[relFull] = FileEntry(size: size, modDate: mod)
                scanned += 1
                if scanned == 1 || scanned % 250 == 0 {
                    progress?(scanned, relFull)
                }
            }
        }
        progress?(scanned, "klaar")
        return result
    }

    func diffFileMaps(src: [String: FileEntry], dst: [String: FileEntry]) -> [Mismatch] {
        var mismatches: [Mismatch] = []

        for (path, srcInfo) in src {
            guard let dstInfo = dst[path] else {
                mismatches.append(Mismatch(kind: .missingDest, relPath: path))
                continue
            }
            let srcDate = srcInfo.modDate
            let dstDate = dstInfo.modDate
            if srcDate == nil || dstDate == nil {
                mismatches.append(Mismatch(kind: .timeDiff, relPath: path))
                continue
            }
            if let s = srcDate, let d = dstDate, abs(s.timeIntervalSince1970 - d.timeIntervalSince1970) > timeTolerance {
                mismatches.append(Mismatch(kind: .timeDiff, relPath: path))
                continue
            }
            if let s = srcInfo.size, let d = dstInfo.size, s != d {
                mismatches.append(Mismatch(kind: .sizeDiff, relPath: path))
                continue
            }
        }

        return mismatches
    }

    func normalizeTimestampOnlyMismatches(mismatches: [Mismatch], srcMap: [String: FileEntry], dstMap: [String: FileEntry], dstBase: String) -> (fixed: Int, failed: Int) {
        var fixed = 0
        var failed = 0

        for m in mismatches where m.kind == .timeDiff {
            guard let srcInfo = srcMap[m.relPath], let dstInfo = dstMap[m.relPath] else { continue }
            guard let srcDate = srcInfo.modDate else { continue }
            guard let srcSize = srcInfo.size, let dstSize = dstInfo.size, srcSize == dstSize else { continue }
            let dstFull = (dstBase as NSString).appendingPathComponent(m.relPath)
            if setModificationDate(path: dstFull, date: srcDate) {
                fixed += 1
            } else {
                failed += 1
            }
        }
        return (fixed, failed)
    }

    func buildMismatchDetails(_ mismatches: [Mismatch], srcBase: String, dstBase: String) -> [MismatchDetail] {
        let fm = FileManager.default
        var details: [MismatchDetail] = []
        for m in mismatches {
            let srcFull = (srcBase as NSString).appendingPathComponent(m.relPath)
            let dstFull = (dstBase as NSString).appendingPathComponent(m.relPath)

            let srcAttrs = try? fm.attributesOfItem(atPath: srcFull)
            let dstAttrs = try? fm.attributesOfItem(atPath: dstFull)
            let srcSize = (srcAttrs?[.size] as? NSNumber)?.int64Value
            let dstSize = (dstAttrs?[.size] as? NSNumber)?.int64Value
            let srcDate = srcAttrs?[.modificationDate] as? Date
            let dstDate = dstAttrs?[.modificationDate] as? Date

            let reason: String
            let canOverwrite: Bool
            switch m.kind {
            case .missingDest:
                reason = "Ontbreekt op doel"
                canOverwrite = true
            case .timeDiff:
                if let s = srcDate, let d = dstDate {
                    let delta = abs(s.timeIntervalSince1970 - d.timeIntervalSince1970)
                    reason = String(format: "Tijdverschil (%.0fs)", delta)
                } else {
                    reason = "Tijdverschil"
                }
                canOverwrite = true
            case .sizeDiff:
                reason = "Grootte verschilt"
                canOverwrite = true
            case .extraDest:
                reason = "Extra op doel"
                canOverwrite = false
            }

            var ageHint: String?
            if let s = srcDate, let d = dstDate, m.kind == .timeDiff || m.kind == .sizeDiff {
                if s.timeIntervalSince1970 > d.timeIntervalSince1970 {
                    ageHint = "Bron nieuwer"
                } else if s.timeIntervalSince1970 < d.timeIntervalSince1970 {
                    ageHint = "Bron ouder"
                } else {
                    ageHint = "Gelijke datum"
                }
            }
            let reasonText = ageHint != nil ? "\(reason) | \(ageHint!)" : reason

            let srcInfo = (m.kind == .extraDest) ? "-" : fileInfoString(size: srcSize, date: srcDate)
            let dstInfo = (m.kind == .missingDest) ? "-" : fileInfoString(size: dstSize, date: dstDate)

            let detail = MismatchDetail(
                kind: m.kind,
                relPath: m.relPath,
                reason: reasonText,
                srcInfo: srcInfo,
                dstInfo: dstInfo,
                canOverwrite: canOverwrite,
                selected: false
            )
            details.append(detail)
        }
        return details
    }

    func overwriteMismatches(_ details: [MismatchDetail], srcBase: String, dstBase: String, mapName: String) {
        guard !details.isEmpty else { return }
        for d in details where d.canOverwrite {
            if isTransferCancelRequested() { return }
            let dstFull = (dstBase as NSString).appendingPathComponent(d.relPath)
            let dstDir = (dstFull as NSString).deletingLastPathComponent
            try? FileManager.default.createDirectory(atPath: dstDir, withIntermediateDirectories: true)
            let srcFull = (srcBase as NSString).appendingPathComponent(d.relPath)

            var maxAttempts = 3
            var includeXattrs = shouldUseXattrs(forMap: mapName)
            var lastExitCode: Int32 = 1
            var lastOutput = ""
            var success = false

            for attempt in 1...maxAttempts {
                let useInplace = attempt >= 2
                let flags = rsyncFlags(includePartial: true, includeInplace: useInplace, includeXattrs: includeXattrs)
                let cmd = "\(shellQuote(rsyncPath)) \(flags) \(shellQuote(srcFull)) \(shellQuote(dstDir))"
                let mode = useInplace ? "fallback --inplace" : "standaard"
                let xattrMode = includeXattrs ? "met xattrs" : "zonder xattrs"
                log("Mismatch overwrite start: \(d.relPath) (\(attempt)/\(maxAttempts), \(mode), \(xattrMode))")

                let result = runCommand(cmd)
                lastExitCode = result.exitCode
                lastOutput = result.output

                if result.exitCode == 0 {
                    if let srcDate = modificationDate(atPath: srcFull) {
                        if setModificationDate(path: dstFull, date: srcDate) {
                            log("Mismatch overwrite mtime hersteld: \(d.relPath)")
                        }
                    }
                    success = true
                    break
                }

                if includeXattrs && isXattrPermissionFailure(exitCode: result.exitCode, output: result.output, timedOut: false) {
                    let choice = promptXattrChoice(mapName: mapName, output: result.output)
                    switch choice {
                    case .disableMap:
                        xattrsDisabledMaps.insert(mapName)
                        includeXattrs = false
                        if attempt >= maxAttempts { maxAttempts += 1 }
                        log("Xattrs uitgeschakeld voor map \(mapName); mismatch overwrite opnieuw zonder xattrs")
                        continue
                    case .disableJob:
                        xattrsDisabledForJob = true
                        includeXattrs = false
                        if attempt >= maxAttempts { maxAttempts += 1 }
                        log("Xattrs uitgeschakeld voor hele opdracht; mismatch overwrite opnieuw zonder xattrs")
                        continue
                    case .continueWithXattrs:
                        log("Doorgaan met xattrs na permissiefout: \(d.relPath)")
                    case .cancelTransfer:
                        log("Gebruiker annuleerde overdracht na xattr-permissiefout")
                        requestTransferCancellation()
                        return
                    }
                }

                if isRetryableCopyFailure(exitCode: result.exitCode, output: result.output, timedOut: false), attempt < maxAttempts {
                    let waitTime = Double(attempt)
                    log("Mismatch overwrite retry na fout \(result.exitCode), wachten \(Int(waitTime))s: \(d.relPath)")
                    Thread.sleep(forTimeInterval: waitTime)
                    continue
                }
                break
            }

            if success == false {
                let trimmed = lastOutput.trimmingCharacters(in: .whitespacesAndNewlines)
                if trimmed.isEmpty {
                    log("Mismatch overwrite failed: \(d.relPath) (code \(lastExitCode))")
                } else {
                    let head = trimmed.split(separator: "\n").prefix(2).joined(separator: " | ")
                    log("Mismatch overwrite failed: \(d.relPath) (code \(lastExitCode)) | \(head)")
                }
                recordTransferLog(status: "NIET OVERGEZET", relativePath: d.relPath, srcBase: srcBase, dstBase: dstBase, detail: "mismatch overschrijven mislukt; rsync code \(lastExitCode)")
            } else {
                recordTransferLog(status: "OVERGEZET", relativePath: d.relPath, srcBase: srcBase, dstBase: dstBase, detail: "mismatch handmatig overschreven")
            }
        }
    }

    enum TransferStatus {
        case success
        case warning(String)
        case failed(String)
    }

    struct TransferSummary {
        let name: String
        let status: TransferStatus
    }

    enum CopyResult {
        case success
        case warning(String)
        case failed(String)
        case cancelled
    }

    func postCopyCheck(items: [String], srcBase: String, dstBase: String) -> TransferSummary {
        if isTransferCancelRequested() {
            return TransferSummary(name: items.joined(separator: ", "), status: .warning("Geannuleerd door gebruiker"))
        }
        let mapName = items.first ?? ""
        let preScanEstimate = progressTaskFileTotals[mapName] ?? 0
        var srcScanned = 0
        var dstScanned = 0

        func updatePostVerifyUI(detail: String, estimatedPercent: Int) {
            let pct = max(0, min(100, estimatedPercent))
            DispatchQueue.main.async {
                self.progressPct = pct
                self.progressDetail?.stringValue = "\(detail) | ~\(pct)%"
                self.refreshProgressLines()
            }
        }

        setPhase("Post-verify (bron scannen)")
        updatePostVerifyUI(detail: "Post-verify bron: starten...", estimatedPercent: 1)
        let srcMap = buildFileMap(items: items, base: srcBase) { count, last in
            srcScanned = count
            let srcEstimate = preScanEstimate > 0 ? max(preScanEstimate, srcScanned) : max(srcScanned, 1)
            let pct = Int((Double(min(srcScanned, srcEstimate)) / Double(max(srcEstimate * 2, 1))) * 100.0)
            updatePostVerifyUI(detail: "Post-verify bron: \(count) bestanden | \(last)", estimatedPercent: pct)
        }
        let srcCount = srcMap.count
        updatePostVerifyUI(detail: "Post-verify bron: \(srcCount) bestanden | klaar", estimatedPercent: 50)

        setPhase("Post-verify (doel scannen)")
        updatePostVerifyUI(detail: "Post-verify doel: starten...", estimatedPercent: 51)
        var dstMap = buildFileMap(items: items, base: dstBase) { count, last in
            dstScanned = count
            let dstEstimate = max(srcCount, max(dstScanned, 1))
            let done = srcCount + min(dstScanned, dstEstimate)
            let total = max(srcCount + dstEstimate, 1)
            let pct = Int((Double(done) / Double(total)) * 100.0)
            updatePostVerifyUI(detail: "Post-verify doel: \(count) bestanden | \(last)", estimatedPercent: pct)
        }
        var dstCount = dstMap.count
        var mismatchesInitial = diffFileMaps(src: srcMap, dst: dstMap)
        log("Post-verify counts: src \(srcCount), dst \(dstCount), mismatches \(mismatchesInitial.count)")
        if dstCount > srcCount {
            log("Post-verify: doel bevat \(dstCount - srcCount) extra bestanden; genegeerd volgens instelling")
        }

        if !mismatchesInitial.isEmpty {
            setPhase("Post-verify (timestamps herstellen)")
            let repaired = normalizeTimestampOnlyMismatches(mismatches: mismatchesInitial, srcMap: srcMap, dstMap: dstMap, dstBase: dstBase)
            if repaired.fixed > 0 || repaired.failed > 0 {
                log("Post-verify timestamp herstel: \(repaired.fixed) aangepast, \(repaired.failed) mislukt")
                updatePostVerifyUI(detail: "Post-verify timestamps hersteld: \(repaired.fixed), mislukt: \(repaired.failed)", estimatedPercent: 95)
            }
            if repaired.fixed > 0 {
                dstMap = buildFileMap(items: items, base: dstBase)
                dstCount = dstMap.count
                mismatchesInitial = diffFileMaps(src: srcMap, dst: dstMap)
                log("Post-verify na timestamp-herstel: src \(srcCount), dst \(dstCount), mismatches \(mismatchesInitial.count)")
            }
        }

        let extraText = dstCount > srcCount ? ", extra op doel \(dstCount - srcCount) genegeerd" : ""

        if mismatchesInitial.isEmpty {
            let directoryPaths = sourceDirectoryRelativePaths(items: items, srcBase: srcBase)
            if !directoryPaths.isEmpty {
                setPhase("Post-verify (mapdatums herstellen)")
                log("Post-verify mapdatumherstel gestart: \(directoryPaths.count) mappen")
                var lastDirectoryProgressUpdate = Date.distantPast
                let directoryRepair = repairDirectoryModificationDates(
                    relativePaths: directoryPaths,
                    srcBase: srcBase,
                    dstBase: dstBase,
                    shouldCancel: { self.isTransferCancelRequested() }
                ) { index, total, path in
                    let now = Date()
                    if index == 1 || index == total || now.timeIntervalSince(lastDirectoryProgressUpdate) >= 0.5 {
                        let estimatedPercent = 96 + Int((Double(index) / Double(max(total, 1))) * 4.0)
                        updatePostVerifyUI(detail: "Mapdatums herstellen: \(index)/\(total) | \(path)", estimatedPercent: estimatedPercent)
                        lastDirectoryProgressUpdate = now
                    }
                }
                for failure in directoryRepair.failures {
                    log("Post-verify mapdatumherstel mislukt: \(failure.path) | \(failure.reason)")
                    recordTransferLog(
                        status: "MAPDATUMHERSTEL MISLUKT",
                        relativePath: failure.path,
                        srcBase: srcBase,
                        dstBase: dstBase,
                        detail: failure.reason
                    )
                }
                let detail = "\(directoryRepair.repaired) mapdatums hersteld, \(directoryRepair.failures.count) mislukt"
                log("Post-verify mapdatumherstel klaar: \(detail)")
                recordTransferLog(status: "MAPDATUMHERSTEL KLAAR", relativePath: items.joined(separator: ", "), detail: detail)
                if directoryRepair.cancelled {
                    return TransferSummary(name: items.joined(separator: ", "), status: .warning("Geannuleerd tijdens mapdatumherstel"))
                }
                if !directoryRepair.failures.isEmpty {
                    return TransferSummary(
                        name: items.joined(separator: ", "),
                        status: .failed("\(directoryRepair.failures.count) mapdatums konden niet worden hersteld; bron is behouden")
                    )
                }
            }
            updatePostVerifyUI(detail: "Post-verify: bron \(srcCount), doel \(dstCount), mismatches 0\(extraText)", estimatedPercent: 100)
            if effectiveTransferOptions().deleteSourceEnabled == false {
                setPhase("Bron behouden")
                log("Opschonen overgeslagen (bron behouden): \(items.joined(separator: ", "))")
                return TransferSummary(name: items.joined(separator: ", "), status: .success)
            }
            setPhase("Opschonen")
            let errors = deleteItems(items, from: srcBase, dstBase: dstBase)
            if errors.isEmpty {
                return TransferSummary(name: items.joined(separator: ", "), status: .success)
            }
            let msg = errors.joined(separator: "\n")
            if Thread.isMainThread {
                alert("Overdracht voltooid, maar enkele items konden niet verwijderd worden:\n\(msg)")
            } else {
                DispatchQueue.main.sync {
                    self.alert("Overdracht voltooid, maar enkele items konden niet verwijderd worden:\n\(msg)")
                }
            }
            return TransferSummary(name: items.joined(separator: ", "), status: .failed("Bron niet volledig verwijderd"))
        }

        updatePostVerifyUI(detail: "Post-verify: bron \(srcCount), doel \(dstCount), mismatches \(mismatchesInitial.count)\(extraText)", estimatedPercent: 100)
        let details = buildMismatchDetails(mismatchesInitial, srcBase: srcBase, dstBase: dstBase)
        let headerText = details.isEmpty
            ? "Geen mismatch-bestanden gevonden, maar telling/timestamps wijken af."
            : "Selecteer bestanden om te overschrijven:"
        let outcome: MismatchWindowController.Result
        if Thread.isMainThread {
            let dialog = MismatchWindowController(details: details, headerText: headerText)
            outcome = dialog.runModal()
        } else {
            outcome = DispatchQueue.main.sync {
                let dialog = MismatchWindowController(details: details, headerText: headerText)
                return dialog.runModal()
            }
        }
        let outcomeStatus: TransferStatus
        switch outcome {
        case .skip:
            for detail in details where detail.canOverwrite {
                recordTransferLog(status: "NIET OVERGEZET", relativePath: detail.relPath, srcBase: srcBase, dstBase: dstBase, detail: "mismatch door gebruiker overgeslagen")
            }
            outcomeStatus = .warning("Mismatchs overgeslagen")
        case .overwrite(let selected):
            let selectedPaths = Set(selected.map { $0.relPath })
            for detail in details where detail.canOverwrite && !selectedPaths.contains(detail.relPath) {
                recordTransferLog(status: "NIET OVERGEZET", relativePath: detail.relPath, srcBase: srcBase, dstBase: dstBase, detail: "mismatch niet geselecteerd voor overschrijven")
            }
            overwriteMismatches(selected, srcBase: srcBase, dstBase: dstBase, mapName: items.first ?? "")
            outcomeStatus = .warning("Mismatchs overschreven")
        }
        if effectiveTransferOptions().deleteSourceEnabled == false {
            setPhase("Bron behouden")
            log("Opschonen overgeslagen na mismatch-afhandeling (bron behouden): \(items.joined(separator: ", "))")
            return TransferSummary(name: items.joined(separator: ", "), status: outcomeStatus)
        }
        setPhase("Opschonen")
        let errors = deleteItems(items, from: srcBase, dstBase: dstBase)
        if errors.isEmpty {
            return TransferSummary(name: items.joined(separator: ", "), status: outcomeStatus)
        }
        let msg = errors.joined(separator: "\n")
        if Thread.isMainThread {
            alert("Overdracht voltooid, maar enkele items konden niet verwijderd worden:\n\(msg)")
        } else {
            DispatchQueue.main.sync {
                self.alert("Overdracht voltooid, maar enkele items konden niet verwijderd worden:\n\(msg)")
            }
        }
        return TransferSummary(name: items.joined(separator: ", "), status: .failed("Bron niet volledig verwijderd"))
    }
}
