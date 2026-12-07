import Cocoa
import Darwin
import NetFS
import ServiceManagement

extension Controller {
    enum DestinationStatus { case missing, empty, hasContent, notDirectory }

    func destinationStatus(path: String) -> DestinationStatus {
        let fm = FileManager.default
        var isDir: ObjCBool = false
        if !fm.fileExists(atPath: path, isDirectory: &isDir) { return .missing }
        if !isDir.boolValue { return .notDirectory }
        if let items = try? fm.contentsOfDirectory(atPath: path) {
            let hasContent = items.contains { !$0.hasPrefix(".") && $0 != ".DS_Store" }
            return hasContent ? .hasContent : .empty
        }
        return .hasContent
    }

    func confirmDeletion(items: [String], basePath: String) -> Bool {
        guard !items.isEmpty else { return false }
        let summary = items.prefix(5).joined(separator: ", ") + (items.count > 5 ? " … (+\(items.count - 5) meer)" : "")
        let alert = NSAlert()
        alert.messageText = "Verwijder bronitems?"
        alert.informativeText = "Wil je de bron verwijderen na succesvolle overdracht?\nBasis: \(basePath)\nItems: \(summary)"
        alert.addButton(withTitle: "Verwijder")
        alert.addButton(withTitle: "Behoud")
        let resp = alert.runModal()
        return resp == .alertFirstButtonReturn
    }

    struct ImmutableSourcePath {
        let absolutePath: String
        let displayPath: String
        let isSystemImmutable: Bool
    }

    func immutableFlags(atPath path: String) -> (user: Bool, system: Bool)? {
        var fileStat = stat()
        let status = path.withCString { pointer in
            Darwin.lstat(pointer, &fileStat)
        }
        guard status == 0 else { return nil }
        return (
            user: (fileStat.st_flags & UInt32(UF_IMMUTABLE)) != 0,
            system: (fileStat.st_flags & UInt32(SF_IMMUTABLE)) != 0
        )
    }

    func immutableSourcePaths(itemName: String, rootPath: String, fileManager: FileManager) -> [ImmutableSourcePath] {
        var result: [ImmutableSourcePath] = []

        func inspect(path: String, relativePath: String) {
            guard let flags = immutableFlags(atPath: path), flags.user || flags.system else { return }
            let displayPath = relativePath.isEmpty ? itemName : "\(itemName)/\(relativePath)"
            result.append(
                ImmutableSourcePath(
                    absolutePath: path,
                    displayPath: displayPath,
                    isSystemImmutable: flags.system
                )
            )
        }

        inspect(path: rootPath, relativePath: "")
        var isDirectory: ObjCBool = false
        guard fileManager.fileExists(atPath: rootPath, isDirectory: &isDirectory), isDirectory.boolValue,
              let enumerator = fileManager.enumerator(atPath: rootPath) else {
            return result
        }

        for case let relativePath as String in enumerator {
            let path = (rootPath as NSString).appendingPathComponent(relativePath)
            inspect(path: path, relativePath: relativePath)
        }
        return result
    }

    func promptToUnlockImmutableSources(itemName: String, paths: [ImmutableSourcePath]) -> Bool {
        let showAlert = {
            let count = paths.count
            let noun = count == 1 ? "bronitem is" : "bronitems zijn"
            let shownPaths = paths.prefix(8).map { path in
                let suffix = path.isSystemImmutable ? " (systeemvergrendeld)" : ""
                return "• \(path.displayPath)\(suffix)"
            }.joined(separator: "\n")
            let remaining = count > 8 ? "\n• … (+\(count - 8) meer)" : ""
            let systemWarning = paths.contains(where: { $0.isSystemImmutable })
                ? "\n\nSysteemvergrendelde items kunnen mogelijk niet zonder beheerdersrechten worden ontgrendeld."
                : ""

            let alert = NSAlert()
            alert.alertStyle = .warning
            alert.messageText = "Vergrendelde bronbestanden gevonden"
            alert.informativeText = "In ‘\(itemName)’ \(noun) door macOS vergrendeld. Daardoor kan de bronmap niet volledig worden verwijderd.\n\nWil je de vergrendeling verwijderen en daarna de bronmap verwijderen? De kopie op het doel wordt niet aangepast.\n\n\(shownPaths)\(remaining)\(systemWarning)"
            alert.addButton(withTitle: "Ontgrendel en verwijder")
            let keepButton = alert.addButton(withTitle: "Behoud bronmap")
            keepButton.keyEquivalent = "\u{1b}"
            return alert.runModal() == .alertFirstButtonReturn
        }

        if Thread.isMainThread { return showAlert() }
        return DispatchQueue.main.sync { showAlert() }
    }

