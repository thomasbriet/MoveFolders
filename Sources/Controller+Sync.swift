import Cocoa
import Darwin
import NetFS
import ServiceManagement

extension Controller {
    func automaticSyncsArePaused() -> Bool {
        syncStateQueue.sync { automaticSyncsPaused }
    }

    func syncsArePausedForTransfer() -> Bool {
        syncStateQueue.sync { syncsPausedForTransfer }
    }

    func automaticSyncsBlocked() -> Bool {
        syncStateQueue.sync { automaticSyncsPaused || syncsPausedForTransfer }
    }

    func syncProfileWasInterruptedByTransfer(_ id: String) -> Bool {
        syncStateQueue.sync { syncProfileIdsInterruptedByTransfer.contains(id) }
    }

    // Stopt lopende syncs zodra een handmatige overdracht start; zo concurreren ze niet om dezelfde schijven.
    func pauseSyncsForTransfer() {
        let running = syncStateQueue.sync { () -> [(String, Process?)] in
            syncsPausedForTransfer = true
            for id in syncRunningProfileIds {
                syncCancellationRequestedProfileIds.insert(id)
                syncProfileIdsInterruptedByTransfer.insert(id)
            }
            return syncRunningProfileIds.map { ($0, syncActiveProcesses[$0]) }
        }
        let names = syncProfiles.filter { profile in running.contains { $0.0 == profile.id } }.map(\.name)
        let detail = names.isEmpty
            ? "tijdens de overdracht starten geen automatische syncs"
            : "gestopt en na de overdracht opnieuw gestart: \(names.joined(separator: ", "))"
        log("Syncs gepauzeerd voor overdracht: \(detail)")
        recordTransferLog(status: "SYNCS GEPAUZEERD VOOR OVERDRACHT", relativePath: "Alle syncprofielen", detail: detail)
        for (profileId, process) in running {
            updateSyncProgress(profileId: profileId, detail: "onderbreken voor overdracht...")
            if let process {
                DispatchQueue.global(qos: .userInitiated).async {
                    self.terminateSyncProcessTree(process, profileId: profileId)
                }
            }
        }
        updateStatusItemAppearance()
        refreshVisibleSyncState()
    }

    func resumeSyncsAfterTransfer() {
        let wasPaused = syncStateQueue.sync { () -> Bool in
            let was = syncsPausedForTransfer
            syncsPausedForTransfer = false
            return was
        }
        guard wasPaused else { return }
        log("Syncs hervat na overdracht")
        recordTransferLog(status: "SYNCS HERVAT NA OVERDRACHT", relativePath: "Alle syncprofielen", detail: "overdracht klaar")
        updateStatusItemAppearance()
        refreshVisibleSyncState()
        DispatchQueue.global(qos: .utility).async {
            self.tickSyncProfiles()
        }
    }

    @objc func selectSyncProfile(_ sender: NSPopUpButton) {
        defer { sender.selectItem(at: 0) }
        guard let id = sender.selectedItem?.representedObject as? String,
              let profile = syncProfiles.first(where: { $0.id == id }) else { return }
        selectedSyncProfileId = id
        applySyncProfileToFields(profile)
        refreshSyncProfileMenu()
        refreshVisibleSyncState()
        log("Sync-profiel geselecteerd: \(profile.name)")
    }

    @objc func createNewSyncProfile() {
        selectedSyncProfileId = nil
        syncNameField.stringValue = "Nieuwe sync"
        syncSrcField.stringValue = defaultServer
        syncDstField.stringValue = defaultLocal
        syncIntervalField.stringValue = "15"
        syncEnabledCheckbox.state = .on
        syncDeleteExtraCheckbox.state = .off
        syncXattrsCheckbox.state = copyXattrsEnabled ? .on : .off
        syncAutoReconnectCheckbox.state = .on
        refreshSyncProfileMenu()
        refreshVisibleSyncState()
        window.makeFirstResponder(syncNameField)
        syncNameField.selectText(nil)
        log("Nieuw sync-profiel gestart")
    }

