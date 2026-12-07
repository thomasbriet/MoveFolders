import Cocoa
import Darwin
import NetFS
import ServiceManagement

extension Controller {
    func syncProgressDetail(fromRsyncLine line: String) -> String? {
        var candidate = line.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !candidate.isEmpty else { return nil }
        let skipPrefixes = [
            "sending incremental file list",
            "sent ",
            "total size is",
            "total bytes",
            "file list size"
        ]
        if skipPrefixes.contains(where: { candidate.hasPrefix($0) }) { return nil }
        if rsyncMessageLine(candidate) { return nil }
        if candidate.range(of: #"^[0-9.,]+\s*[KMGTPE]?B\s+[0-9]+%"#, options: [.regularExpression, .caseInsensitive]) != nil {
            return nil
        }
        if candidate.hasPrefix("*deleting") {
            return candidate
        }
        if let first = candidate.first, first == ">" || first == "c" || first == "." || first == "*" {
            if let space = candidate.firstIndex(of: " ") {
                candidate = String(candidate[candidate.index(after: space)...]).trimmingCharacters(in: .whitespaces)
            }
        }
        if candidate.hasPrefix("./") { candidate.removeFirst(2) }
        return candidate.isEmpty ? nil : candidate
    }

    // rsync schrijft waarschuwingen en fouten op dezelfde stroom als bestandsnamen.
    // Zulke regels zijn geen paden; "cannot delete non-empty directory: X" leverde anders
    // een spookmap op die daarna niet te vinden was.
    func rsyncMessageLine(_ line: String) -> Bool {
        let lower = line.lowercased()
        let messagePrefixes = [
            "rsync:", "rsync error", "rsync warning", "cannot ", "skipping ",
            "io error", "file has vanished", "some files vanished", "@error"
        ]
        return messagePrefixes.contains { lower.hasPrefix($0) }
    }

    func syncItemizedEntry(from line: String) -> (code: String, path: String)? {
        let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !rsyncMessageLine(trimmed) else { return nil }
        let parts = trimmed.split(maxSplits: 1, whereSeparator: { $0.isWhitespace })
        guard parts.count == 2 else { return nil }
        let code = String(parts[0])
        let codeCharacters = Array(code)
        // Een itemize-code van rsync is richting + bestandstype + vlaggen; de breedte verschilt
        // per rsync-versie (macOS 2.6.9 gebruikt er negen, Homebrew 3.4 twaalf).
        guard codeCharacters.count >= 9, codeCharacters.count <= 14,
              codeCharacters[0] == ">" || codeCharacters[0] == "<" || codeCharacters[0] == "c" || codeCharacters[0] == "h" || codeCharacters[0] == ".",
              "fdLDS".contains(codeCharacters[1]) else { return nil }
        var path = String(parts[1]).trimmingCharacters(in: .whitespaces)
        if path == "./" { path = "." }
        else if path.hasPrefix("./") { path.removeFirst(2) }
        guard !path.isEmpty else { return nil }
        return (code, path)
    }

    func syncOutFormatEntry(from line: String) -> (code: String, path: String)? {
        let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.hasPrefix(syncItemOutFormatMarker) else { return nil }
        let payload = String(trimmed.dropFirst(syncItemOutFormatMarker.count))
        guard let separator = payload.firstIndex(of: "|") else { return nil }

        let code = String(payload[..<separator]).trimmingCharacters(in: .whitespaces)
        var path = String(payload[payload.index(after: separator)...])
        if path == "./" { path = "." }
        else if path.hasPrefix("./") { path.removeFirst(2) }
        guard !code.isEmpty, !path.isEmpty else { return nil }
        return (code, path)
    }

    func syncItemizedEntryTransfersContent(_ code: String) -> Bool {
        let characters = Array(code)
        guard characters.count >= 2, characters[1] != "d" else { return false }
        return characters[0] == ">" || characters[0] == "<" || characters[0] == "c" || characters[0] == "h"
    }

    func syncItemizedEntryIsMetadataOnly(_ code: String) -> Bool {
        let characters = Array(code)
        return characters.count >= 2 && characters[0] == "." && characters[1] != "d"
    }

    func syncItemizedEntryIsDirectory(_ code: String) -> Bool {
        let characters = Array(code)
        return characters.count >= 2 && characters[0] != "*" && characters[1] == "d"
    }

    func syncItemizedEntryHasTimeDifference(_ code: String) -> Bool {
        let characters = Array(code)
        return characters.count > 4 && characters[4] == "t"
    }

    func safeSyncPath(relativePath: String, basePath: String) -> String? {
        let trimmed = relativePath.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !trimmed.hasPrefix("/") else { return nil }
        let components = trimmed.split(separator: "/", omittingEmptySubsequences: false)
        guard !components.contains(where: { $0 == ".." }) else { return nil }
        return (basePath as NSString).appendingPathComponent(trimmed)
    }

    func directoryPathDepth(_ relativePath: String) -> Int {
        if relativePath == "." { return 0 }
        return relativePath.split(separator: "/", omittingEmptySubsequences: true).count
    }