    func unlockImmutableSources(_ paths: [ImmutableSourcePath], fileManager: FileManager) -> [String] {
        var failures: [String] = []
        let shallowestFirst = paths.sorted {
            ($0.absolutePath as NSString).pathComponents.count < ($1.absolutePath as NSString).pathComponents.count
        }

        for path in shallowestFirst {
            do {
                try fileManager.setAttributes([.immutable: false], ofItemAtPath: path.absolutePath)
                if let flags = immutableFlags(atPath: path.absolutePath), flags.user || flags.system {
                    failures.append("\(path.displayPath): blijft vergrendeld")
                }
            } catch {
                failures.append("\(path.displayPath): \(error.localizedDescription)")
            }
        }
        return failures
    }

    // Mappen zonder schrijfrecht voor de eigenaar; hun inhoud kan niet worden verwijderd.
    func readOnlySourceDirectories(rootPath: String, fileManager: FileManager) -> [String] {
        func isReadOnlyDirectory(_ path: String) -> Bool {
            var isDirectory: ObjCBool = false
            guard fileManager.fileExists(atPath: path, isDirectory: &isDirectory), isDirectory.boolValue else { return false }
            guard let attributes = try? fileManager.attributesOfItem(atPath: path),
                  let permissions = attributes[.posixPermissions] as? NSNumber else { return false }
            return (permissions.uint16Value & UInt16(S_IWUSR)) == 0
        }

        var result: [String] = []
        if isReadOnlyDirectory(rootPath) { result.append(rootPath) }
        guard let enumerator = fileManager.enumerator(atPath: rootPath) else { return result }
        for case let relativePath as String in enumerator {
            let path = (rootPath as NSString).appendingPathComponent(relativePath)
            if isReadOnlyDirectory(path) { result.append(path) }
        }
        return result
    }

    func makeDirectoriesWritable(_ paths: [String], fileManager: FileManager) -> [String] {
        var failures: [String] = []
        // Van buiten naar binnen, zodat een bovenliggende map eerst weer schrijfbaar is.
        let shallowestFirst = paths.sorted {
            ($0 as NSString).pathComponents.count < ($1 as NSString).pathComponents.count
        }
        for path in shallowestFirst {
            do {
                let attributes = try fileManager.attributesOfItem(atPath: path)
                let current = (attributes[.posixPermissions] as? NSNumber)?.uint16Value ?? 0
                let updated = current | UInt16(S_IWUSR)
                try fileManager.setAttributes([.posixPermissions: NSNumber(value: updated)], ofItemAtPath: path)
                log("Schrijfrecht hersteld: \(path)")
            } catch {
                let ns = error as NSError
                failures.append("\(path): \(error.localizedDescription) [\(ns.domain):\(ns.code)]")
            }
        }
        return failures
    }

    // Vergeet bronnen die intussen zelf zijn opgeruimd of verplaatst.
    func currentPendingSourceCleanups() -> [PendingSourceCleanup] {
        pendingCleanupCollectQueue.sync {
            pendingSourceCleanups.removeAll { cleanup in
                let path = (cleanup.srcBase as NSString).appendingPathComponent(cleanup.itemName)
                return !FileManager.default.fileExists(atPath: path)
            }
            return pendingSourceCleanups
        }
    }

    func registerPendingSourceCleanup(_ cleanup: PendingSourceCleanup) {
        pendingCleanupCollectQueue.sync {
            pendingSourceCleanups.removeAll { $0.itemName == cleanup.itemName && $0.srcBase == cleanup.srcBase }
            pendingSourceCleanups.append(cleanup)
        }
    }