    @objc func saveCurrentSyncProfile() {
        let existing = selectedSyncProfile()
        let name = syncNameField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else { return }
        let srcPath = normalizePath(syncSrcField.stringValue)
        let dstPath = normalizePath(syncDstField.stringValue)
        guard !srcPath.isEmpty, !dstPath.isEmpty else {
            self.alert("Bron en doel mogen niet leeg zijn.")
            return
        }
        let interval = max(1, Int(syncIntervalField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)) ?? 15)
        syncIntervalField.stringValue = "\(interval)"
        let id = existing?.id ?? UUID().uuidString
        let srcMountInfo = networkMountInfo(forPath: srcPath)
        let dstMountInfo = networkMountInfo(forPath: dstPath)
        let sourcePathUnchanged = existing.map { normalizePath($0.srcPath) == srcPath } ?? false
        let destinationPathUnchanged = existing.map { normalizePath($0.dstPath) == dstPath } ?? false
        let profile = SyncProfile(
            id: id,
            name: name,
            srcPath: srcPath,
            dstPath: dstPath,
            intervalMinutes: interval,
            enabled: syncEnabledCheckbox.state == .on,
            deleteExtra: syncDeleteExtraCheckbox.state == .on,
            copyXattrs: syncXattrsCheckbox.state == .on,
            autoReconnect: syncAutoReconnectCheckbox.state == .on,
            srcRemountURL: srcMountInfo?.remountURL ?? (sourcePathUnchanged ? existing?.srcRemountURL : nil),
            srcRelativePathOnVolume: srcMountInfo?.relativePath ?? (sourcePathUnchanged ? existing?.srcRelativePathOnVolume : nil),
            dstRemountURL: dstMountInfo?.remountURL ?? (destinationPathUnchanged ? existing?.dstRemountURL : nil),
            dstRelativePathOnVolume: dstMountInfo?.relativePath ?? (destinationPathUnchanged ? existing?.dstRelativePathOnVolume : nil),
            lastRunAt: existing?.lastRunAt,
            lastStatus: existing?.lastStatus ?? "Nog niet gesynct",
            consecutiveFailures: existing?.consecutiveFailures ?? 0,
            updatedAt: Date()
        )