    func affectedDirectoryPaths(relativePath: String, includePathItself: Bool) -> Set<String> {
        var cleanPath = relativePath.trimmingCharacters(in: .whitespacesAndNewlines)
        while cleanPath.hasSuffix("/") { cleanPath.removeLast() }
        guard !cleanPath.isEmpty, !cleanPath.hasPrefix("/") else { return [] }
        if cleanPath == "." { return ["."] }

        let components = cleanPath.split(separator: "/", omittingEmptySubsequences: false).map(String.init)
        guard !components.contains(".."), !components.contains("") else { return [] }
        let directoryComponentCount = includePathItself ? components.count : max(0, components.count - 1)
        var result: Set<String> = ["."]
        if directoryComponentCount > 0 {
            for count in 1...directoryComponentCount {
                result.insert(components.prefix(count).joined(separator: "/"))
            }
        }
        return result
    }

    func sourceDirectoryRelativePaths(items: [String], srcBase: String) -> [String] {
        let fm = FileManager.default
        var result = Set<String>()
        for item in items {
            if isTransferCancelRequested() { break }
            let sourceRoot = (srcBase as NSString).appendingPathComponent(item)
            guard let sourceAttributes = try? fm.attributesOfItem(atPath: sourceRoot),
                  sourceAttributes[.type] as? FileAttributeType == .typeDirectory else { continue }
            result.insert(item)
            guard let enumerator = fm.enumerator(atPath: sourceRoot) else { continue }
            for case let child as String in enumerator {
                if isTransferCancelRequested() { break }
                let childPath = (sourceRoot as NSString).appendingPathComponent(child)
                if let childAttributes = try? fm.attributesOfItem(atPath: childPath),
                   childAttributes[.type] as? FileAttributeType == .typeDirectory {
                    result.insert((item as NSString).appendingPathComponent(child))
                }
            }
        }
        return result.sorted {
            let leftDepth = directoryPathDepth($0)
            let rightDepth = directoryPathDepth($1)
            return leftDepth == rightDepth ? $0 < $1 : leftDepth > rightDepth
        }
    }

    func repairDirectoryModificationDates(
        relativePaths: [String],
        srcBase: String,
        dstBase: String,
        shouldCancel: () -> Bool,
        progress: ((Int, Int, String) -> Void)? = nil
    ) -> DirectoryTimestampRepairResult {
        let sortedPaths = Array(Set(relativePaths)).sorted {
            let leftDepth = directoryPathDepth($0)
            let rightDepth = directoryPathDepth($1)
            return leftDepth == rightDepth ? $0 < $1 : leftDepth > rightDepth
        }
        guard !sortedPaths.isEmpty else {
            return DirectoryTimestampRepairResult(repaired: 0, failures: [], cancelled: false)
        }

        let fm = FileManager.default
        var repaired = 0
        var failures: [DirectoryTimestampRepairFailure] = []
        for (index, relativePath) in sortedPaths.enumerated() {
            if shouldCancel() {
                return DirectoryTimestampRepairResult(repaired: repaired, failures: failures, cancelled: true)
            }
            progress?(index + 1, sortedPaths.count, relativePath)
            guard let sourcePath = safeSyncPath(relativePath: relativePath, basePath: srcBase),
                  let destinationPath = safeSyncPath(relativePath: relativePath, basePath: dstBase) else {
                failures.append(DirectoryTimestampRepairFailure(path: relativePath, reason: "ongeldig relatief pad"))
                continue
            }
            if sourcePathVanished(sourcePath, srcBase: srcBase) { continue }

            do {
                let sourceAttributes = try fm.attributesOfItem(atPath: sourcePath)
                let destinationAttributes = try fm.attributesOfItem(atPath: destinationPath)
                guard sourceAttributes[.type] as? FileAttributeType == .typeDirectory else {
                    failures.append(DirectoryTimestampRepairFailure(path: relativePath, reason: "bron is geen map"))
                    continue
                }
                guard destinationAttributes[.type] as? FileAttributeType == .typeDirectory else {
                    failures.append(DirectoryTimestampRepairFailure(path: relativePath, reason: "doel is geen map"))
                    continue
                }
                guard let sourceDate = sourceAttributes[.modificationDate] as? Date else {
                    failures.append(DirectoryTimestampRepairFailure(path: relativePath, reason: "bronwijzigingsdatum ontbreekt"))
                    continue
                }
                if setModificationDate(path: destinationPath, date: sourceDate) {
                    repaired += 1
                } else {
                    failures.append(DirectoryTimestampRepairFailure(path: relativePath, reason: "doelschijf hield de mapdatum niet vast"))
                }
            } catch {
                failures.append(DirectoryTimestampRepairFailure(path: relativePath, reason: error.localizedDescription))
            }
        }
        return DirectoryTimestampRepairResult(repaired: repaired, failures: failures, cancelled: false)
    }

