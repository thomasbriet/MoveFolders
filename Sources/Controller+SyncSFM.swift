import Cocoa
import Darwin
import NetFS
import ServiceManagement

extension Controller {
    func loadSyncSFMCompatibilityState() {
        guard let data = recentSourceDefaults.data(forKey: syncSFMCompatibilityDefaultsKey),
              let decoded = try? JSONDecoder().decode(SyncSFMCompatibilityState.self, from: data) else { return }
        syncSFMPathsByProfile = decoded.pathsByProfile.mapValues { Set($0) }
        syncSFMScannedProfileIds = Set(decoded.scannedProfileIds)
    }

    func syncSFMCompatibilitySnapshot(profileId: String) -> (paths: Set<String>, scanned: Bool) {
        syncStateQueue.sync {
            (syncSFMPathsByProfile[profileId] ?? [], syncSFMScannedProfileIds.contains(profileId))
        }
    }

    func updateSyncSFMCompatibilityState(profileId: String, discoveredPaths: Set<String>, markScanned: Bool, replaceExisting: Bool = false) {
        let encodedState: Data? = syncStateQueue.sync {
            if replaceExisting {
                if discoveredPaths.isEmpty {
                    syncSFMPathsByProfile.removeValue(forKey: profileId)
                } else {
                    syncSFMPathsByProfile[profileId] = discoveredPaths
                }
            } else if !discoveredPaths.isEmpty {
                syncSFMPathsByProfile[profileId, default: []].formUnion(discoveredPaths)
            }
            if markScanned { syncSFMScannedProfileIds.insert(profileId) }
            let state = SyncSFMCompatibilityState(
                pathsByProfile: syncSFMPathsByProfile.mapValues { Array($0).sorted() },
                scannedProfileIds: Array(syncSFMScannedProfileIds).sorted()
            )
            return try? JSONEncoder().encode(state)
        }
        if let encodedState {
            recentSourceDefaults.set(encodedState, forKey: syncSFMCompatibilityDefaultsKey)
            recentSourceDefaults.synchronize()
        }
    }

    func syncUnicodeNormalizationFlag(forDestinationPath path: String) -> String? {
        guard rsyncConfig.supportsIconv,
              networkMountInfo(forPath: path) != nil else { return nil }
        return "--iconv=UTF-8,UTF-8-MAC"
    }

    func pathContainsSFMCharacter(_ path: String) -> Bool {
        path.unicodeScalars.contains { (0xF001...0xF029).contains($0.value) }
    }

    func isTransientSyncLockPath(_ path: String) -> Bool {
        (path as NSString).pathExtension.caseInsensitiveCompare("idlk") == .orderedSame
    }

    func syncTransientLockFilterFlags() -> String {
        ["*.idlk", "*.IDLK"]
            .map { "--exclude=\(shellQuote($0))" }
            .joined(separator: " ")
    }

    func translatedSFMScalar(_ scalar: UnicodeScalar) -> UnicodeScalar? {
        switch scalar.value {
        case 0xF001...0xF01F: return UnicodeScalar(scalar.value - 0xF000)
        case 0xF020: return UnicodeScalar(0x22)
        case 0xF021: return UnicodeScalar(0x2A)
        case 0xF022: return UnicodeScalar(0x3A)
        case 0xF023: return UnicodeScalar(0x3C)
        case 0xF024: return UnicodeScalar(0x3E)
        case 0xF025: return UnicodeScalar(0x3F)
        case 0xF026: return UnicodeScalar(0x5C)
        case 0xF027: return UnicodeScalar(0x7C)
        case 0xF028: return UnicodeScalar(0x20)
        case 0xF029: return UnicodeScalar(0x2E)
        default: return nil
        }
    }

    func safeSFMPath(relativePath: String, basePath: String) -> String? {
        guard !relativePath.isEmpty, !relativePath.hasPrefix("/") else { return nil }
        let components = relativePath.split(separator: "/", omittingEmptySubsequences: false)
        guard !components.contains(where: { $0.isEmpty || $0 == ".." }) else { return nil }
        return (basePath as NSString).appendingPathComponent(relativePath)
    }

    func translatedSFMRelativePath(_ relativePath: String) -> String? {
        guard pathContainsSFMCharacter(relativePath) else { return relativePath }
        var result = String.UnicodeScalarView()
        for scalar in relativePath.unicodeScalars {
            if (0xF001...0xF029).contains(scalar.value) {
                guard let translated = translatedSFMScalar(scalar) else { return nil }
                result.append(translated)
            } else {
                result.append(scalar)
            }
        }
        return String(result)
    }