    func deleteItems(_ items: [String], from basePath: String, dstBase: String) -> [String] {
        func isPermissionDeleteError(_ error: Error) -> Bool {
            let ns = error as NSError
            if ns.domain == NSPOSIXErrorDomain && (ns.code == Int(EACCES) || ns.code == Int(EPERM)) { return true }
            if let underlying = ns.userInfo[NSUnderlyingErrorKey] as? NSError {
                if underlying.domain == NSPOSIXErrorDomain && (underlying.code == Int(EACCES) || underlying.code == Int(EPERM)) { return true }
            }
            return false
        }

        func isResourceBusyDeleteError(_ error: Error) -> Bool {
            let ns = error as NSError
            if ns.domain == NSPOSIXErrorDomain && ns.code == Int(EBUSY) { return true }
            if let underlying = ns.userInfo[NSUnderlyingErrorKey] as? NSError {
                if underlying.domain == NSPOSIXErrorDomain && underlying.code == Int(EBUSY) { return true }
            }
            return ns.localizedDescription.lowercased().contains("resource busy")
        }

        func describeDeleteError(_ error: Error) -> String {
            let ns = error as NSError
            var parts: [String] = []
            parts.append(error.localizedDescription)
            parts.append("[\(ns.domain):\(ns.code)]")
            if let underlying = ns.userInfo[NSUnderlyingErrorKey] as? NSError {
                parts.append("onderliggend: \(underlying.domain):\(underlying.code) \(underlying.localizedDescription)")
            }
            return parts.joined(separator: " ")
        }

        func stageForDeferredDelete(path: String, name: String, basePath: String, fileManager: FileManager) -> String? {
            let queueDir = (basePath as NSString).appendingPathComponent(".MoveFolders_pending_delete")
            do {
                try fileManager.createDirectory(atPath: queueDir, withIntermediateDirectories: true)
            } catch {
                log("Kan pending-delete map niet maken \(queueDir): \(error.localizedDescription)")
                return nil
            }

            let ts = Int(Date().timeIntervalSince1970)
            let sanitized = name.replacingOccurrences(of: "/", with: "_")
            var candidate = (queueDir as NSString).appendingPathComponent("\(sanitized).\(ts)")
            var suffix = 1
            while fileManager.fileExists(atPath: candidate) {
                candidate = (queueDir as NSString).appendingPathComponent("\(sanitized).\(ts).\(suffix)")
                suffix += 1
            }

            do {
                try fileManager.moveItem(atPath: path, toPath: candidate)
                log("Delete staged \(path) -> \(candidate)")
                return candidate
            } catch {
                log("Stage delete failed \(path): \(describeDeleteError(error))")
                return nil
            }
        }

        var errors: [String] = []
        let fm = FileManager.default
        let retryDelays: [TimeInterval] = [1, 2, 4, 8, 12, 16]
        for nm in items {
            let path = (basePath as NSString).appendingPathComponent(nm)
            if fm.fileExists(atPath: path) {
                setPhase("Opschonen: bron controleren")
                log("Controle op vergrendelde bronbestanden: \(path)")
                let immutablePaths = immutableSourcePaths(itemName: nm, rootPath: path, fileManager: fm)
                if !immutablePaths.isEmpty {
                    log("Vergrendelde bronbestanden gevonden in \(path): \(immutablePaths.count)")
                    guard promptToUnlockImmutableSources(itemName: nm, paths: immutablePaths) else {
                        let detail = "bron behouden; \(immutablePaths.count) vergrendelde item(s) niet ontgrendeld"
                        log("Ontgrendelen geweigerd voor \(path); \(detail)")
                        recordTransferLog(status: "BRON BEHOUDEN", relativePath: nm, srcBase: basePath, detail: detail)
                        errors.append("\(nm): \(detail)")
                        continue
                    }

                    let unlockFailures = unlockImmutableSources(immutablePaths, fileManager: fm)
                    if !unlockFailures.isEmpty {
                        let detail = "\(unlockFailures.count) van \(immutablePaths.count) vergrendelde item(s) konden niet worden ontgrendeld; bron behouden"
                        log("Ontgrendelen mislukt voor \(path): \(unlockFailures.joined(separator: "; "))")
                        recordTransferLog(status: "BRON ONTGRENDELEN MISLUKT", relativePath: nm, srcBase: basePath, detail: "\(detail) | \(unlockFailures.joined(separator: "; "))")
                        errors.append("\(nm): \(detail)\n\(unlockFailures.prefix(3).joined(separator: "\n"))")
                        continue
                    }

                    let detail = "\(immutablePaths.count) vergrendelde item(s) ontgrendeld na toestemming"
                    log("Bron ontgrendeld: \(path) (\(immutablePaths.count) item(s))")
                    recordTransferLog(status: "BRON ONTGRENDELD", relativePath: nm, srcBase: basePath, detail: detail)
                }

                setPhase("Opschonen")
                var lastError: Error?
                for attempt in 1...(retryDelays.count + 1) {
                    do {
                        try fm.removeItem(atPath: path)
                        lastError = nil
                        break
                    } catch {
                        lastError = error
                        let busy = isResourceBusyDeleteError(error)
                        if busy && attempt <= retryDelays.count {
                            let wait = retryDelays[attempt - 1]
                            let total = retryDelays.count + 1
                            log("Delete busy \(path): retry \(attempt + 1)/\(total) in \(Int(wait))s")
                            Thread.sleep(forTimeInterval: wait)
                            continue
                        }
                        if busy, let stagedPath = stageForDeferredDelete(path: path, name: nm, basePath: basePath, fileManager: fm) {
                            do {
                                try fm.removeItem(atPath: stagedPath)
                                log("Deferred delete direct opgeschoond: \(stagedPath)")
                            } catch {
                                log("Deferred delete blijft staan voor later: \(stagedPath) (\(describeDeleteError(error)))")
                            }
                            lastError = nil
                        }
                        break
                    }
                }
                if let error = lastError {
                    let detail = describeDeleteError(error)
                    log("Delete failed \(path): \(detail)")
                    // Alleen-lezen submappen zijn op te lossen; dat wordt bij de samenvatting aangeboden,
                    // zodat een lopende wachtrij niet door een venster wordt onderbroken.
                    let readOnlyDirectories = isPermissionDeleteError(error)
                        ? readOnlySourceDirectories(rootPath: path, fileManager: fm)
                        : []
                    if !readOnlyDirectories.isEmpty {
                        let names = readOnlyDirectories
                            .map { ($0 as NSString).lastPathComponent }
                            .prefix(3)
                            .joined(separator: ", ")
                        log("Alleen-lezen mappen gevonden in \(path): \(readOnlyDirectories.count) (\(names))")
                        recordTransferLog(
                            status: "BRON NIET OPGERUIMD",
                            relativePath: nm,
                            srcBase: basePath,
                            detail: "\(readOnlyDirectories.count) alleen-lezen map(pen): \(names)"
                        )
                        registerPendingSourceCleanup(
                            PendingSourceCleanup(
                                itemName: nm,
                                srcBase: basePath,
                                dstBase: dstBase,
                                readOnlyDirectories: readOnlyDirectories,
                                reason: detail
                            )
                        )
                        errors.append("\(nm): \(readOnlyDirectories.count) alleen-lezen map(pen) blokkeren het verwijderen; op te lossen via de samenvatting.\n\(detail)")
                    } else {
                        errors.append("\(nm): \(detail)")
                    }
                }
            }
        }
        return errors
    }