    func syncRsyncTemporaryFileState(destinationPath: String, fileManager: FileManager) -> Bool? {
        let destinationURL = URL(fileURLWithPath: destinationPath)
        let temporaryPrefix = ".\(destinationURL.lastPathComponent)."
        do {
            let siblingNames = try fileManager.contentsOfDirectory(atPath: destinationURL.deletingLastPathComponent().path)
            return siblingNames.contains { name in
                name.hasPrefix(temporaryPrefix) && name.count > temporaryPrefix.count
            }
        } catch {
            return nil
        }
    }

    func repairSyncModificationDate(
        relativePath: String,
        srcBase: String,
        dstBase: String,
        waitForRsyncFinalization: Bool = false,
        keepWaiting: (() -> Bool)? = nil
    ) -> SyncTimestampRepairOutcome {
        guard let sourcePath = safeSyncPath(relativePath: relativePath, basePath: srcBase),
              let destinationPath = safeSyncPath(relativePath: relativePath, basePath: dstBase) else {
            return .failed("ongeldig relatief pad")
        }
        if sourcePathVanished(sourcePath, srcBase: srcBase) { return .skipped }

        let fm = FileManager.default
        do {
            let sourceAttributes = try fm.attributesOfItem(atPath: sourcePath)
            guard sourceAttributes[.type] as? FileAttributeType == .typeRegular else { return .skipped }
            guard let sourceSize = sourceAttributes[.size] as? NSNumber else {
                return .failed("bronbestandsgrootte ontbreekt")
            }
            guard let sourceDate = sourceAttributes[.modificationDate] as? Date else {
                return .failed("bronwijzigingsdatum ontbreekt")
            }

            let finalizationDeadline = Date().addingTimeInterval(waitForRsyncFinalization ? 15 : 0)
            var destinationReady = false
            var lastReason = "doelbestand is nog niet beschikbaar"
            repeat {
                do {
                    let destinationAttributes = try fm.attributesOfItem(atPath: destinationPath)
                    if destinationAttributes[.type] as? FileAttributeType != .typeRegular {
                        lastReason = "doel is geen regulier bestand"
                    } else if let destinationSize = destinationAttributes[.size] as? NSNumber,
                              destinationSize.uint64Value == sourceSize.uint64Value {
                        if waitForRsyncFinalization {
                            switch syncRsyncTemporaryFileState(destinationPath: destinationPath, fileManager: fm) {
                            case .some(true):
                                lastReason = "rsync is het doelbestand nog aan het afronden"
                            case .some(false):
                                destinationReady = true
                            case .none:
                                lastReason = "tijdelijke rsync-status kon niet worden gelezen"
                            }
                        } else {
                            destinationReady = true
                        }
                    } else {
                        lastReason = "bestandsgrootte verschilt; datum niet aangepast"
                    }
                } catch {
                    lastReason = error.localizedDescription
                }

                if !destinationReady && waitForRsyncFinalization && Date() < finalizationDeadline && keepWaiting?() != false {
                    Thread.sleep(forTimeInterval: 0.1)
                }
            } while !destinationReady && waitForRsyncFinalization && Date() < finalizationDeadline && keepWaiting?() != false

            guard destinationReady else { return .failed(lastReason) }
            try fm.setAttributes([.modificationDate: sourceDate], ofItemAtPath: destinationPath)
            let verifiedAttributes = try fm.attributesOfItem(atPath: destinationPath)
            guard let destinationDate = verifiedAttributes[.modificationDate] as? Date,
                  abs(destinationDate.timeIntervalSince(sourceDate)) <= timeTolerance else {
                return .failed("doelschijf hield de wijzigingsdatum niet vast")
            }
            return .repaired
        } catch {
            return .failed(error.localizedDescription)
        }
    }

    func recordSyncTimestampRepairFailure(path: String, reason: String, srcBase: String, dstBase: String, profile: SyncProfile) {
        log("Sync datumherstel mislukt: \(profile.name) | \(path) | \(reason)")
        recordTransferLog(
            status: "SYNC DATUMHERSTEL MISLUKT",
            relativePath: path,
            srcBase: srcBase,
            dstBase: dstBase,
            detail: reason
        )
    }

