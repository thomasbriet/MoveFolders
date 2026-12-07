import Cocoa
import Darwin
import NetFS
import ServiceManagement

extension Controller {
    func directoryExists(atPath path: String) -> Bool {
        var isDirectory: ObjCBool = false
        return FileManager.default.fileExists(atPath: normalizePath(path), isDirectory: &isDirectory) && isDirectory.boolValue
    }

    // Een pad dat tijdens of door de overdracht van de bron is verdwenen, heeft geen datum meer om te
    // herstellen. Alleen wanneer de bronmap zelf bereikbaar is; een losgekoppelde schijf blijft een fout.
    func sourcePathVanished(_ sourcePath: String, srcBase: String) -> Bool {
        !FileManager.default.fileExists(atPath: sourcePath) && directoryExists(atPath: srcBase)
    }

    func sanitizedRemountURL(_ url: URL) -> URL? {
        guard var components = URLComponents(url: url, resolvingAgainstBaseURL: false) else { return nil }
        components.password = nil
        return components.url
    }

    func canonicalRemountKey(_ url: URL) -> String {
        guard let components = URLComponents(url: url, resolvingAgainstBaseURL: false) else {
            return url.absoluteString.lowercased()
        }
        let scheme = components.scheme?.lowercased() ?? ""
        let user = components.user?.lowercased() ?? ""
        let host = components.host?.lowercased() ?? ""
        let port = components.port.map(String.init) ?? ""
        let path = components.percentEncodedPath.trimmingCharacters(in: CharacterSet(charactersIn: "/")).lowercased()
        return "\(scheme)|\(user)|\(host)|\(port)|\(path)"
    }

    func networkMountInfo(forPath path: String) -> NetworkMountInfo? {
        let normalizedPath = normalizePath(path)
        guard directoryExists(atPath: normalizedPath) else { return nil }
        let pathURL = URL(fileURLWithPath: normalizedPath, isDirectory: true).standardizedFileURL
        guard let values = try? pathURL.resourceValues(forKeys: [.volumeURLKey, .volumeURLForRemountingKey]),
              let volumeURL = values.volume?.standardizedFileURL,
              let rawRemountURL = values.volumeURLForRemounting,
              let remountURL = sanitizedRemountURL(rawRemountURL) else { return nil }

        let volumePath = normalizePath(volumeURL.path)
        let requestedPath = normalizePath(pathURL.path)
        let relativePath: String
        if requestedPath == volumePath {
            relativePath = ""
        } else if requestedPath.hasPrefix(volumePath + "/") {
            relativePath = String(requestedPath.dropFirst(volumePath.count + 1))
        } else {
            return nil
        }
        return NetworkMountInfo(remountURL: remountURL.absoluteString, relativePath: relativePath)
    }

    func mountedVolumeURL(forRemountURLString remountURLString: String) -> URL? {
        guard let rawURL = URL(string: remountURLString),
              let remountURL = sanitizedRemountURL(rawURL) else { return nil }
        let expectedKey = canonicalRemountKey(remountURL)
        let keys: [URLResourceKey] = [.volumeURLForRemountingKey]
        let mountedVolumes = FileManager.default.mountedVolumeURLs(includingResourceValuesForKeys: keys, options: []) ?? []
        for volumeURL in mountedVolumes {
            guard let values = try? volumeURL.resourceValues(forKeys: Set(keys)),
                  let candidateRawURL = values.volumeURLForRemounting,
                  let candidateURL = sanitizedRemountURL(candidateRawURL),
                  canonicalRemountKey(candidateURL) == expectedKey else { continue }
            return volumeURL.standardizedFileURL
        }
        return nil
    }

    func resolvedMountedPath(remountURLString: String?, relativePath: String?) -> String? {
        guard let remountURLString = remountURLString,
              let volumeURL = mountedVolumeURL(forRemountURLString: remountURLString) else { return nil }
        let candidateURL: URL
        if let relativePath = relativePath, !relativePath.isEmpty {
            candidateURL = volumeURL.appendingPathComponent(relativePath, isDirectory: true)
        } else {
            candidateURL = volumeURL
        }
        let candidatePath = normalizePath(candidateURL.path)
        return directoryExists(atPath: candidatePath) ? candidatePath : nil
    }