    func syncSFMRootPath(for relativePath: String) -> String? {
        let components = relativePath.split(separator: "/", omittingEmptySubsequences: false).map(String.init)
        guard !components.isEmpty, !components.contains(""), !components.contains("..") else { return nil }
        guard let specialIndex = components.firstIndex(where: { pathContainsSFMCharacter($0) }) else { return nil }
        return components.prefix(specialIndex + 1).joined(separator: "/")
    }

    func unchangedParentDirectoriesForSFMPath(_ relativePath: String) -> Set<String> {
        let components = relativePath.split(separator: "/", omittingEmptySubsequences: false).map(String.init)
        guard let specialIndex = components.firstIndex(where: { pathContainsSFMCharacter($0) }) else {
            return affectedDirectoryPaths(relativePath: relativePath, includePathItself: false)
        }
        var result: Set<String> = ["."]
        if specialIndex > 0 {
            for count in 1...specialIndex { result.insert(components.prefix(count).joined(separator: "/")) }
        }
        return result
    }

    func scanSyncSFMPaths(
        srcBase: String,
        relativeRoot: String?,
        profile: SyncProfile
    ) -> (paths: Set<String>, cancelled: Bool, completed: Bool) {
        let fm = FileManager.default
        let scanPath: String
        if let relativeRoot {
            guard let safePath = safeSFMPath(relativePath: relativeRoot, basePath: srcBase) else {
                return ([], false, false)
            }
            scanPath = safePath
        } else {
            scanPath = srcBase
        }

        var result = Set<String>()
        if let relativeRoot,
           pathContainsSFMCharacter(relativeRoot),
           !isTransientSyncLockPath(relativeRoot) {
            result.insert(relativeRoot)
        }
        guard let enumerator = fm.enumerator(atPath: scanPath) else { return (result, false, false) }
        var scanned = 0
        for case let child as String in enumerator {
            if syncCancellationRequested(for: profile.id) { return (result, true, false) }
            scanned += 1
            let relativePath = relativeRoot.map { ($0 as NSString).appendingPathComponent(child) } ?? child
            if pathContainsSFMCharacter(relativePath), !isTransientSyncLockPath(relativePath) {
                result.insert(relativePath)
            }
            if scanned == 1 || scanned % 2_000 == 0 {
                updateSyncProgress(profileId: profile.id, detail: "SMB-namen controleren: \(scanned) items")
            }
        }
        return (result, false, true)
    }

    func prepareSyncSFMCompatibility(srcBase: String, profile: SyncProfile) -> SyncSFMPreparationResult {
        let fm = FileManager.default
        var snapshot = syncSFMCompatibilitySnapshot(profileId: profile.id)
        if !snapshot.scanned {
            log("Sync SMB-naamcontrole gestart: \(profile.name)")
            let initialScan = scanSyncSFMPaths(srcBase: srcBase, relativeRoot: nil, profile: profile)
            if initialScan.cancelled {
                return SyncSFMPreparationResult(paths: snapshot.paths, roots: [], cancelled: true)
            }
            snapshot.paths.formUnion(initialScan.paths)
            updateSyncSFMCompatibilityState(
                profileId: profile.id,
                discoveredPaths: initialScan.paths,
                markScanned: initialScan.completed
            )
            log("Sync SMB-naamcontrole klaar: \(profile.name) | \(initialScan.paths.count) SFM-pad(en)")
        }

        let currentPaths = Set(snapshot.paths.filter { relativePath in
            guard !isTransientSyncLockPath(relativePath) else { return false }
            guard let sourcePath = safeSFMPath(relativePath: relativePath, basePath: srcBase) else { return false }
            return fm.fileExists(atPath: sourcePath)
        })
        let removedPaths = snapshot.paths.subtracting(currentPaths)
        if !removedPaths.isEmpty {
            let summary = removedPaths.sorted().prefix(3).joined(separator: ", ")
            let remaining = removedPaths.count > 3 ? " … (+\(removedPaths.count - 3) meer)" : ""
            log("Sync SMB-index opgeschoond: \(profile.name) | \(removedPaths.count) verdwenen pad(en) | \(summary)\(remaining)")
            recordTransferLog(
                status: "SYNC SMB-INDEX OPGESCHOOND",
                relativePath: profile.name,
                detail: "\(removedPaths.count) verdwenen of hernoemde SMB-pad(en) verwijderd"
            )
        }

        let knownRoots = Set(currentPaths.compactMap(syncSFMRootPath))
        var expandedPaths = currentPaths
        for root in knownRoots.sorted() {
            if syncCancellationRequested(for: profile.id) {
                return SyncSFMPreparationResult(paths: expandedPaths, roots: knownRoots, cancelled: true)
            }
            guard let sourcePath = safeSFMPath(relativePath: root, basePath: srcBase) else { continue }
            var isDirectory: ObjCBool = false
            if FileManager.default.fileExists(atPath: sourcePath, isDirectory: &isDirectory), isDirectory.boolValue {
                let scan = scanSyncSFMPaths(srcBase: srcBase, relativeRoot: root, profile: profile)
                if scan.cancelled {
                    return SyncSFMPreparationResult(paths: expandedPaths, roots: knownRoots, cancelled: true)
                }
                expandedPaths.formUnion(scan.paths)
            }
        }
        if expandedPaths != snapshot.paths {
            updateSyncSFMCompatibilityState(
                profileId: profile.id,
                discoveredPaths: expandedPaths,
                markScanned: false,
                replaceExisting: true
            )
        }
        let roots = Set(expandedPaths.compactMap(syncSFMRootPath))
        return SyncSFMPreparationResult(paths: expandedPaths, roots: roots, cancelled: false)
    }