    func repairSyncModificationDates(relativePaths: [String], srcBase: String, dstBase: String, profile: SyncProfile) -> SyncTimestampRepairResult {
        guard !relativePaths.isEmpty else {
            return SyncTimestampRepairResult(repaired: 0, failed: 0, cancelled: false)
        }

        var repaired = 0
        var failed = 0
        var lastProgressUpdate = Date.distantPast
        let total = relativePaths.count

        log("Sync datumherstel gestart: \(profile.name) | \(total) overgezette items controleren")
        for (index, relativePath) in relativePaths.enumerated() {
            if syncCancellationRequested(for: profile.id) {
                return SyncTimestampRepairResult(repaired: repaired, failed: failed, cancelled: true)
            }

            let now = Date()
            if index == 0 || index + 1 == total || now.timeIntervalSince(lastProgressUpdate) >= 0.5 {
                updateSyncProgress(profileId: profile.id, detail: "Datums herstellen: \(index + 1)/\(total)")
                lastProgressUpdate = now
            }

            switch repairSyncModificationDate(relativePath: relativePath, srcBase: srcBase, dstBase: dstBase) {
            case .repaired:
                repaired += 1
            case .skipped:
                continue
            case .failed(let reason):
                failed += 1
                recordSyncTimestampRepairFailure(path: relativePath, reason: reason, srcBase: srcBase, dstBase: dstBase, profile: profile)
            }
        }

        let detail = "\(repaired) wijzigingsdatums hersteld, \(failed) mislukt"
        log("Sync datumherstel klaar: \(profile.name) | \(detail)")
        recordTransferLog(status: "SYNC DATUMHERSTEL KLAAR", relativePath: profile.name, detail: detail)
        return SyncTimestampRepairResult(repaired: repaired, failed: failed, cancelled: false)
    }

    func startSyncRun(profile: SyncProfile, manual: Bool) {
        guard markSyncProfileRunning(profile.id, automatic: !manual) else {
            if manual { alert("Dit sync-profiel draait al.") }
            return
        }
        _ = syncStateQueue.sync { syncProfileIdsInterruptedByTransfer.remove(profile.id) }
        resetSyncProgress(profile: profile)
        updateSyncProfile(id: profile.id) { item in
            item.lastStatus = "Bezig..."
        }
        DispatchQueue.global(qos: .utility).async {
            self.runSyncProfile(profile, manual: manual)
        }
    }