    func resolveAndCaptureNetworkPaths(for original: SyncProfile) -> SyncProfile {
        var resolved = original

        if directoryExists(atPath: resolved.srcPath) {
            if let info = networkMountInfo(forPath: resolved.srcPath) {
                resolved.srcRemountURL = info.remountURL
                resolved.srcRelativePathOnVolume = info.relativePath
            }
        } else if let path = resolvedMountedPath(remountURLString: resolved.srcRemountURL,
                                                  relativePath: resolved.srcRelativePathOnVolume) {
            resolved.srcPath = path
        }

        if directoryExists(atPath: resolved.dstPath) {
            if let info = networkMountInfo(forPath: resolved.dstPath) {
                resolved.dstRemountURL = info.remountURL
                resolved.dstRelativePathOnVolume = info.relativePath
            }
        } else if let path = resolvedMountedPath(remountURLString: resolved.dstRemountURL,
                                                  relativePath: resolved.dstRelativePathOnVolume) {
            resolved.dstPath = path
        }

        if resolved.srcPath != original.srcPath ||
            resolved.dstPath != original.dstPath ||
            resolved.srcRemountURL != original.srcRemountURL ||
            resolved.srcRelativePathOnVolume != original.srcRelativePathOnVolume ||
            resolved.dstRemountURL != original.dstRemountURL ||
            resolved.dstRelativePathOnVolume != original.dstRelativePathOnVolume {
            persistResolvedSyncProfile(resolved, previous: original)
        }
        return resolved
    }

    func persistResolvedSyncProfile(_ resolved: SyncProfile, previous: SyncProfile) {
        DispatchQueue.main.async {
            guard let idx = self.syncProfiles.firstIndex(where: { $0.id == resolved.id }),
                  self.syncProfiles[idx].updatedAt == previous.updatedAt else { return }
            let sourceFieldStillMatches = self.normalizePath(self.syncSrcField?.stringValue ?? "") == self.normalizePath(previous.srcPath)
            let destinationFieldStillMatches = self.normalizePath(self.syncDstField?.stringValue ?? "") == self.normalizePath(previous.dstPath)
            self.syncProfiles[idx].srcPath = resolved.srcPath
            self.syncProfiles[idx].dstPath = resolved.dstPath
            self.syncProfiles[idx].srcRemountURL = resolved.srcRemountURL
            self.syncProfiles[idx].srcRelativePathOnVolume = resolved.srcRelativePathOnVolume
            self.syncProfiles[idx].dstRemountURL = resolved.dstRemountURL
            self.syncProfiles[idx].dstRelativePathOnVolume = resolved.dstRelativePathOnVolume
            self.saveSyncProfiles()
            if self.selectedSyncProfileId == resolved.id {
                if sourceFieldStillMatches { self.syncSrcField.stringValue = resolved.srcPath }
                if destinationFieldStillMatches { self.syncDstField.stringValue = resolved.dstPath }
            }
            self.refreshVisibleSyncState()
            if resolved.srcPath != previous.srcPath || resolved.dstPath != previous.dstPath {
                self.log("Sync-profiel gebruikt opnieuw gekoppelde schijf: \(resolved.name) | \(resolved.srcPath) -> \(resolved.dstPath)")
            }
        }
    }

    func syncProfilePathsAvailable(_ profile: SyncProfile) -> Bool {
        directoryExists(atPath: profile.srcPath) && directoryExists(atPath: profile.dstPath)
    }

    func syncReconnectKey(for urlString: String?) -> String? {
        guard let urlString,
              let rawURL = URL(string: urlString),
              let url = sanitizedRemountURL(rawURL) else { return nil }
        return canonicalRemountKey(url)
    }