    func escapedRsyncFilterPath(_ path: String) -> String {
        var result = ""
        for character in path {
            if character == "\\" || character == "*" || character == "?" || character == "[" {
                result.append("\\")
            }
            result.append(character)
        }
        return result
    }

    func syncSFMFilterFlags(roots: Set<String>) -> String {
        roots.sorted().compactMap { root -> String? in
            guard let translated = translatedSFMRelativePath(root) else { return nil }
            let sourceRule = "H /\(escapedRsyncFilterPath(root))"
            let destinationRule = "P /\(escapedRsyncFilterPath(translated))"
            let components = translated.split(separator: "/", omittingEmptySubsequences: false).map(String.init)
            guard let fileName = components.last, !fileName.isEmpty else {
                return "--filter=\(shellQuote(sourceRule)) --filter=\(shellQuote(destinationRule))"
            }
            let parent = components.dropLast().joined(separator: "/")
            let temporaryName = ".\(escapedRsyncFilterPath(fileName)).??????"
            let temporaryPath = parent.isEmpty
                ? temporaryName
                : "\(escapedRsyncFilterPath(parent))/\(temporaryName)"
            let temporaryRule = "P /\(temporaryPath)"
            return "--filter=\(shellQuote(sourceRule)) --filter=\(shellQuote(destinationRule)) --filter=\(shellQuote(temporaryRule))"
        }.joined(separator: " ")
    }

    func syncSFMItemIsCurrent(sourceAttributes: [FileAttributeKey: Any], destinationPath: String) -> Bool {
        guard let destinationAttributes = try? FileManager.default.attributesOfItem(atPath: destinationPath),
              sourceAttributes[.type] as? FileAttributeType == destinationAttributes[.type] as? FileAttributeType else { return false }
        if sourceAttributes[.type] as? FileAttributeType == .typeDirectory { return true }
        guard let sourceSize = sourceAttributes[.size] as? NSNumber,
              let destinationSize = destinationAttributes[.size] as? NSNumber,
              sourceSize.uint64Value == destinationSize.uint64Value,
              let sourceDate = sourceAttributes[.modificationDate] as? Date,
              let destinationDate = destinationAttributes[.modificationDate] as? Date else { return false }
        return abs(sourceDate.timeIntervalSince(destinationDate)) <= timeTolerance
    }