    func runSyncProfile(_ profile: SyncProfile, manual: Bool) {
        defer {
            clearSyncExecutionState(profileId: profile.id)
            unmarkSyncProfileRunning(profile.id)
        }
        log("Sync start: \(profile.name) | \(profile.srcPath) -> \(profile.dstPath)")
        recordTransferLog(status: "SYNC GESTART", relativePath: profile.name, detail: "Folder A: \(profile.srcPath) | Folder B: \(profile.dstPath)")
        if syncCancellationRequested(for: profile.id) {
            finishCancelledSync(profile)
            return
        }
        let fm = FileManager.default
        let srcPath = normalizePath(profile.srcPath)
        let dstPath = normalizePath(profile.dstPath)
        var isDir: ObjCBool = false
        guard fm.fileExists(atPath: srcPath, isDirectory: &isDir), isDir.boolValue else {
            if syncCancellationRequested(for: profile.id) {
                finishCancelledSync(profile)
                return
            }
            if syncAutoReconnectEnabled(for: profile) {
                showSyncWaiting(profile: profile, status: syncWaitingStatus(for: profile))
                _ = attemptNetworkReconnect(for: profile, force: false)
                return
            }
            finishSyncProfile(profile, success: false, status: "Folder A bestaat niet of is niet gekoppeld: \(srcPath)")
            return
        }
        var dstIsDir: ObjCBool = false
        guard fm.fileExists(atPath: dstPath, isDirectory: &dstIsDir), dstIsDir.boolValue else {
            if syncCancellationRequested(for: profile.id) {
                finishCancelledSync(profile)
                return
            }
            if syncAutoReconnectEnabled(for: profile) {
                showSyncWaiting(profile: profile, status: syncWaitingStatus(for: profile))
                _ = attemptNetworkReconnect(for: profile, force: false)
                return
            }
            finishSyncProfile(profile, success: false, status: "Folder B bestaat niet of is niet gekoppeld: \(dstPath)")
            return
        }
        guard fm.isWritableFile(atPath: dstPath) else {
            if syncCancellationRequested(for: profile.id) {
                finishCancelledSync(profile)
                return
            }
            finishSyncProfile(profile, success: false, status: "Geen schrijfrechten op Folder B: \(dstPath)")
            return
        }
        if syncCancellationRequested(for: profile.id) {
            finishCancelledSync(profile)
            return
        }

        let sfmPreparation = prepareSyncSFMCompatibility(srcBase: srcPath, profile: profile)
        if sfmPreparation.cancelled || syncCancellationRequested(for: profile.id) {
            finishCancelledSync(profile)
            return
        }
        let sfmTransfer = synchronizeSFMPaths(
            preparation: sfmPreparation,
            srcBase: srcPath,
            dstBase: dstPath,
            profile: profile
        )
        if sfmTransfer.cancelled || syncCancellationRequested(for: profile.id) {
            finishCancelledSync(profile)
            return
        }
        for failure in sfmTransfer.failures {
            log("Sync SFM-naam mislukt: \(profile.name) | \(failure)")
            recordTransferLog(status: "SYNC SFM MISLUKT", relativePath: profile.name, detail: failure)
        }
        if !sfmPreparation.paths.isEmpty {
            log("Sync SFM-naamcontrole: \(profile.name) | \(sfmTransfer.copied) overgezet, \(sfmTransfer.skipped) gelijk, \(sfmTransfer.deleted) verwijderd, \(sfmTransfer.failures.count) mislukt")
        }

        let srcArg = srcPath.hasSuffix("/") ? srcPath : "\(srcPath)/"
        let dstArg = dstPath.hasSuffix("/") ? dstPath : "\(dstPath)/"
        let repairsTimestampsImmediately = rsyncConfig.supportsOutFormat
        var flags = rsyncFlags(
            includePartial: true,
            includeItemize: !repairsTimestampsImmediately,
            includeProgress: true,
            includeStats: true,
            includeXattrs: profile.copyXattrs,
            includePermissions: false,
            includeDelete: profile.deleteExtra
        )
        if repairsTimestampsImmediately {
            flags += " --out-format='\(syncItemOutFormatMarker)%i|%n'"
            log("Sync \(profile.name): wijzigingsdatums worden direct na ieder afgerond bestand hersteld")
        } else {
            log("Sync \(profile.name): rsync mist --out-format; datumherstel volgt na de volledige opdracht")
        }
        flags += " \(syncTransientLockFilterFlags())"
        log("Sync \(profile.name): tijdelijke InDesign-lockbestanden (.idlk) worden overgeslagen")
        let sfmFilterFlags = syncSFMFilterFlags(roots: sfmPreparation.roots)
        if !sfmFilterFlags.isEmpty {
            flags += " \(sfmFilterFlags)"
            log("Sync \(profile.name): \(sfmPreparation.roots.count) SFM-naampad(en) apart beschermd")
        }
        if let unicodeNormalizationFlag = syncUnicodeNormalizationFlag(forDestinationPath: dstPath) {
            flags += " \(unicodeNormalizationFlag)"
            log("Sync \(profile.name): Unicode-normalisatie voor netwerkschijf ingeschakeld (UTF-8 -> UTF-8-MAC)")
        } else if networkMountInfo(forPath: dstPath) != nil && !rsyncConfig.supportsIconv {
            log("Sync \(profile.name): Unicode-normalisatie niet beschikbaar in \(rsyncPath)")
        }
        let cmd = "\(shellQuote(rsyncPath)) \(flags) \(shellQuote(srcArg)) \(shellQuote(dstArg))"
        let countQueue = DispatchQueue(label: "MoveFolders.sync.count.\(profile.id)")
        var transferred = 0
        var deleted = 0
        var metadataOnly = 0
        var timestampRepaired = 0
        var pendingTimestampPaths: [String] = []
        var loggedSyncPaths: Set<String> = []
        var transferredPaths: [String] = []
        var affectedDirectoryPathSet = sfmTransfer.affectedDirectories
        var discoveredSFMPaths: Set<String> = []
        var pendingSyncEntry: (code: String, path: String)?
        // Het wachten op rsync-afronding gebeurt op een eigen wachtrij. Zou de uitvoerlezer zelf wachten,
        // dan loopt de pijp vol, blijft rsync staan en haalt ieder volgend bestand de time-out van 15 s.
        let timestampRepairQueue = DispatchQueue(label: "MoveFolders.sync.timestamps.\(profile.id)")
        var rsyncExited = false

        func repairTimestampAfterFinalization(_ path: String) {
            timestampRepairQueue.async {
                switch self.repairSyncModificationDate(
                    relativePath: path,
                    srcBase: srcPath,
                    dstBase: dstPath,
                    waitForRsyncFinalization: true,
                    keepWaiting: { !countQueue.sync { rsyncExited } }
                ) {
                case .repaired:
                    countQueue.sync { timestampRepaired += 1 }
                case .skipped:
                    break
                case .failed(let reason):
                    countQueue.sync { pendingTimestampPaths.append(path) }
                    self.log("Sync datumherstel uitgesteld tot na rsync: \(profile.name) | \(path) | \(reason)")
                }
            }
        }

        func finalizePendingSyncEntry() {
            let entry = countQueue.sync { () -> (code: String, path: String)? in
                let entry = pendingSyncEntry
                pendingSyncEntry = nil
                return entry
            }
            guard let entry else { return }

            if self.syncItemizedEntryTransfersContent(entry.code) {
                let shouldProcess = countQueue.sync { () -> Bool in
                    let inserted = loggedSyncPaths.insert("copy:\(entry.path)").inserted
                    if inserted { transferred += 1 }
                    return inserted
                }
                guard shouldProcess else { return }
                self.recordTransferLog(status: "SYNC OVERGEZET", relativePath: entry.path, srcBase: srcPath, dstBase: dstPath, detail: "profiel: \(profile.name) | rsync: \(entry.code)")
                repairTimestampAfterFinalization(entry.path)
            } else if self.syncItemizedEntryIsMetadataOnly(entry.code) {
                let shouldProcess = countQueue.sync { () -> Bool in
                    let inserted = loggedSyncPaths.insert("metadata:\(entry.path)").inserted
                    if inserted { metadataOnly += 1 }
                    return inserted
                }
                guard shouldProcess else { return }
                self.recordTransferLog(status: "SYNC NIET OVERGEZET", relativePath: entry.path, srcBase: srcPath, dstBase: dstPath, detail: "inhoud was al gelijk; alleen metadata/attributen weken af | rsync: \(entry.code)")
                if self.syncItemizedEntryHasTimeDifference(entry.code) {
                    repairTimestampAfterFinalization(entry.path)
                }
            }
        }

        let result = runCommandStreaming(
            cmd,
            timeout: nil,
            killGrace: commandKillGrace,
            processStarted: { process in
                self.registerActiveSyncProcess(process, profileId: profile.id)
            },
            processFinished: { process in
                self.unregisterActiveSyncProcess(process, profileId: profile.id)
            }
        ) { line in
            let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { return }
            if let currentEntry = self.syncOutFormatEntry(from: trimmed) {
                if self.pathContainsSFMCharacter(currentEntry.path) {
                    _ = countQueue.sync { discoveredSFMPaths.insert(currentEntry.path) }
                }
                let directoryPaths = self.affectedDirectoryPaths(
                    relativePath: currentEntry.path,
                    includePathItself: self.syncItemizedEntryIsDirectory(currentEntry.code)
                )
                countQueue.sync { affectedDirectoryPathSet.formUnion(directoryPaths) }
                if self.syncItemizedEntryTransfersContent(currentEntry.code) || self.syncItemizedEntryIsMetadataOnly(currentEntry.code) {
                    self.updateSyncProgress(profileId: profile.id, detail: currentEntry.path)
                } else if currentEntry.code == "*deleting" {
                    self.updateSyncProgress(profileId: profile.id, detail: "Verwijderen: \(currentEntry.path)")
                }

                finalizePendingSyncEntry()
                if currentEntry.code == "*deleting" {
                    let shouldLog = countQueue.sync { () -> Bool in
                        let inserted = loggedSyncPaths.insert("delete:\(currentEntry.path)").inserted
                        if inserted { deleted += 1 }
                        return inserted
                    }
                    if shouldLog {
                        self.recordTransferLog(status: "SYNC VERWIJDERD", relativePath: currentEntry.path, dstBase: dstPath, detail: "profiel: \(profile.name)")
                    }
                } else if self.syncItemizedEntryTransfersContent(currentEntry.code) || self.syncItemizedEntryIsMetadataOnly(currentEntry.code) {
                    countQueue.sync { pendingSyncEntry = currentEntry }
                }
                self.log("Sync \(profile.name): \(trimmed)")
                return
            } else if trimmed.hasPrefix("*deleting") {
                countQueue.sync { deleted += 1 }
                if let path = self.syncProgressDetail(fromRsyncLine: trimmed) {
                    let cleanPath = path.replacingOccurrences(of: "*deleting", with: "").trimmingCharacters(in: .whitespaces)
                    let directoryPaths = self.affectedDirectoryPaths(relativePath: cleanPath, includePathItself: false)
                    countQueue.sync { affectedDirectoryPathSet.formUnion(directoryPaths) }
                    let shouldLog = countQueue.sync { loggedSyncPaths.insert("delete:\(cleanPath)").inserted }
                    if shouldLog {
                        self.recordTransferLog(status: "SYNC VERWIJDERD", relativePath: cleanPath, dstBase: dstPath, detail: "profiel: \(profile.name)")
                    }
                }
            } else if let entry = self.syncItemizedEntry(from: trimmed) {
                if self.pathContainsSFMCharacter(entry.path) {
                    _ = countQueue.sync { discoveredSFMPaths.insert(entry.path) }
                }
                let directoryPaths = self.affectedDirectoryPaths(
                    relativePath: entry.path,
                    includePathItself: self.syncItemizedEntryIsDirectory(entry.code)
                )
                countQueue.sync { affectedDirectoryPathSet.formUnion(directoryPaths) }
                if self.syncItemizedEntryTransfersContent(entry.code) {
                    let shouldLog = countQueue.sync { () -> Bool in
                        transferred += 1
                        let inserted = loggedSyncPaths.insert("copy:\(entry.path)").inserted
                        if inserted, !repairsTimestampsImmediately { transferredPaths.append(entry.path) }
                        return inserted
                    }
                    if shouldLog {
                        self.recordTransferLog(status: "SYNC OVERGEZET", relativePath: entry.path, srcBase: srcPath, dstBase: dstPath, detail: "profiel: \(profile.name) | rsync: \(entry.code)")
                    }
                } else if self.syncItemizedEntryIsMetadataOnly(entry.code) {
                    countQueue.sync { metadataOnly += 1 }
                    let shouldLog = countQueue.sync { loggedSyncPaths.insert("metadata:\(entry.path)").inserted }
                    if shouldLog {
                        self.recordTransferLog(status: "SYNC NIET OVERGEZET", relativePath: entry.path, srcBase: srcPath, dstBase: dstPath, detail: "inhoud was al gelijk; alleen metadata/attributen weken af | rsync: \(entry.code)")
                    }
                }
            }
            let metrics = self.rsyncProgressMetrics(from: trimmed)
            if let metrics {
                let overallPercent = self.rsyncOverallProgressPercent(
                    rawPercent: metrics.percent,
                    toCheck: metrics.toCheck,
                    supportsOverallProgress: self.rsyncConfig.supportsInfo
                )
                self.updateSyncProgress(profileId: profile.id, percent: overallPercent, speed: metrics.speed, eta: metrics.eta)
            }
            if metrics == nil, let detail = self.syncProgressDetail(fromRsyncLine: trimmed) {
                self.updateSyncProgress(profileId: profile.id, detail: detail)
            }
            self.log("Sync \(profile.name): \(trimmed)")
        }

        if result.exitCode == 0,
           !result.timedOut,
           !syncCancellationRequested(for: profile.id) {
            finalizePendingSyncEntry()
        } else {
            countQueue.sync { pendingSyncEntry = nil }
        }
        // rsync is klaar: openstaande datumherstellingen wachten niet meer en worden eerst afgerond.
        countQueue.sync { rsyncExited = true }
        timestampRepairQueue.sync {}
        let snapshot = countQueue.sync {
            (transferred, deleted, metadataOnly, transferredPaths, timestampRepaired, pendingTimestampPaths, Array(affectedDirectoryPathSet), discoveredSFMPaths)
        }
        let rsyncFailureDetails = result.exitCode == 0
            ? []
            : syncRsyncFailureDetails(from: result.output)
        if !rsyncFailureDetails.isEmpty && !syncCancellationRequested(for: profile.id) {
            for (index, detail) in rsyncFailureDetails.enumerated() {
                recordTransferLog(
                    status: "SYNC RSYNC FOUT",
                    relativePath: profile.name,
                    detail: "\(index + 1)/\(rsyncFailureDetails.count) | \(detail)"
                )
            }
        }
        if !snapshot.7.isEmpty {
            updateSyncSFMCompatibilityState(profileId: profile.id, discoveredPaths: snapshot.7, markScanned: false)
            log("Sync \(profile.name): \(snapshot.7.count) nieuw(e) SFM-pad(en) onthouden voor volgende runs")
        }
        var timestampRepair = SyncTimestampRepairResult(repaired: snapshot.4, failed: 0, cancelled: false)
        if !repairsTimestampsImmediately, !syncCancellationRequested(for: profile.id), !result.timedOut {
            timestampRepair = repairSyncModificationDates(
                relativePaths: snapshot.3,
                srcBase: srcPath,
                dstBase: dstPath,
                profile: profile
            )
        } else if repairsTimestampsImmediately,
                  !snapshot.5.isEmpty,
                  !syncCancellationRequested(for: profile.id),
                  !result.timedOut {
            let delayedRepair = repairSyncModificationDates(
                relativePaths: snapshot.5,
                srcBase: srcPath,
                dstBase: dstPath,
                profile: profile
            )
            timestampRepair.repaired += delayedRepair.repaired
            timestampRepair.failed += delayedRepair.failed
            timestampRepair.cancelled = delayedRepair.cancelled
        } else if repairsTimestampsImmediately && !snapshot.5.isEmpty {
            let detail = "\(snapshot.5.count) nog niet afgeronde datumreparaties worden bij de volgende sync opnieuw gecontroleerd"
            log("Sync datumherstel onderbroken: \(profile.name) | \(detail)")
            recordTransferLog(status: "SYNC DATUMHERSTEL UITGESTELD", relativePath: profile.name, detail: detail)
        }
        if repairsTimestampsImmediately && (timestampRepair.repaired > 0 || timestampRepair.failed > 0) {
            let detail = "\(timestampRepair.repaired) wijzigingsdatums direct hersteld, \(timestampRepair.failed) mislukt"
            log("Sync direct datumherstel klaar: \(profile.name) | \(detail)")
            recordTransferLog(status: "SYNC DATUMHERSTEL KLAAR", relativePath: profile.name, detail: detail)
        }

        var directoryTimestampRepair = DirectoryTimestampRepairResult(repaired: 0, failures: [], cancelled: false)
        if result.exitCode == 0,
           !result.timedOut,
           !syncCancellationRequested(for: profile.id),
           !timestampRepair.cancelled,
           !snapshot.6.isEmpty {
            var lastDirectoryProgressUpdate = Date.distantPast
            log("Sync mapdatumherstel gestart: \(profile.name) | \(snapshot.6.count) mappen")
            directoryTimestampRepair = repairDirectoryModificationDates(
                relativePaths: snapshot.6,
                srcBase: srcPath,
                dstBase: dstPath,
                shouldCancel: { self.syncCancellationRequested(for: profile.id) }
            ) { index, total, path in
                let now = Date()
                if index == 1 || index == total || now.timeIntervalSince(lastDirectoryProgressUpdate) >= 0.5 {
                    self.updateSyncProgress(profileId: profile.id, detail: "Mapdatums herstellen: \(index)/\(total) | \(path)")
                    lastDirectoryProgressUpdate = now
                }
            }
            for failure in directoryTimestampRepair.failures {
                log("Sync mapdatumherstel mislukt: \(profile.name) | \(failure.path) | \(failure.reason)")
                recordTransferLog(
                    status: "SYNC MAPDATUMHERSTEL MISLUKT",
                    relativePath: failure.path,
                    srcBase: srcPath,
                    dstBase: dstPath,
                    detail: failure.reason
                )
            }
            let detail = "\(directoryTimestampRepair.repaired) mapdatums hersteld, \(directoryTimestampRepair.failures.count) mislukt"
            log("Sync mapdatumherstel klaar: \(profile.name) | \(detail)")
            recordTransferLog(status: "SYNC MAPDATUMHERSTEL KLAAR", relativePath: profile.name, detail: detail)
        }

        if syncCancellationRequested(for: profile.id) || timestampRepair.cancelled || directoryTimestampRepair.cancelled {
            finishCancelledSync(profile)
        } else if result.exitCode == 0 && result.timedOut == false {
            var status = snapshot.0 == 0 && snapshot.1 == 0 ? "OK: niets overgezet" : "OK: \(snapshot.0) bestanden overgezet"
            if snapshot.1 > 0 { status += ", \(snapshot.1) verwijderd" }
            if sfmTransfer.copied > 0 { status += " | \(sfmTransfer.copied) SMB-naambestanden overgezet" }
            if sfmTransfer.skipped > 0 { status += " | \(sfmTransfer.skipped) SMB-naambestanden gelijk" }
            if sfmTransfer.deleted > 0 { status += " | \(sfmTransfer.deleted) SMB-naambestanden verwijderd" }
            if timestampRepair.repaired > 0 { status += " | \(timestampRepair.repaired) wijzigingsdatums hersteld" }
            if directoryTimestampRepair.repaired > 0 { status += " | \(directoryTimestampRepair.repaired) mapdatums hersteld" }
            if snapshot.2 > 0 { status += " | \(snapshot.2) alleen metadata/attributen (inhoud overgeslagen)" }
            if timestampRepair.failed > 0 || !directoryTimestampRepair.failures.isEmpty || !sfmTransfer.failures.isEmpty {
                if !sfmTransfer.failures.isEmpty {
                    status += " | Fout: \(sfmTransfer.failures.count) SMB-naampaden mislukt"
                }
                if timestampRepair.failed > 0 {
                    status += " | Fout: \(timestampRepair.failed) bestandsdatums konden niet worden hersteld"
                }
                if !directoryTimestampRepair.failures.isEmpty {
                    status += " | Fout: \(directoryTimestampRepair.failures.count) mapdatums konden niet worden hersteld"
                }
                finishSyncProfile(profile, success: false, status: status)
            } else {
                finishSyncProfile(profile, success: true, status: status)
            }
        } else {
            let timeoutText = result.timedOut ? " timeout" : ""
            var status = "Fout: rsync code \(result.exitCode)\(timeoutText)"
            if let firstFailure = rsyncFailureDetails.first {
                status += " | \(String(firstFailure.prefix(350)))"
            }
            if !sfmTransfer.failures.isEmpty { status += " | \(sfmTransfer.failures.count) SMB-naampaden mislukt" }
            if timestampRepair.repaired > 0 { status += " | \(timestampRepair.repaired) wijzigingsdatums alsnog hersteld" }
            if timestampRepair.failed > 0 { status += " | \(timestampRepair.failed) datumreparaties mislukt" }
            finishSyncProfile(profile, success: false, status: status)
        }
    }