    func syncReconnectRetryMinutes(failureCount: Int) -> Int {
        syncRetryMinutes(consecutiveFailures: max(1, failureCount), normalIntervalMinutes: 1)
    }

    func syncReconnectRetryMinutes(for profile: SyncProfile) -> Int {
        var keys: [String] = []
        if !directoryExists(atPath: profile.srcPath),
           let key = syncReconnectKey(for: profile.srcRemountURL) {
            keys.append(key)
        }
        if !directoryExists(atPath: profile.dstPath),
           let key = syncReconnectKey(for: profile.dstRemountURL) {
            keys.append(key)
        }
        guard !keys.isEmpty else { return 1 }
        return syncStateQueue.sync {
            keys.map { syncReconnectRetryMinutes(failureCount: syncReconnectFailureCounts[$0] ?? 0) }.min() ?? 1
        }
    }

    func retryIntervalText(minutes: Int) -> String {
        minutes == 1 ? "1 minuut" : "\(minutes) minuten"
    }

    func syncWaitingStatus(for profile: SyncProfile) -> String {
        var missing: [String] = []
        var reconnectDataMissing = false
        if !directoryExists(atPath: profile.srcPath) {
            missing.append("Folder A")
            reconnectDataMissing = reconnectDataMissing || profile.srcRemountURL == nil
        }
        if !directoryExists(atPath: profile.dstPath) {
            missing.append("Folder B")
            reconnectDataMissing = reconnectDataMissing || profile.dstRemountURL == nil
        }
        let names = missing.joined(separator: " en ")
        if !profile.enabled {
            return "Wacht op \(names); dit sync-profiel staat uit."
        }
        if !syncAutoReconnectEnabled(for: profile) {
            return "Wacht op \(names); automatisch verbinden staat uit."
        }
        if reconnectDataMissing {
            return "Wacht op \(names); koppel de share één keer handmatig en bewaar dit profiel opnieuw."
        }
        let retryMinutes = syncReconnectRetryMinutes(for: profile)
        return "Wacht op \(names); nieuwe koppelpoging over maximaal \(retryIntervalText(minutes: retryMinutes))."
    }

    func showSyncWaiting(profile: SyncProfile, status: String) {
        DispatchQueue.main.async {
            if let idx = self.syncProfiles.firstIndex(where: { $0.id == profile.id }),
               self.syncProfiles[idx].lastStatus != status {
                self.syncProfiles[idx].lastStatus = status
                self.saveSyncProfiles()
            }
            self.syncProgressStates[profile.id] = SyncProgressState(
                percent: 0,
                speed: "",
                eta: "",
                detail: status,
                status: status,
                isRunning: false,
                succeeded: nil
            )
            self.refreshVisibleSyncState()
        }
    }

    func networkMountErrorDescription(_ status: Int32) -> String {
        if status > 0 {
            return NSError(domain: NSPOSIXErrorDomain, code: Int(status)).localizedDescription
        }
        return NSError(domain: NSOSStatusErrorDomain, code: Int(status)).localizedDescription
    }

    func mountNetworkVolumeSilently(_ url: URL) -> (success: Bool, status: Int32, mountPaths: [String]) {
        let openOptions = NSMutableDictionary()
        openOptions[kNAUIOptionKey as String] = kNAUIOptionNoUI

        let mountOptions = NSMutableDictionary()
        mountOptions[kNetFSAllowSubMountsKey as String] = true

        var unmanagedMountPoints: Unmanaged<CFArray>?
        let status = NetFSMountURLSync(
            url as CFURL,
            nil,
            nil,
            nil,
            openOptions as CFMutableDictionary,
            mountOptions as CFMutableDictionary,
            &unmanagedMountPoints
        )
        let mountPoints = unmanagedMountPoints?.takeRetainedValue() as? [String] ?? []
        return (status == 0, status, mountPoints)
    }

