import Cocoa
import Darwin
import NetFS
import ServiceManagement

extension Controller {
    func setupStatusItem() {
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        item.autosaveName = "MoveFolders.statusItem"
        let menu = NSMenu(title: "MoveFolders")
        menu.delegate = self
        item.menu = menu
        statusItem = item
        updateStatusItemAppearance()
        rebuildStatusItemMenu()
    }

    func menuWillOpen(_ menu: NSMenu) {
        guard menu === statusItem?.menu else { return }
        rebuildStatusItemMenu()
    }

    func syncStatusMenuSummary() -> String {
        let state = syncStateQueue.sync { (automaticSyncsPaused, syncRunningProfileIds) }
        let transferActive = progressWindow != nil
        let queued = pendingTransferQueue.count
        let queueSuffix = queued > 0 ? " (+\(queued) in wachtrij)" : ""
        if transferActive && !state.1.isEmpty {
            return "Overdracht en \(state.1.count) sync(s) bezig\(queueSuffix)"
        }
        if transferActive {
            return syncsArePausedForTransfer()
                ? "Overdracht bezig\(queueSuffix), syncs gepauzeerd"
                : "Overdracht bezig\(queueSuffix)"
        }
        if !state.1.isEmpty { return "\(state.1.count) sync(s) bezig" }
        if state.0 { return "Automatische syncs gepauzeerd" }
        let enabled = syncProfiles.filter { $0.enabled }
        if enabled.isEmpty { return "Geen automatische syncprofielen actief" }
        let waiting = enabled.filter { $0.lastStatus.hasPrefix("Wacht op") }.count
        return waiting > 0
            ? "\(enabled.count) actief, \(waiting) wacht op verbinding"
            : "\(enabled.count) automatische sync(s) actief"
    }

    func compactMenuText(_ text: String, limit: Int = 72) -> String {
        guard text.count > limit else { return text }
        return String(text.prefix(max(1, limit - 1))) + "…"
    }

    func rebuildStatusItemMenu() {
        guard let menu = statusItem?.menu else { return }
        menu.removeAllItems()

        let status = NSMenuItem(title: "Status: \(syncStatusMenuSummary())", action: nil, keyEquivalent: "")
        status.isEnabled = false
        menu.addItem(status)

        let profileStatusItem = NSMenuItem(title: "Syncstatus", action: nil, keyEquivalent: "")
        let profileStatusMenu = NSMenu(title: "Syncstatus")
        let runningIds = syncStateQueue.sync { syncRunningProfileIds }
        if syncProfiles.isEmpty {
            let empty = NSMenuItem(title: "Geen syncprofielen", action: nil, keyEquivalent: "")
            empty.isEnabled = false
            profileStatusMenu.addItem(empty)
        } else {
            for profile in syncProfiles {
                let prefix = runningIds.contains(profile.id) ? "Bezig" : (profile.enabled ? "Aan" : "Uit")
                let title = compactMenuText("\(prefix): \(profile.name) — \(profile.lastStatus)")
                let row = NSMenuItem(title: title, action: nil, keyEquivalent: "")
                row.isEnabled = false
                profileStatusMenu.addItem(row)
            }
        }
        profileStatusItem.submenu = profileStatusMenu
        menu.addItem(profileStatusItem)
        menu.addItem(.separator())

        let open = NSMenuItem(title: "Open MoveFolders", action: #selector(showMainWindow(_:)), keyEquivalent: "")
        open.target = self
        menu.addItem(open)

        let syncNowItem = NSMenuItem(title: "Sync nu", action: nil, keyEquivalent: "")
        let syncNowMenu = NSMenu(title: "Sync nu")
        if syncProfiles.isEmpty {
            let empty = NSMenuItem(title: "Geen syncprofielen", action: nil, keyEquivalent: "")
            empty.isEnabled = false
            syncNowMenu.addItem(empty)
        } else {
            for profile in syncProfiles {
                let row = NSMenuItem(title: profile.name, action: #selector(runSyncFromStatusMenu(_:)), keyEquivalent: "")
                row.target = self
                row.representedObject = profile.id
                row.isEnabled = !runningIds.contains(profile.id)
                syncNowMenu.addItem(row)
            }
        }
        syncNowItem.submenu = syncNowMenu
        menu.addItem(syncNowItem)

        let paused = automaticSyncsArePaused()
        let pause = NSMenuItem(
            title: paused ? "Automatische syncs hervatten" : "Automatische syncs pauzeren",
            action: #selector(toggleAutomaticSyncPause(_:)),
            keyEquivalent: ""
        )
        pause.target = self
        menu.addItem(pause)
        menu.addItem(.separator())

        let logItem = NSMenuItem(title: "Log openen", action: #selector(openTransferLogFromStatusItem(_:)), keyEquivalent: "")
        logItem.target = self
        menu.addItem(logItem)
        let settings = NSMenuItem(title: "Instellingen…", action: #selector(showSettings(_:)), keyEquivalent: "")
        settings.target = self
        menu.addItem(settings)
        menu.addItem(.separator())
        let quit = NSMenuItem(title: "Stop MoveFolders", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "")
        quit.target = NSApplication.shared
        menu.addItem(quit)
    }

    func updateStatusItemAppearance() {
        guard let button = statusItem?.button else { return }
        let state = syncStateQueue.sync { (automaticSyncsPaused, !syncRunningProfileIds.isEmpty) }
        if #available(macOS 11.0, *) {
            let symbolName = state.0 ? "pause.circle.fill" : (state.1 || progressWindow != nil ? "arrow.triangle.2.circlepath.circle.fill" : "arrow.triangle.2.circlepath")
            let image = NSImage(systemSymbolName: symbolName, accessibilityDescription: "MoveFolders")
            image?.isTemplate = true
            button.image = image
            button.title = ""
        } else {
            button.image = nil
            button.title = state.0 ? "MFⅡ" : "MF"
        }
        button.toolTip = "MoveFolders — \(syncStatusMenuSummary())"
    }

    func refreshStatusItemAppearance() {
        DispatchQueue.main.async {
            self.updateStatusItemAppearance()
        }
    }

    @objc func runSyncFromStatusMenu(_ sender: NSMenuItem) {
        guard let id = sender.representedObject as? String,
              let profile = syncProfiles.first(where: { $0.id == id }) else { return }
        NSApplication.shared.activate(ignoringOtherApps: true)
        requestImmediateSync(profile)
    }

    @objc func toggleAutomaticSyncPause(_ sender: Any?) {
        let paused = syncStateQueue.sync { () -> Bool in
            automaticSyncsPaused.toggle()
            return automaticSyncsPaused
        }
        recentSourceDefaults.set(paused, forKey: automaticSyncsPausedDefaultsKey)
        recentSourceDefaults.synchronize()
        log("Automatische syncs: \(paused ? "gepauzeerd" : "hervat")")
        recordTransferLog(
            status: paused ? "AUTOMATISCHE SYNCS GEPAUZEERD" : "AUTOMATISCHE SYNCS HERVAT",
            relativePath: "Alle syncprofielen",
            detail: paused ? "Lopende syncs worden nog afgerond." : "De scheduler is weer actief."
        )
        updateStatusItemAppearance()
        refreshVisibleSyncState()
        if !paused {
            DispatchQueue.global(qos: .utility).async {
                self.tickSyncProfiles()
            }
        }
    }

    @objc func openTransferLogFromStatusItem(_ sender: Any?) {
        showTransferLogWindow()
        NSApplication.shared.activate(ignoringOtherApps: true)
    }
}