    func finishCancelledSync(_ profile: SyncProfile) {
        if syncProfileWasInterruptedByTransfer(profile.id) {
            finishSyncProfile(
                profile,
                success: false,
                status: "Onderbroken voor overdracht; start opnieuw zodra die klaar is",
                countAsFailure: false,
                transferLogStatus: "SYNC ONDERBROKEN VOOR OVERDRACHT"
            )
            return
        }
        finishSyncProfile(
            profile,
            success: false,
            status: "Geannuleerd door gebruiker",
            countAsFailure: false,
            transferLogStatus: "SYNC GEANNULEERD"
        )
    }

    func finishSyncProfile(_ profile: SyncProfile, success: Bool, status: String, countAsFailure: Bool = true, transferLogStatus: String? = nil) {
        log("Sync klaar: \(profile.name) | \(status)")
        recordTransferLog(status: transferLogStatus ?? (success ? "SYNC KLAAR" : "SYNC MISLUKT"), relativePath: profile.name, detail: status)
        finishSyncProgress(profileId: profile.id, profileName: profile.name, status: status, success: success)
        updateSyncProfile(id: profile.id) { item in
            item.lastRunAt = Date()
            item.lastStatus = status
            if success {
                item.consecutiveFailures = 0
            } else if countAsFailure {
                item.consecutiveFailures += 1
            }
            item.updatedAt = Date()
        }
    }
}