    func requestSilentNetworkMount(_ url: URL, reconnectKey: String, profile: SyncProfile, label: String) {
        DispatchQueue.global(qos: .utility).async {
            let result = self.mountNetworkVolumeSilently(url)
            let mounted = result.success || self.mountedVolumeURL(forRemountURLString: url.absoluteString) != nil
            if mounted {
                let previousFailures = self.syncStateQueue.sync { () -> Int in
                    self.syncReconnectInProgressKeys.remove(reconnectKey)
                    self.syncReconnectLastAttempt[reconnectKey] = Date()
                    return self.syncReconnectFailureCounts.removeValue(forKey: reconnectKey) ?? 0
                }
                let pathDetail = result.mountPaths.isEmpty ? "gekoppeld" : "gekoppeld op \(result.mountPaths.joined(separator: ", "))"
                let resetDetail = previousFailures > 0 ? " | foutenteller gereset na \(previousFailures) mislukte poging(en)" : ""
                self.log("Netwerkschijf verbinden: \(profile.name) | \(label) | stil \(pathDetail)\(resetDetail)")
                self.recordTransferLog(
                    status: "NETWERKSCHIJF GEKOPPELD",
                    relativePath: profile.name,
                    detail: "\(label): stil \(pathDetail)\(resetDetail)"
                )
                DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 1) {
                    self.tickSyncProfiles()
                }
                return
            }

            let error = self.networkMountErrorDescription(result.status)
            let failureCount = self.syncStateQueue.sync { () -> Int in
                self.syncReconnectInProgressKeys.remove(reconnectKey)
                self.syncReconnectLastAttempt[reconnectKey] = Date()
                let count = (self.syncReconnectFailureCounts[reconnectKey] ?? 0) + 1
                self.syncReconnectFailureCounts[reconnectKey] = count
                return count
            }
            let retryMinutes = self.syncReconnectRetryMinutes(failureCount: failureCount)
            let status = "\(label) kon niet stil worden verbonden: \(error). Koppelpoging \(failureCount) mislukt; nieuwe poging over \(self.retryIntervalText(minutes: retryMinutes))."
            self.log("Netwerkschijf verbinden mislukt: \(profile.name) | \(status)")
            self.recordTransferLog(
                status: "NETWERKSCHIJF KOPPELEN MISLUKT",
                relativePath: profile.name,
                detail: status
            )
            self.showSyncWaiting(profile: profile, status: status)
        }
    }

    func attemptNetworkReconnect(for profile: SyncProfile, force: Bool) -> Bool {
        var candidates: [(label: String, urlString: String)] = []
        if !directoryExists(atPath: profile.srcPath), let url = profile.srcRemountURL {
            candidates.append(("Folder A", url))
        }
        if !directoryExists(atPath: profile.dstPath), let url = profile.dstRemountURL {
            candidates.append(("Folder B", url))
        }

        var seen = Set<String>()
        var requested = false
        for candidate in candidates {
            guard let rawURL = URL(string: candidate.urlString),
                  let url = sanitizedRemountURL(rawURL) else { continue }
            let key = canonicalRemountKey(url)
            guard seen.insert(key).inserted else { continue }
            let now = Date()
            let attemptState = syncStateQueue.sync { () -> (shouldStart: Bool, alreadyRunning: Bool) in
                if syncReconnectInProgressKeys.contains(key) {
                    return (false, true)
                }
                let failureCount = syncReconnectFailureCounts[key] ?? 0
                let retryInterval = TimeInterval(syncReconnectRetryMinutes(failureCount: failureCount) * 60)
                if !force,
                   let lastAttempt = syncReconnectLastAttempt[key],
                   now.timeIntervalSince(lastAttempt) < retryInterval {
                    return (false, false)
                }
                syncReconnectLastAttempt[key] = now
                syncReconnectInProgressKeys.insert(key)
                return (true, false)
            }
            if attemptState.alreadyRunning {
                requested = true
                continue
            }
            guard attemptState.shouldStart else { continue }

            requestSilentNetworkMount(url, reconnectKey: key, profile: profile, label: candidate.label)
            requested = true
            log("Netwerkschijf verbinden: \(profile.name) | \(candidate.label) | stille koppelpoging gestart")
        }
        return requested
    }
}