    func synchronizeSFMPaths(
        preparation: SyncSFMPreparationResult,
        srcBase: String,
        dstBase: String,
        profile: SyncProfile
    ) -> SyncSFMTransferResult {
        let fm = FileManager.default
        var result = SyncSFMTransferResult(copied: 0, skipped: 0, deleted: 0, failures: [], cancelled: false, affectedDirectories: [])
        guard !preparation.paths.isEmpty else { return result }

        let sortedPaths = preparation.paths.sorted {
            let leftDepth = directoryPathDepth($0)
            let rightDepth = directoryPathDepth($1)
            return leftDepth == rightDepth ? $0 < $1 : leftDepth < rightDepth
        }
        for (index, relativePath) in sortedPaths.enumerated() {
            if syncCancellationRequested(for: profile.id) {
                result.cancelled = true
                return result
            }
            guard let translatedPath = translatedSFMRelativePath(relativePath),
                  let sourcePath = safeSFMPath(relativePath: relativePath, basePath: srcBase),
                  let destinationPath = safeSFMPath(relativePath: translatedPath, basePath: dstBase) else {
                result.failures.append("\(relativePath): niet-ondersteunde SMB-naam")
                continue
            }
            updateSyncProgress(profileId: profile.id, detail: "SMB-naam \(index + 1)/\(sortedPaths.count): \(relativePath)")

            guard let sourceAttributes = try? fm.attributesOfItem(atPath: sourcePath) else {
                if profile.deleteExtra, fm.fileExists(atPath: destinationPath) {
                    do {
                        try fm.removeItem(atPath: destinationPath)
                        result.deleted += 1
                        result.affectedDirectories.formUnion(unchangedParentDirectoriesForSFMPath(relativePath))
                        recordTransferLog(status: "SYNC SFM VERWIJDERD", relativePath: translatedPath, dstBase: dstBase, detail: "profiel: \(profile.name)")
                    } catch {
                        result.failures.append("\(translatedPath): verwijderen mislukt: \(error.localizedDescription)")
                    }
                }
                continue
            }

            let itemType = sourceAttributes[.type] as? FileAttributeType
            if itemType == .typeDirectory {
                do {
                    try fm.createDirectory(atPath: destinationPath, withIntermediateDirectories: true)
                    result.affectedDirectories.formUnion(unchangedParentDirectoriesForSFMPath(relativePath))
                } catch {
                    result.failures.append("\(translatedPath): map maken mislukt: \(error.localizedDescription)")
                }
                continue
            }
            guard itemType == .typeRegular || itemType == .typeSymbolicLink else {
                result.failures.append("\(relativePath): niet-ondersteund bestandstype")
                continue
            }
            if syncSFMItemIsCurrent(sourceAttributes: sourceAttributes, destinationPath: destinationPath) {
                result.skipped += 1
                continue
            }

            do {
                try fm.createDirectory(atPath: (destinationPath as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
            } catch {
                result.failures.append("\(translatedPath): doelmap maken mislukt: \(error.localizedDescription)")
                continue
            }
            let flags = rsyncFlags(includePartial: true, includeXattrs: profile.copyXattrs, includePermissions: false)
            let command = "\(shellQuote(rsyncPath)) \(flags) \(shellQuote(sourcePath)) \(shellQuote(destinationPath))"
            let copyResult = runCommandStreaming(
                command,
                timeout: nil,
                killGrace: commandKillGrace,
                processStarted: { process in self.registerActiveSyncProcess(process, profileId: profile.id) },
                processFinished: { process in self.unregisterActiveSyncProcess(process, profileId: profile.id) },
                onLine: { line in
                    if let metrics = self.rsyncProgressMetrics(from: line) {
                        self.updateSyncProgress(profileId: profile.id, speed: metrics.speed, eta: metrics.eta)
                    }
                }
            )
            if syncCancellationRequested(for: profile.id) {
                result.cancelled = true
                return result
            }
            guard copyResult.exitCode == 0, !copyResult.timedOut else {
                result.failures.append("\(relativePath): kopiëren mislukt (rsync code \(copyResult.exitCode))")
                continue
            }
            if let sourceDate = sourceAttributes[.modificationDate] as? Date,
               !setModificationDate(path: destinationPath, date: sourceDate) {
                result.failures.append("\(translatedPath): wijzigingsdatum kon niet worden hersteld")
                continue
            }
            result.copied += 1
            result.affectedDirectories.formUnion(unchangedParentDirectoriesForSFMPath(relativePath))
            recordTransferLog(
                status: "SYNC SFM OVERGEZET",
                relativePath: translatedPath,
                srcBase: srcBase,
                dstBase: dstBase,
                detail: "bron-SFM-pad: \(relativePath) | profiel: \(profile.name)"
            )
        }
        let specialDirectories = sortedPaths.reversed().filter { relativePath in
            guard let sourcePath = safeSFMPath(relativePath: relativePath, basePath: srcBase),
                  let attributes = try? fm.attributesOfItem(atPath: sourcePath) else { return false }
            return attributes[.type] as? FileAttributeType == .typeDirectory
        }
        for relativePath in specialDirectories {
            guard let translatedPath = translatedSFMRelativePath(relativePath),
                  let sourcePath = safeSFMPath(relativePath: relativePath, basePath: srcBase),
                  let destinationPath = safeSFMPath(relativePath: translatedPath, basePath: dstBase),
                  let attributes = try? fm.attributesOfItem(atPath: sourcePath),
                  let sourceDate = attributes[.modificationDate] as? Date else { continue }
            if !setModificationDate(path: destinationPath, date: sourceDate) {
                result.failures.append("\(translatedPath): mapdatum kon niet worden hersteld")
            }
        }
        return result
    }
}