    // Ruimt bronmappen op die alleen door alleen-lezen submappen bleven staan. Er wordt pas iets
    // aangepast of verwijderd nadat opnieuw is vastgesteld dat alles op het doel staat.
    func startPendingSourceCleanup(_ cleanups: [PendingSourceCleanup]) {
        guard !cleanups.isEmpty else { return }
        guard !transferInProgress else {
            alert("Er loopt een overdracht. Wacht tot die klaar is en ruim de bron daarna op via het overdrachtslog of opnieuw verplaatsen.")
            return
        }

        let folderCount = cleanups.reduce(0) { $0 + $1.readOnlyDirectories.count }
        let shownFolders = cleanups
            .flatMap(\.readOnlyDirectories)
            .prefix(8)
            .map { "• \(($0 as NSString).lastPathComponent)" }
            .joined(separator: "\n")
        let remaining = folderCount > 8 ? "\n• … (+\(folderCount - 8) meer)" : ""

        let confirm = NSAlert()
        confirm.alertStyle = .warning
        confirm.messageText = "Bron opruimen na controle?"
        confirm.informativeText = """
        MoveFolders controleert eerst opnieuw of ieder bronbestand van \(summarizeList(cleanups.map(\.itemName))) op het doel staat met dezelfde grootte en datum.

        Alleen als dat volledig klopt worden \(folderCount) alleen-lezen map(pen) weer schrijfbaar gemaakt en wordt de bronmap verwijderd. Klopt er iets niet, dan blijft alles staan.

        \(shownFolders)\(remaining)
        """
        confirm.addButton(withTitle: "Controleer en ruim op")
        let cancelButton = confirm.addButton(withTitle: "Bron behouden")
        cancelButton.keyEquivalent = "\u{1b}"
        guard confirm.runModal() == .alertFirstButtonReturn else {
            log("Opruimen bron geannuleerd door gebruiker")
            return
        }

        transferInProgress = true
        updateResumeButton()
        updateQueueUI()
        showProgress("Bron opruimen...", detail: summarizeList(cleanups.map(\.itemName)))

        DispatchQueue.global(qos: .userInitiated).async {
            var summaries: [TransferSummary] = []
            var resolvedIds: [(String, String)] = []

            for cleanup in cleanups {
                let item = cleanup.itemName
                DispatchQueue.main.async { self.setPhase("Controle doel: \(item)") }
                let missing = self.missingOrChangedPaths(for: cleanup)
                if !missing.isEmpty {
                    let detail = "niet opgeruimd; \(missing.count) bestand(en) ontbreken of wijken af op het doel"
                    self.log("Opruimen bron afgebroken voor \(item): \(detail) | \(missing.prefix(5).joined(separator: ", "))")
                    self.recordTransferLog(
                        status: "BRON BEHOUDEN",
                        relativePath: item,
                        srcBase: cleanup.srcBase,
                        dstBase: cleanup.dstBase,
                        detail: "\(detail): \(missing.prefix(5).joined(separator: ", "))"
                    )
                    summaries.append(TransferSummary(name: item, status: .failed(detail)))
                    continue
                }

                DispatchQueue.main.async { self.setPhase("Schrijfrecht herstellen: \(item)") }
                let failures = self.makeDirectoriesWritable(cleanup.readOnlyDirectories, fileManager: FileManager.default)
                if !failures.isEmpty {
                    let detail = "\(failures.count) van \(cleanup.readOnlyDirectories.count) map(pen) konden niet schrijfbaar worden gemaakt; bron behouden"
                    self.log("Schrijfrecht herstellen mislukt voor \(item): \(failures.prefix(3).joined(separator: "; "))")
                    self.recordTransferLog(status: "BRON BEHOUDEN", relativePath: item, srcBase: cleanup.srcBase, detail: detail)
                    summaries.append(TransferSummary(name: item, status: .failed(detail)))
                    continue
                }

                DispatchQueue.main.async { self.setPhase("Opschonen: \(item)") }
                let errors = self.deleteItems([item], from: cleanup.srcBase, dstBase: cleanup.dstBase)
                if errors.isEmpty {
                    self.log("Bron opgeruimd na herstel schrijfrecht: \(item)")
                    self.recordTransferLog(
                        status: "BRON OPGERUIMD",
                        relativePath: item,
                        srcBase: cleanup.srcBase,
                        detail: "\(cleanup.readOnlyDirectories.count) map(pen) schrijfbaar gemaakt na hercontrole"
                    )
                    summaries.append(TransferSummary(name: item, status: .success))
                    resolvedIds.append((cleanup.itemName, cleanup.srcBase))
                } else {
                    summaries.append(TransferSummary(name: item, status: .failed(errors.joined(separator: "\n"))))
                }
            }

            DispatchQueue.main.async {
                self.pendingCleanupCollectQueue.sync {
                    self.pendingSourceCleanups.removeAll { cleanup in
                        resolvedIds.contains { $0.0 == cleanup.itemName && $0.1 == cleanup.srcBase }
                    }
                }
                self.hideProgress()
                self.transferInProgress = false
                self.updateResumeButton()
                self.refreshSrc()
                self.refreshDst()
                self.startNextQueuedTransferIfIdle()
                self.showSummary(summaries, dstPath: cleanups.first?.dstBase)
            }
        }
    }

    // Bronbestanden die niet, of niet identiek, op het doel staan.
    func missingOrChangedPaths(for cleanup: PendingSourceCleanup) -> [String] {
        let srcMap = buildFileMap(items: [cleanup.itemName], base: cleanup.srcBase)
        guard !srcMap.isEmpty else { return [] }
        let dstMap = buildFileMap(items: [cleanup.itemName], base: cleanup.dstBase)
        return diffFileMaps(src: srcMap, dst: dstMap).map(\.relPath)
    }
}