        syncProfiles.removeAll { $0.id == id || $0.name.caseInsensitiveCompare(name) == .orderedSame }
        syncProfiles.insert(profile, at: 0)
        selectedSyncProfileId = profile.id
        saveSyncProfiles()
        refreshVisibleSyncState()
        log("Sync-profiel bewaard: \(profile.name)")
    }

    @objc func toggleSelectedSyncProfile() {
        guard let id = selectedSyncProfileId,
              let idx = syncProfiles.firstIndex(where: { $0.id == id }) else {
            alert("Selecteer eerst een sync-profiel.")
            return
        }
        syncProfiles[idx].enabled.toggle()
        syncProfiles[idx].updatedAt = Date()
        saveSyncProfiles()
        refreshVisibleSyncState()
        syncEnabledCheckbox.state = syncProfiles[idx].enabled ? .on : .off
        log("Sync-profiel \(syncProfiles[idx].enabled ? "ingeschakeld" : "uitgeschakeld"): \(syncProfiles[idx].name)")
    }

    @objc func runSelectedSyncProfileNow() {
        guard let selectedProfile = selectedSyncProfile() else {
            alert("Selecteer eerst een sync-profiel.")
            return
        }
        requestImmediateSync(selectedProfile)
    }

    @objc func stopSelectedSyncProfile() {
        let runningIds = syncStateQueue.sync { syncRunningProfileIds }
        guard let profile = syncProgressProfile(runningIds: runningIds), runningIds.contains(profile.id) else {
            refreshSyncProfileMenu()
            return
        }
        let state = syncStateQueue.sync { () -> (running: Bool, process: Process?) in
            guard syncRunningProfileIds.contains(profile.id) else { return (false, nil) }
            syncCancellationRequestedProfileIds.insert(profile.id)
            return (true, syncActiveProcesses[profile.id])
        }
        guard state.running else {
            refreshSyncProfileMenu()
            return
        }

        stopSyncProfileButton.isEnabled = false
        updateSyncProgress(profileId: profile.id, detail: "annuleren...")
        log("Sync annuleren aangevraagd: \(profile.name)")
        recordTransferLog(status: "SYNC ANNULEREN", relativePath: profile.name, detail: "aangevraagd door gebruiker")
        if let process = state.process {
            DispatchQueue.global(qos: .userInitiated).async {
                self.terminateSyncProcessTree(process, profileId: profile.id)
            }
        }
    }

    func requestImmediateSync(_ selectedProfile: SyncProfile) {
        guard !transferInProgress else {
            alert("Er loopt een overdracht. Syncs zijn gepauzeerd tot die klaar is en gaan daarna automatisch verder.")
            return
        }
        let profile = resolveAndCaptureNetworkPaths(for: selectedProfile)
        guard syncProfilePathsAvailable(profile) else {
            let status = syncWaitingStatus(for: profile)
            showSyncWaiting(profile: profile, status: status)
            let requested = syncAutoReconnectEnabled(for: profile) && attemptNetworkReconnect(for: profile, force: true)
            if requested {
                log("Stille netwerkkoppeling aangevraagd via Sync nu: \(profile.name)")
            } else if syncAutoReconnectEnabled(for: profile) {
                showSyncWaiting(
                    profile: profile,
                    status: "De netwerkschijf kan nog niet automatisch worden verbonden. Koppel de share één keer handmatig en bewaar dit profiel opnieuw."
                )
            } else {
                showSyncWaiting(
                    profile: profile,
                    status: "Folder A of Folder B is niet beschikbaar. Automatisch verbinden staat voor dit profiel uit."
                )
            }
            return
        }
        startSyncRun(profile: profile, manual: true)
    }

    func loadSyncProfiles() -> [SyncProfile] {
        guard let data = recentSourceDefaults.data(forKey: syncProfilesDefaultsKey),
              let decoded = try? JSONDecoder().decode([SyncProfile].self, from: data) else { return [] }
        return decoded
    }

    func resetSyncFailureCountersForNewSession() -> Int {
        var resetCount = 0
        for index in syncProfiles.indices where syncProfiles[index].consecutiveFailures != 0 {
            syncProfiles[index].consecutiveFailures = 0
            resetCount += 1
        }
        guard resetCount > 0,
              let data = try? JSONEncoder().encode(syncProfiles) else { return resetCount }
        recentSourceDefaults.set(data, forKey: syncProfilesDefaultsKey)
        recentSourceDefaults.synchronize()
        return resetCount
    }

    func saveSyncProfiles() {
        syncProfiles.sort {
            if $0.enabled != $1.enabled { return $0.enabled && !$1.enabled }
            return $0.updatedAt > $1.updatedAt
        }
        if let data = try? JSONEncoder().encode(syncProfiles) {
            recentSourceDefaults.set(data, forKey: syncProfilesDefaultsKey)
            recentSourceDefaults.synchronize()
        }
        refreshSyncProfileMenu()
        refreshStatusItemAppearance()
    }

    func selectedSyncProfile() -> SyncProfile? {
        guard let id = selectedSyncProfileId else { return nil }
        return syncProfiles.first(where: { $0.id == id })
    }

    func syncProgressProfile(runningIds providedRunningIds: Set<String>? = nil) -> SyncProfile? {
        let runningIds = providedRunningIds ?? syncStateQueue.sync { syncRunningProfileIds }
        if let selected = selectedSyncProfile(), runningIds.contains(selected.id) {
            return selected
        }
        if let running = syncProfiles.first(where: { runningIds.contains($0.id) }) {
            return running
        }
        return selectedSyncProfile()
    }

    func refreshVisibleSyncState() {
        guard Thread.isMainThread else {
            DispatchQueue.main.async { self.refreshVisibleSyncState() }
            return
        }
        updateSyncStatusLabel(profile: selectedSyncProfile())
        renderSyncProgress(for: syncProgressProfile())
    }

    func applySyncProfileToFields(_ profile: SyncProfile) {
        guard syncNameField != nil else { return }
        syncNameField.stringValue = profile.name
        syncSrcField.stringValue = profile.srcPath
        syncDstField.stringValue = profile.dstPath
        syncIntervalField.stringValue = "\(max(1, profile.intervalMinutes))"
        syncEnabledCheckbox.state = profile.enabled ? .on : .off
        syncDeleteExtraCheckbox.state = profile.deleteExtra ? .on : .off
        syncXattrsCheckbox.state = profile.copyXattrs ? .on : .off
        syncAutoReconnectCheckbox.state = (profile.autoReconnect ?? true) ? .on : .off
    }

    func syncAutoReconnectEnabled(for profile: SyncProfile) -> Bool {
        profile.autoReconnect ?? true
    }

    func refreshSyncProfileMenu() {
        guard syncProfilePopup != nil else { return }
        syncProfilePopup.removeAllItems()
        let selectedName = selectedSyncProfile()?.name
        let popupTitle = selectedName.map { "Sync: \($0)" } ?? (syncProfiles.isEmpty ? "Sync-profielen" : "Nieuw sync-profiel")
        syncProfilePopup.addItem(withTitle: popupTitle)
        syncProfilePopup.item(at: 0)?.isEnabled = false

        if syncProfiles.isEmpty {
            syncProfilePopup.addItem(withTitle: "Geen sync-profielen")
            syncProfilePopup.lastItem?.isEnabled = false
            syncProfilePopup.isEnabled = false
            runSyncProfileButton?.isEnabled = false
            stopSyncProfileButton?.isEnabled = false
            toggleSyncProfileButton?.isEnabled = false
            syncProfilePopup.selectItem(at: 0)
            saveSyncProfileButton?.title = "Bewaar sync"
            updateSyncStatusLabel(profile: nil)
            renderSyncProgress(for: nil)
            return
        }

        let runningIds = syncStateQueue.sync { syncRunningProfileIds }
        syncProfilePopup.menu?.addItem(NSMenuItem.separator())
        for profile in syncProfiles {
            let prefix = runningIds.contains(profile.id) ? "Bezig" : (profile.enabled ? "Aan" : "Uit")
            syncProfilePopup.addItem(withTitle: "\(prefix): \(profile.name)")
            syncProfilePopup.lastItem?.representedObject = profile.id
            syncProfilePopup.lastItem?.toolTip = "\(profile.srcPath) -> \(profile.dstPath)"
        }
        syncProfilePopup.isEnabled = true
        runSyncProfileButton?.isEnabled = selectedSyncProfileId != nil
        let stopProfile = syncProgressProfile(runningIds: runningIds).flatMap { runningIds.contains($0.id) ? $0 : nil }
        stopSyncProfileButton?.isEnabled = stopProfile != nil
        stopSyncProfileButton?.toolTip = stopProfile.map { "Stop actieve sync: \($0.name)" }
        toggleSyncProfileButton?.isEnabled = selectedSyncProfileId != nil
        saveSyncProfileButton?.title = selectedSyncProfileId == nil ? "Maak sync" : "Bewaar sync"
        syncProfilePopup.selectItem(at: 0)
    }

    func updateSyncStatusLabel(profile: SyncProfile?) {
        guard syncStatusLabel != nil else { return }
        let runningIds = syncStateQueue.sync { syncRunningProfileIds }
        let runningNames = syncProfiles.filter { runningIds.contains($0.id) }.map(\.name)
        guard let profile = profile else {
            syncStatusLabel.stringValue = runningNames.isEmpty
                ? "Sync: geen profiel"
                : "Actief: \(runningNames.joined(separator: ", ")) | geen profiel geselecteerd"
            return
        }
        let runText: String
        if let lastRunAt = profile.lastRunAt {
            runText = fileInfoFormatterQueue.sync { fileInfoFormatter.string(from: lastRunAt) }
        } else {
            runText = "nog niet"
        }
        let nextText: String
        if runningIds.contains(profile.id) {
            nextText = "na afronding"
        } else if profile.enabled && automaticSyncsArePaused() {
            nextText = "gepauzeerd"
        } else if profile.enabled && syncsArePausedForTransfer() {
            nextText = "na de overdracht"
        } else if profile.enabled, let next = nextSyncDate(for: profile) {
            nextText = fileInfoFormatterQueue.sync { fileInfoFormatter.string(from: next) }
        } else if profile.enabled {
            nextText = "zodra mogelijk"
        } else {
            nextText = "uit"
        }
        let profileStatus = runningIds.contains(profile.id) ? "Bezig..." : profile.lastStatus
        let selectedPrefix: String
        if runningNames.isEmpty || (runningNames.count == 1 && runningIds.contains(profile.id)) {
            selectedPrefix = "Sync: \(profile.name)"
        } else {
            selectedPrefix = "Actief: \(runningNames.joined(separator: ", ")) | Geselecteerd: \(profile.name)"
        }
        let activityText = runningIds.contains(profile.id) ? "bezig" : (profile.enabled ? "aan" : "uit")
        syncStatusLabel.stringValue = "\(selectedPrefix) | \(activityText) | laatste: \(runText) | volgende: \(nextText) | \(profileStatus)"
    }

    func nextSyncDate(for profile: SyncProfile) -> Date? {
        guard let lastRunAt = profile.lastRunAt else { return nil }
        let retryMinutes = syncRetryMinutes(
            consecutiveFailures: profile.consecutiveFailures,
            normalIntervalMinutes: profile.intervalMinutes
        )
        return lastRunAt.addingTimeInterval(TimeInterval(retryMinutes * 60))
    }

    func syncRetryMinutes(consecutiveFailures: Int, normalIntervalMinutes: Int) -> Int {
        switch consecutiveFailures {
        case ...0:
            return max(1, normalIntervalMinutes)
        case 1...5:
            return 1
        case 6...10:
            return 5
        case 11...14:
            return 15
        case 15...16:
            return 30
        default:
            return 60
        }
    }

    func syncProfileIsDue(_ profile: SyncProfile, now: Date = Date()) -> Bool {
        guard profile.enabled else { return false }
        guard let next = nextSyncDate(for: profile) else { return true }
        return now >= next
    }

    func syncProfilesSnapshot() -> [SyncProfile] {
        if Thread.isMainThread { return syncProfiles }
        return DispatchQueue.main.sync { syncProfiles }
    }

    func startSyncScheduler() {
        syncTimer?.cancel()
        let timer = DispatchSource.makeTimerSource(queue: DispatchQueue.global(qos: .utility))
        timer.schedule(deadline: .now() + 5, repeating: 30)
        timer.setEventHandler { [weak self] in
            self?.tickSyncProfiles()
        }
        syncTimer = timer
        timer.resume()
        log("Sync scheduler gestart")
    }

    func tickSyncProfiles() {
        guard !automaticSyncsBlocked() else {
            refreshStatusItemAppearance()
            return
        }
        let now = Date()
        for original in syncProfilesSnapshot() where original.enabled {
            if automaticSyncsBlocked() { break }
            let profile = resolveAndCaptureNetworkPaths(for: original)
            guard syncProfilePathsAvailable(profile) else {
                showSyncWaiting(profile: profile, status: syncWaitingStatus(for: profile))
                if syncAutoReconnectEnabled(for: profile) {
                    _ = attemptNetworkReconnect(for: profile, force: false)
                }
                continue
            }
            let due = syncProfileIsDue(profile, now: now) || syncProfileWasInterruptedByTransfer(profile.id)
            if !automaticSyncsBlocked() && due {
                startSyncRun(profile: profile, manual: false)
            }
        }
    }

    func directChildProcessIDs(of parentPID: pid_t) -> [pid_t] {
        let task = Process()
        task.launchPath = "/usr/bin/pgrep"
        task.arguments = ["-P", String(parentPID)]
        let pipe = Pipe()
        task.standardOutput = pipe
        task.standardError = Pipe()
        do {
            try task.run()
            task.waitUntilExit()
        } catch {
            return []
        }
        let output = String(decoding: pipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        return output.split(whereSeparator: { $0.isWhitespace }).compactMap { pid_t($0) }
    }

    func processTreeIDs(rootPID: pid_t) -> [pid_t] {
        var result: [pid_t] = []
        var pending = [rootPID]
        var seen = Set<pid_t>()
        while let current = pending.first {
            pending.removeFirst()
            guard seen.insert(current).inserted else { continue }
            result.append(current)
            pending.append(contentsOf: directChildProcessIDs(of: current))
        }
        return result
    }

    func terminateSyncProcessTree(_ process: Process, profileId: String) {
        guard process.isRunning else { return }
        let processIDs = processTreeIDs(rootPID: process.processIdentifier)
        log("Sync proces stoppen: profiel \(profileId) | pids \(processIDs.map(String.init).joined(separator: ", "))")
        for processID in processIDs.reversed() {
            _ = Darwin.kill(processID, SIGTERM)
        }
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + commandKillGrace) {
            guard process.isRunning else { return }
            let remainingProcessIDs = self.processTreeIDs(rootPID: process.processIdentifier)
            self.log("Sync proces reageert niet op SIGTERM; SIGKILL naar pids \(remainingProcessIDs.map(String.init).joined(separator: ", "))")
            for processID in remainingProcessIDs.reversed() {
                _ = Darwin.kill(processID, SIGKILL)
            }
        }
    }

    func syncCancellationRequested(for profileId: String) -> Bool {
        syncStateQueue.sync { syncCancellationRequestedProfileIds.contains(profileId) }
    }

    func registerActiveSyncProcess(_ process: Process, profileId: String) {
        guard process.isRunning else { return }
        let shouldStop = syncStateQueue.sync { () -> Bool in
            syncActiveProcesses[profileId] = process
            return syncCancellationRequestedProfileIds.contains(profileId)
        }
        DispatchQueue.main.async {
            self.refreshSyncProfileMenu()
        }
        if shouldStop {
            DispatchQueue.global(qos: .userInitiated).async {
                self.terminateSyncProcessTree(process, profileId: profileId)
            }
        }
    }

    func unregisterActiveSyncProcess(_ process: Process, profileId: String) {
        syncStateQueue.sync {
            if syncActiveProcesses[profileId] === process {
                syncActiveProcesses.removeValue(forKey: profileId)
            }
        }
    }

    func clearSyncExecutionState(profileId: String) {
        syncStateQueue.sync {
            syncActiveProcesses.removeValue(forKey: profileId)
            syncCancellationRequestedProfileIds.remove(profileId)
        }
    }

    // Automatische runs worden in hetzelfde slot geweigerd als de pauze wordt gezet, zodat een
    // scheduler-tick die net vóór de pauze begon geen sync meer start.
    func markSyncProfileRunning(_ id: String, automatic: Bool = false) -> Bool {
        let started = syncStateQueue.sync {
            if automatic && (automaticSyncsPaused || syncsPausedForTransfer) { return false }
            if syncRunningProfileIds.contains(id) { return false }
            syncRunningProfileIds.insert(id)
            return true
        }
        if started {
            DispatchQueue.main.async {
                self.refreshSyncProfileMenu()
                self.refreshVisibleSyncState()
                self.updateStatusItemAppearance()
            }
        }
        return started
    }

    func unmarkSyncProfileRunning(_ id: String) {
        _ = syncStateQueue.sync {
            syncRunningProfileIds.remove(id)
        }
        DispatchQueue.main.async {
            self.refreshSyncProfileMenu()
            self.refreshVisibleSyncState()
            self.updateStatusItemAppearance()
        }
    }

    func updateSyncProfile(id: String, _ mutate: @escaping (inout SyncProfile) -> Void) {
        DispatchQueue.main.async {
            guard let idx = self.syncProfiles.firstIndex(where: { $0.id == id }) else { return }
            mutate(&self.syncProfiles[idx])
            self.saveSyncProfiles()
            self.refreshVisibleSyncState()
        }
    }

    func resetSyncProgress(profile: SyncProfile) {
        DispatchQueue.main.async {
            self.syncProgressStates[profile.id] = SyncProgressState(
                percent: 0,
                speed: "",
                eta: "",
                detail: "voorbereiden...",
                status: "Bezig...",
                isRunning: true,
                succeeded: nil
            )
            self.refreshVisibleSyncState()
        }
    }

    func updateSyncProgress(profileId: String, percent: Int? = nil, speed: String? = nil, eta: String? = nil, detail: String? = nil) {
        DispatchQueue.main.async {
            guard var state = self.syncProgressStates[profileId], state.isRunning else { return }
            if let percent = percent {
                // Een totale voortgangsbalk mag niet teruglopen wanneer rsync een
                // volgende incremental-recursion batch of een volgend bestand start.
                state.percent = max(state.percent, max(0, min(100, percent)))
            }
            if let speed = speed { state.speed = speed }
            if let eta = eta { state.eta = eta }
            if let detail = detail, !detail.isEmpty {
                state.detail = detail
            }
            self.syncProgressStates[profileId] = state
            let displayedProfile = self.syncProgressProfile()
            if displayedProfile?.id == profileId {
                self.renderSyncProgress(for: displayedProfile)
            }
        }
    }

    func finishSyncProgress(profileId: String, profileName: String, status: String, success: Bool) {
        DispatchQueue.main.async {
            var state = self.syncProgressStates[profileId] ?? SyncProgressState(
                percent: 0,
                speed: "",
                eta: "",
                detail: "",
                status: status,
                isRunning: false,
                succeeded: success
            )
            if success { state.percent = 100 }
            state.status = status
            state.isRunning = false
            state.succeeded = success
            if success { state.eta = "0:00:00" }
            self.syncProgressStates[profileId] = state
            self.refreshVisibleSyncState()
        }
    }

    func renderSyncProgress(for profile: SyncProfile?) {
        guard syncProgressTitleLabel != nil else { return }
        guard let profile = profile else {
            syncProgressTitleLabel.stringValue = "Voortgang: selecteer of maak een sync-profiel"
            syncProgressDetailLabel.stringValue = "Bestand: -"
            syncProgressSpeedLabel.stringValue = "Snelheid: - | ETA: -"
            syncProgressBar.isIndeterminate = false
            syncProgressBar.doubleValue = 0
            return
        }

        guard let state = syncProgressStates[profile.id] else {
            syncProgressTitleLabel.stringValue = "Voortgang: \(profile.name) niet actief"
            syncProgressDetailLabel.stringValue = "Laatste resultaat: \(profile.lastStatus)"
            syncProgressSpeedLabel.stringValue = "Snelheid: - | ETA: -"
            syncProgressBar.isIndeterminate = false
            syncProgressBar.doubleValue = 0
            return
        }

        let stateText: String
        if state.isRunning {
            stateText = "\(state.percent)%"
        } else if state.succeeded == nil {
            stateText = "wacht"
        } else {
            stateText = state.succeeded == true ? "klaar" : "gestopt"
        }
        syncProgressTitleLabel.stringValue = "Voortgang: \(profile.name) (\(stateText))"
        syncProgressDetailLabel.stringValue = state.isRunning ? "Bestand: \(state.detail)" : state.status
        let speedText = state.speed.isEmpty ? "-" : state.speed
        let etaText = state.eta.isEmpty ? "-" : state.eta
        syncProgressSpeedLabel.stringValue = "Snelheid: \(speedText) | ETA: \(etaText)"
        syncProgressBar.isIndeterminate = false
        syncProgressBar.doubleValue = Double(state.percent)
    }
}
