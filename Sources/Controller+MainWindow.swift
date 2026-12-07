import Cocoa
import Darwin
import NetFS
import ServiceManagement

extension Controller {
    func setAppIcon() {
        let fm = FileManager.default
        var candidates: [URL] = []

        let bundlePath = Bundle.main.bundlePath
        if bundlePath.hasSuffix(".app"), fm.fileExists(atPath: bundlePath) {
            let icon = NSWorkspace.shared.icon(forFile: bundlePath)
            if icon.isValid {
                NSApplication.shared.applicationIconImage = icon
                return
            }
        }

        if let iconName = Bundle.main.infoDictionary?["CFBundleIconFile"] as? String,
           let resURL = Bundle.main.resourceURL {
            let base = (iconName as NSString).deletingPathExtension
            let ext = (iconName as NSString).pathExtension
            let fullName = ext.isEmpty ? "\(base).icns" : iconName
            candidates.append(resURL.appendingPathComponent(fullName))
            candidates.append(resURL.appendingPathComponent("\(base).png"))
        }

        let exeURL = URL(fileURLWithPath: CommandLine.arguments[0])
        let exeDir = exeURL.deletingLastPathComponent()
        if let files = try? fm.contentsOfDirectory(at: exeDir, includingPropertiesForKeys: nil) {
            if let icns = files.first(where: { $0.pathExtension.lowercased() == "icns" }) {
                candidates.append(icns)
            }
            if let png = files.first(where: { $0.pathExtension.lowercased() == "png" }) {
                candidates.append(png)
            }
        }

        for url in candidates {
            guard fm.fileExists(atPath: url.path) else { continue }
            if let image = NSImage(contentsOf: url) {
                NSApplication.shared.applicationIconImage = image
                return
            }
            let icon = NSWorkspace.shared.icon(forFile: url.path)
            if icon.isValid {
                NSApplication.shared.applicationIconImage = icon
                return
            }
        }
    }

    func run() {
        let app = NSApplication.shared
        startHiddenInMenuBar = recentSourceDefaults.bool(forKey: startHiddenInMenuBarDefaultsKey)
        automaticSyncsPaused = recentSourceDefaults.bool(forKey: automaticSyncsPausedDefaultsKey)
        app.setActivationPolicy(startHiddenInMenuBar ? .accessory : .regular)
        app.delegate = self
        setupApplicationMenu(app)
        setAppIcon()

        let frame = NSRect(x: 0, y: 0, width: 1100, height: 600)
        window = NSWindow(contentRect: frame, styleMask: [.titled, .closable, .miniaturizable, .resizable], backing: .buffered, defer: false)
        window.minSize = NSSize(width: 980, height: 560)
        window.contentMinSize = NSSize(width: 980, height: 540)
        window.delegate = self
        window.center()
        window.title = (Bundle.main.infoDictionary?["CFBundleDisplayName"] as? String) ?? "MoveFolders"

        let rootContent = window.contentView!
        tabView = NSTabView(frame: rootContent.bounds)
        tabView.autoresizingMask = [.width, .height]
        rootContent.addSubview(tabView)

        moveTabContent = NSView(frame: tabView.bounds)
        syncTabContent = NSView(frame: tabView.bounds)

        let moveItem = NSTabViewItem(identifier: "move")
        moveItem.label = "Move folders"
        moveItem.view = moveTabContent
        tabView.addTabViewItem(moveItem)

        let syncItem = NSTabViewItem(identifier: "sync")
        syncItem.label = "Sync folders"
        syncItem.view = syncTabContent
        tabView.addTabViewItem(syncItem)

        let content = moveTabContent!
        let syncContent = syncTabContent!

        func makeLabel(_ text: String, _ x: CGFloat, _ y: CGFloat, in parent: NSView = content) -> NSTextField {
            let lbl = NSTextField(labelWithString: text)
            lbl.frame = NSRect(x: x, y: y, width: 60, height: 20)
            lbl.autoresizingMask = []
            parent.addSubview(lbl)
            return lbl
        }

        func makeTextField(_ x: CGFloat, _ y: CGFloat, _ w: CGFloat, _ val: String, in parent: NSView = content) -> NSTextField {
            let tf = NSTextField(frame: NSRect(x: x, y: y, width: w, height: 24))
            tf.stringValue = val
            tf.autoresizingMask = []
            parent.addSubview(tf)
            return tf
        }

        func makeButton(_ title: String, _ x: CGFloat, _ y: CGFloat, _ w: CGFloat, _ h: CGFloat, _ action: Selector, mask: NSView.AutoresizingMask = [.minYMargin], in parent: NSView = content) -> NSButton {
            let btn = NSButton(frame: NSRect(x: x, y: y, width: w, height: h))
            btn.title = title
            btn.bezelStyle = .rounded
            btn.target = self
            btn.action = action
            btn.autoresizingMask = []
            parent.addSubview(btn)
            return btn
        }

        func makeImageButton(_ imageName: NSImage.Name, _ x: CGFloat, _ y: CGFloat, _ size: CGFloat, _ action: Selector, mask: NSView.AutoresizingMask = [.minYMargin], in parent: NSView = content) -> NSButton {
            let btn = NSButton(frame: NSRect(x: x, y: y, width: size, height: size))
            btn.bezelStyle = .texturedRounded
            btn.image = NSImage(named: imageName)
            btn.imageScaling = .scaleProportionallyDown
            btn.imagePosition = .imageOnly
            btn.target = self
            btn.action = action
            btn.autoresizingMask = []
            parent.addSubview(btn)
            return btn
        }

        func makePopup(_ x: CGFloat, _ y: CGFloat, _ w: CGFloat, _ action: Selector, in parent: NSView = content) -> NSPopUpButton {
            let pop = NSPopUpButton(frame: NSRect(x: x, y: y, width: w, height: 26), pullsDown: true)
            pop.target = self
            pop.action = action
            pop.autoresizingMask = []
            parent.addSubview(pop)
            return pop
        }

        func makeTable(_ x: CGFloat, _ y: CGFloat, _ w: CGFloat, _ h: CGFloat, in parent: NSView = content) -> NSTableView {
            let scroll = NSScrollView(frame: NSRect(x: x, y: y, width: w, height: h))
            scroll.hasVerticalScroller = true
            scroll.autoresizingMask = []
            let table = NSTableView(frame: scroll.bounds)
            table.autoresizingMask = [.width, .height]
            let col = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("name"))
            col.width = w - 20
            col.title = " "
            col.resizingMask = .autoresizingMask
            table.columnAutoresizingStyle = .uniformColumnAutoresizingStyle
            table.addTableColumn(col)
            table.usesAlternatingRowBackgroundColors = true
            table.rowHeight = 22
            table.allowsMultipleSelection = true
            table.allowsEmptySelection = true
            table.headerView = nil
            scroll.documentView = table
            parent.addSubview(scroll)
            return table
        }

        srcLabel = makeLabel("Bron:", 20, 560)
        dstLabel = makeLabel("Doel:", 570, 560)
        srcField = makeTextField(80, 556, 420, defaultServer)
        dstField = makeTextField(630, 556, 420, defaultLocal)
        recentSourcePaths = loadRecentSourcePaths()
        recentDestinationPaths = loadRecentDestinationPaths()
        favoritePresets = loadFavoritePresets()
        lastResumeJob = loadResumeJob()
        storeResumeJob(lastResumeJob, logChange: false)
        pendingTransferQueue = loadPendingTransferQueue()
        syncProfiles = loadSyncProfiles()
        loadSyncSFMCompatibilityState()
        let resetSyncFailureProfileCount = resetSyncFailureCountersForNewSession()
        recentSourcePopup = makePopup(380, 575, 180, #selector(selectRecentSource))
        recentDestinationPopup = makePopup(380, 545, 180, #selector(selectRecentDestination))
        favoritePopup = makePopup(20, 575, 170, #selector(selectFavoritePreset))
        refreshRecentSourceMenu()
        refreshRecentDestinationMenu()
        refreshFavoriteMenu()
        // Sort dropdowns
        func makeSort(_ x: CGFloat, _ y: CGFloat, mask: NSView.AutoresizingMask = [.minYMargin]) -> NSPopUpButton {
            let pop = NSPopUpButton(frame: NSRect(x: x, y: y, width: 150, height: 26), pullsDown: false)
            pop.addItems(withTitles: ["Naam A-Z", "Naam Z-A", "Datum oud-nieuw", "Datum nieuw-oud"])
            pop.autoresizingMask = []
            content.addSubview(pop)
            return pop
        }
        srcSort = makeSort(280, 520)
        dstSort = makeSort(780, 520, mask: [.minXMargin, .minYMargin])
        preScanCheckbox = NSButton(checkboxWithTitle: "Pre-scan (tellen bestanden)", target: self, action: #selector(togglePreScan))
        preScanCheckbox.frame = NSRect(x: 500, y: 520, width: 260, height: 22)
        preScanCheckbox.autoresizingMask = []
        content.addSubview(preScanCheckbox)
        skipEmptyFoldersCheckbox = NSButton(checkboxWithTitle: "Lege mappen overslaan", target: self, action: #selector(toggleSkipEmptyFolders))
        skipEmptyFoldersCheckbox.frame = NSRect(x: 500, y: 498, width: 260, height: 22)
        skipEmptyFoldersCheckbox.state = .on
        skipEmptyFoldersCheckbox.autoresizingMask = []
        content.addSubview(skipEmptyFoldersCheckbox)
        deleteSourceCheckbox = NSButton(checkboxWithTitle: "Bron verwijderen na overdracht", target: self, action: #selector(toggleDeleteSource))
        deleteSourceCheckbox.frame = NSRect(x: 500, y: 476, width: 300, height: 22)
        deleteSourceCheckbox.state = .on
        deleteSourceCheckbox.autoresizingMask = []
        content.addSubview(deleteSourceCheckbox)
        xattrsCheckbox = NSButton(checkboxWithTitle: "Bestandsattributen (xattrs) kopiëren", target: self, action: #selector(toggleXattrs))
        xattrsCheckbox.frame = NSRect(x: 500, y: 454, width: 320, height: 22)
        xattrsCheckbox.state = copyXattrsEnabled ? .on : .off
        xattrsCheckbox.autoresizingMask = []
        content.addSubview(xattrsCheckbox)

        // Keep clear spacing under the option checkboxes and path buttons.
        let tableY: CGFloat = 80
        let tableHeight: CGFloat = 334
        srcTable = makeTable(20, tableY, 520, tableHeight)
        dstTable = makeTable(600, tableY, 520, tableHeight)

        srcTable.dataSource = srcAdapter
        srcTable.delegate = srcAdapter
        srcTable.target = self
        srcTable.doubleAction = #selector(openSrcItem)
        dstTable.dataSource = dstAdapter
        dstTable.delegate = dstAdapter
        dstTable.target = self
        dstTable.doubleAction = #selector(openDstItem)

        startCopyButton = makeButton("Overdracht beginnen", 820, 575, 220, 32, #selector(startCopy), mask: [.minXMargin, .minYMargin])
        debugButton = makeButton("Debug", 700, 575, 110, 32, #selector(toggleDebug), mask: [.minXMargin, .minYMargin])
        transferLogButton = makeButton("Log", 640, 575, 55, 32, #selector(toggleTransferLog), mask: [.minXMargin, .minYMargin])
        updatesButton = makeButton("Updates", 580, 575, 110, 32, #selector(checkForUpdates), mask: [.minXMargin, .minYMargin])
        resumeButton = makeButton("Hervat", 480, 575, 90, 32, #selector(resumeLastTransfer))
        saveFavoriteButton = makeButton("Bewaar", 200, 575, 90, 32, #selector(saveCurrentFavorite))
        chooseSrcButton = makeImageButton(NSImage.folderName, 510, 554, 28, #selector(chooseSrc))
        swapPathsButton = makeImageButton(NSImage.refreshTemplateName, 535, 554, 28, #selector(swapPaths))
        chooseDstButton = makeImageButton(NSImage.folderName, 1060, 554, 28, #selector(chooseDst), mask: [.minXMargin, .minYMargin])
        applySrcButton = makeButton("Gebruik bronpad", 20, 424, 150, 26, #selector(applySrc))
        backSrcButton = makeButton("Terug", 180, 424, 80, 26, #selector(goBackSrc))
        queueButton = makeButton("Wachtrij", 270, 424, 150, 26, #selector(toggleQueueWindow))
        applyDstButton = makeButton("Gebruik doelpad", 700, 424, 150, 26, #selector(applyDst), mask: [.minXMargin, .minYMargin])
        backDstButton = makeButton("Terug", 860, 424, 80, 26, #selector(goBackDst), mask: [.minXMargin, .minYMargin])
        syncProfilePopup = makePopup(20, 480, 220, #selector(selectSyncProfile), in: syncContent)
        newSyncProfileButton = makeButton("Nieuw profiel", 250, 477, 105, 28, #selector(createNewSyncProfile), in: syncContent)
        saveSyncProfileButton = makeButton("Bewaar sync", 365, 477, 110, 28, #selector(saveCurrentSyncProfile), in: syncContent)
        toggleSyncProfileButton = makeButton("Sync aan/uit", 485, 477, 110, 28, #selector(toggleSelectedSyncProfile), in: syncContent)
        runSyncProfileButton = makeButton("Sync nu", 605, 477, 90, 28, #selector(runSelectedSyncProfileNow), in: syncContent)
        stopSyncProfileButton = makeButton("Stop sync", 705, 477, 100, 28, #selector(stopSelectedSyncProfile), in: syncContent)
        stopSyncProfileButton.isEnabled = false
        syncTransferLogButton = makeButton("Log", 815, 477, 60, 28, #selector(toggleTransferLog), in: syncContent)
        syncNameLabel = makeLabel("Naam:", 20, 430, in: syncContent)
        syncNameField = makeTextField(120, 426, 420, "Nieuwe sync", in: syncContent)
        syncSrcLabel = makeLabel("Folder A:", 20, 390, in: syncContent)
        syncSrcField = makeTextField(120, 386, 760, defaultServer, in: syncContent)
        chooseSyncSrcButton = makeImageButton(NSImage.folderName, 890, 384, 28, #selector(chooseSyncSrc), in: syncContent)
        syncDstLabel = makeLabel("Folder B:", 20, 350, in: syncContent)
        syncDstField = makeTextField(120, 346, 760, defaultLocal, in: syncContent)
        chooseSyncDstButton = makeImageButton(NSImage.folderName, 890, 344, 28, #selector(chooseSyncDst), in: syncContent)
        syncIntervalLabel = makeLabel("Interval:", 20, 305, in: syncContent)
        syncIntervalField = makeTextField(120, 301, 90, "15", in: syncContent)
        syncEnabledCheckbox = NSButton(checkboxWithTitle: "Automatisch syncen", target: nil, action: nil)
        syncEnabledCheckbox.state = .on
        syncEnabledCheckbox.autoresizingMask = []
        syncContent.addSubview(syncEnabledCheckbox)
        syncDeleteExtraCheckbox = NSButton(checkboxWithTitle: "Extra bestanden op doel verwijderen", target: nil, action: nil)
        syncDeleteExtraCheckbox.state = .off
        syncDeleteExtraCheckbox.autoresizingMask = []
        syncContent.addSubview(syncDeleteExtraCheckbox)
        syncXattrsCheckbox = NSButton(checkboxWithTitle: "Bestandsattributen (xattrs) kopiëren", target: nil, action: nil)
        syncXattrsCheckbox.state = copyXattrsEnabled ? .on : .off
        syncXattrsCheckbox.autoresizingMask = []
        syncContent.addSubview(syncXattrsCheckbox)
        syncAutoReconnectCheckbox = NSButton(checkboxWithTitle: "Netwerkschijven automatisch verbinden", target: nil, action: nil)
        syncAutoReconnectCheckbox.state = .on
        syncAutoReconnectCheckbox.autoresizingMask = []
        syncContent.addSubview(syncAutoReconnectCheckbox)
        syncProgressTitleLabel = NSTextField(labelWithString: "Voortgang: geen sync actief")
        syncProgressTitleLabel.lineBreakMode = .byTruncatingMiddle
        syncProgressTitleLabel.autoresizingMask = []
        syncContent.addSubview(syncProgressTitleLabel)
        syncProgressDetailLabel = NSTextField(labelWithString: "Bestand: -")
        syncProgressDetailLabel.lineBreakMode = .byTruncatingMiddle
        syncProgressDetailLabel.autoresizingMask = []
        syncContent.addSubview(syncProgressDetailLabel)
        syncProgressSpeedLabel = NSTextField(labelWithString: "Snelheid: - | ETA: -")
        syncProgressSpeedLabel.lineBreakMode = .byTruncatingMiddle
        syncProgressSpeedLabel.autoresizingMask = []
        syncContent.addSubview(syncProgressSpeedLabel)
        syncProgressBar = NSProgressIndicator(frame: NSRect(x: 0, y: 0, width: 200, height: 12))
        syncProgressBar.minValue = 0
        syncProgressBar.maxValue = 100
        syncProgressBar.doubleValue = 0
        syncProgressBar.isIndeterminate = false
        syncProgressBar.controlSize = .small
        syncProgressBar.style = .bar
        syncProgressBar.autoresizingMask = []
        syncContent.addSubview(syncProgressBar)
        syncStatusLabel = NSTextField(labelWithString: "Sync: geen profiel")
        syncStatusLabel.lineBreakMode = .byTruncatingMiddle
        syncStatusLabel.autoresizingMask = []
        syncContent.addSubview(syncStatusLabel)
        selectedSyncProfileId = syncProfiles.first?.id
        if let profile = selectedSyncProfile() {
            applySyncProfileToFields(profile)
        }
        refreshSyncProfileMenu()
        refreshVisibleSyncState()
        updateResumeButton()
        updateQueueUI()
        layoutMainWindow()
        setupStatusItem()

        setupDebugWindow()
        if resetSyncFailureProfileCount > 0 {
            log("Sync-foutentellers bij appstart gereset: \(resetSyncFailureProfileCount) profiel(en)")
        }
        if startHiddenInMenuBar {
            window.orderOut(nil)
            log("App gestart in menubalkmodus")
        } else {
            window.makeKeyAndOrderFront(nil)
            log("App gestart")
            app.activate(ignoringOtherApps: true)
            loadMainFolderListsIfNeeded()
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 10) {
            self.schedulePendingDeleteCleanup(basePath: self.srcField.stringValue)
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 1) {
            self.offerToResumeStoredQueue()
        }
        startSyncScheduler()
        DispatchQueue.main.asyncAfter(deadline: .now() + 2) {
            self.performUpdateCheck(isAutomatic: true)
        }

        app.run()
    }

    func setupApplicationMenu(_ app: NSApplication) {
        let mainMenu = NSMenu()

        let appMenuItem = NSMenuItem()
        mainMenu.addItem(appMenuItem)
        let appMenu = NSMenu(title: "MoveFolders")
        appMenuItem.submenu = appMenu
        appMenu.addItem(withTitle: "Over MoveFolders", action: #selector(NSApplication.orderFrontStandardAboutPanel(_:)), keyEquivalent: "")
        appMenu.addItem(NSMenuItem.separator())
        let showItem = NSMenuItem(title: "Toon MoveFolders", action: #selector(showMainWindow(_:)), keyEquivalent: "0")
        showItem.target = self
        appMenu.addItem(showItem)
        let settingsItem = NSMenuItem(title: "Instellingen…", action: #selector(showSettings(_:)), keyEquivalent: ",")
        settingsItem.target = self
        appMenu.addItem(settingsItem)
        appMenu.addItem(NSMenuItem.separator())
        appMenu.addItem(withTitle: "Verberg MoveFolders", action: #selector(NSApplication.hide(_:)), keyEquivalent: "h")
        let hideOthers = NSMenuItem(title: "Verberg andere", action: #selector(NSApplication.hideOtherApplications(_:)), keyEquivalent: "h")
        hideOthers.keyEquivalentModifierMask = [.command, .option]
        appMenu.addItem(hideOthers)
        appMenu.addItem(withTitle: "Toon alles", action: #selector(NSApplication.unhideAllApplications(_:)), keyEquivalent: "")
        appMenu.addItem(NSMenuItem.separator())
        appMenu.addItem(withTitle: "Stop MoveFolders", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")

        let windowMenuItem = NSMenuItem()
        mainMenu.addItem(windowMenuItem)
        let windowMenu = NSMenu(title: "Venster")
        windowMenuItem.submenu = windowMenu
        windowMenu.addItem(withTitle: "Minimaliseer", action: #selector(NSWindow.performMiniaturize(_:)), keyEquivalent: "m")
        let showWindowItem = NSMenuItem(title: "Toon MoveFolders", action: #selector(showMainWindow(_:)), keyEquivalent: "0")
        showWindowItem.target = self
        windowMenu.addItem(showWindowItem)
        windowMenu.addItem(NSMenuItem.separator())
        windowMenu.addItem(withTitle: "Breng alles naar voren", action: #selector(NSApplication.arrangeInFront(_:)), keyEquivalent: "")

        app.mainMenu = mainMenu
        app.windowsMenu = windowMenu
    }

    @objc func showMainWindow(_ sender: Any?) {
        restoreMainWindow()
    }

    func restoreMainWindow() {
        guard window != nil else { return }
        loadMainFolderListsIfNeeded()
        if window.isMiniaturized {
            window.deminiaturize(nil)
        }
        window.makeKeyAndOrderFront(nil)
        NSApplication.shared.activate(ignoringOtherApps: true)
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        restoreMainWindow()
        return true
    }

    func applicationDidBecomeActive(_ notification: Notification) {
        refreshLoginItemSettingsUI()
        guard window != nil, window.isMiniaturized else { return }
        restoreMainWindow()
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard !pendingTransferQueue.isEmpty else { return .terminateNow }
        let confirm = NSAlert()
        confirm.alertStyle = .warning
        confirm.messageText = "Nog \(pendingTransferQueue.count) opdracht(en) in de wachtrij"
        confirm.informativeText = "De wachtrij wordt bewaard en bij de volgende start opnieuw aangeboden. Een lopende overdracht wordt wel afgebroken; die kun je daarna hervatten."
        confirm.addButton(withTitle: "Toch afsluiten")
        confirm.addButton(withTitle: "Annuleer")
        return confirm.runModal() == .alertFirstButtonReturn ? .terminateNow : .terminateCancel
    }

    func applicationWillTerminate(_ notification: Notification) {
        let syncProcesses = syncStateQueue.sync { () -> [(String, Process)] in
            for id in syncRunningProfileIds { syncCancellationRequestedProfileIds.insert(id) }
            return Array(syncActiveProcesses)
        }
        for (profileId, process) in syncProcesses where process.isRunning {
            let processIDs = processTreeIDs(rootPID: process.processIdentifier)
            log("App sluit: actieve sync stoppen | profiel \(profileId) | pids \(processIDs.map(String.init).joined(separator: ", "))")
            for processID in processIDs.reversed() { _ = Darwin.kill(processID, SIGTERM) }
        }
        let transferProcess = transferControlQueue.sync { () -> Process? in
            transferCancelRequested = true
            return activeTransferProcess
        }
        if let transferProcess, transferProcess.isRunning {
            transferProcess.terminate()
        }
        transferLogQueue.sync { transferLogFileHandle?.synchronizeFile() }
    }

    func loadMainFolderListsIfNeeded() {
        guard !mainFolderListsLoaded else { return }
        mainFolderListsLoaded = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) {
            self.refreshSrc()
            self.refreshDst()
        }
    }

    func windowDidResize(_ notification: Notification) {
        layoutMainWindow()
    }

    func layoutMainWindow() {
        guard let rootContent = window?.contentView,
              tabView != nil,
              moveTabContent != nil,
              syncTabContent != nil,
              srcField != nil,
              dstField != nil,
              srcTable != nil,
              dstTable != nil,
              syncProfilePopup != nil,
              syncNameField != nil else { return }

        tabView.frame = rootContent.bounds
        let tabContentRect = tabView.contentRect
        moveTabContent.frame = tabContentRect
        syncTabContent.frame = tabContentRect

        let bounds = moveTabContent.bounds
        let width = max(bounds.width, 980)
        let height = max(bounds.height, 540)
        let margin: CGFloat = 20
        let columnGap: CGFloat = 60
        let columnWidth = max(420, (width - (2 * margin) - columnGap) / 2)
        let leftX = margin
        let rightX = leftX + columnWidth + columnGap
        let rowHeight: CGFloat = 24
        let iconSize: CGFloat = 28

        let topButtonY = height - 42
        let fieldY = height - 76
        let sortY = height - 112
        let optionX = max(leftX + columnWidth + 10, rightX - 80)
        let pathButtonY = sortY - 96
        let tableY: CGFloat = 20
        let tableHeight = max(170, pathButtonY - tableY - 10)

        let buttonGap: CGFloat = 8
        var toolbarX = margin
        favoritePopup.frame = NSRect(x: toolbarX, y: topButtonY + 3, width: 160, height: 26)
        toolbarX += 160 + buttonGap
        saveFavoriteButton.frame = NSRect(x: toolbarX, y: topButtonY, width: 90, height: 32)
        toolbarX += 90 + buttonGap
        recentSourcePopup.frame = NSRect(x: toolbarX, y: topButtonY + 3, width: 170, height: 26)
        toolbarX += 170 + buttonGap
        resumeButton.frame = NSRect(x: toolbarX, y: topButtonY, width: 85, height: 32)
        toolbarX += 85 + buttonGap
        updatesButton.frame = NSRect(x: toolbarX, y: topButtonY, width: 85, height: 32)
        toolbarX += 85 + buttonGap
        debugButton.frame = NSRect(x: toolbarX, y: topButtonY, width: 75, height: 32)
        toolbarX += 75 + buttonGap
        transferLogButton.frame = NSRect(x: toolbarX, y: topButtonY, width: 55, height: 32)
        toolbarX += 55 + buttonGap
        startCopyButton.frame = NSRect(x: toolbarX, y: topButtonY, width: max(160, width - toolbarX - margin), height: 32)

        srcLabel.frame = NSRect(x: leftX, y: fieldY + 3, width: 50, height: 20)
        let srcIconX = leftX + columnWidth - (2 * iconSize) - 2
        srcField.frame = NSRect(x: leftX + 60, y: fieldY, width: max(180, srcIconX - (leftX + 60) - 8), height: rowHeight)
        chooseSrcButton.frame = NSRect(x: srcIconX, y: fieldY - 2, width: iconSize, height: iconSize)
        swapPathsButton.frame = NSRect(x: srcIconX + iconSize + 2, y: fieldY - 2, width: iconSize, height: iconSize)

        dstLabel.frame = NSRect(x: rightX, y: fieldY + 3, width: 50, height: 20)
        let dstIconX = rightX + columnWidth - iconSize
        dstField.frame = NSRect(x: rightX + 60, y: fieldY, width: max(180, dstIconX - (rightX + 60) - 8), height: rowHeight)
        chooseDstButton.frame = NSRect(x: dstIconX, y: fieldY - 2, width: iconSize, height: iconSize)

        srcSort.frame = NSRect(x: leftX + columnWidth - 150, y: sortY, width: 150, height: 26)
        dstSort.frame = NSRect(x: rightX + columnWidth - 150, y: sortY, width: 150, height: 26)

        preScanCheckbox.frame = NSRect(x: optionX, y: sortY, width: 260, height: 22)
        skipEmptyFoldersCheckbox.frame = NSRect(x: optionX, y: sortY - 22, width: 260, height: 22)
        deleteSourceCheckbox.frame = NSRect(x: optionX, y: sortY - 44, width: 300, height: 22)
        xattrsCheckbox.frame = NSRect(x: optionX, y: sortY - 66, width: 320, height: 22)

        applySrcButton.frame = NSRect(x: leftX, y: pathButtonY, width: 150, height: 26)
        backSrcButton.frame = NSRect(x: leftX + 160, y: pathButtonY, width: 80, height: 26)
        queueButton.frame = NSRect(x: leftX + 250, y: pathButtonY, width: max(120, min(170, columnWidth - 250)), height: 26)
        applyDstButton.frame = NSRect(x: rightX, y: pathButtonY, width: 150, height: 26)
        backDstButton.frame = NSRect(x: rightX + 160, y: pathButtonY, width: 80, height: 26)
        recentDestinationPopup.frame = NSRect(x: rightX + columnWidth - 190, y: pathButtonY, width: 190, height: 26)

        let srcTableFrame = NSRect(x: leftX, y: tableY, width: columnWidth, height: tableHeight)
        let dstTableFrame = NSRect(x: rightX, y: tableY, width: columnWidth, height: tableHeight)
        srcTable.enclosingScrollView?.frame = srcTableFrame
        dstTable.enclosingScrollView?.frame = dstTableFrame
        srcTable.frame = NSRect(origin: .zero, size: srcTableFrame.size)
        dstTable.frame = NSRect(origin: .zero, size: dstTableFrame.size)
        srcTable.tableColumns.first?.width = max(100, columnWidth - 20)
        dstTable.tableColumns.first?.width = max(100, columnWidth - 20)

        layoutSyncTab()
    }

    func layoutSyncTab() {
        guard syncTabContent != nil,
              syncProfilePopup != nil,
              syncNameField != nil,
              syncSrcField != nil,
              syncDstField != nil else { return }

        let bounds = syncTabContent.bounds
        let width = max(bounds.width, 980)
        let height = max(bounds.height, 540)
        let margin: CGFloat = 20
        let rowHeight: CGFloat = 24
        let iconSize: CGFloat = 28
        let labelW: CGFloat = 90

        let topY = height - 52
        syncProfilePopup.frame = NSRect(x: margin, y: topY + 3, width: 240, height: 26)
        newSyncProfileButton.frame = NSRect(x: 275, y: topY, width: 105, height: 28)
        saveSyncProfileButton.frame = NSRect(x: 390, y: topY, width: 110, height: 28)
        toggleSyncProfileButton.frame = NSRect(x: 510, y: topY, width: 115, height: 28)
        runSyncProfileButton.frame = NSRect(x: 635, y: topY, width: 90, height: 28)
        stopSyncProfileButton.frame = NSRect(x: 735, y: topY, width: 100, height: 28)
        syncTransferLogButton.frame = NSRect(x: 845, y: topY, width: 60, height: 28)

        let fieldX = margin + labelW + 10
        let fieldRightInset: CGFloat = 58
        let fieldW = max(260, width - fieldX - fieldRightInset - margin)

        let nameY = topY - 56
        syncNameLabel.frame = NSRect(x: margin, y: nameY + 3, width: labelW, height: 20)
        syncNameField.frame = NSRect(x: fieldX, y: nameY, width: min(460, fieldW), height: rowHeight)

        let srcY = nameY - 44
        syncSrcLabel.frame = NSRect(x: margin, y: srcY + 3, width: labelW, height: 20)
        syncSrcField.frame = NSRect(x: fieldX, y: srcY, width: fieldW, height: rowHeight)
        chooseSyncSrcButton.frame = NSRect(x: fieldX + fieldW + 8, y: srcY - 2, width: iconSize, height: iconSize)

        let dstY = srcY - 44
        syncDstLabel.frame = NSRect(x: margin, y: dstY + 3, width: labelW, height: 20)
        syncDstField.frame = NSRect(x: fieldX, y: dstY, width: fieldW, height: rowHeight)
        chooseSyncDstButton.frame = NSRect(x: fieldX + fieldW + 8, y: dstY - 2, width: iconSize, height: iconSize)

        let optionsY = dstY - 52
        syncIntervalLabel.frame = NSRect(x: margin, y: optionsY + 3, width: labelW, height: 20)
        syncIntervalField.frame = NSRect(x: fieldX, y: optionsY, width: 80, height: rowHeight)
        syncEnabledCheckbox.frame = NSRect(x: fieldX + 105, y: optionsY, width: 180, height: 22)
        syncDeleteExtraCheckbox.frame = NSRect(x: fieldX, y: optionsY - 34, width: 290, height: 22)
        syncXattrsCheckbox.frame = NSRect(x: fieldX, y: optionsY - 66, width: 320, height: 22)
        syncAutoReconnectCheckbox.frame = NSRect(x: fieldX, y: optionsY - 98, width: 360, height: 22)

        let progressY = max(72, optionsY - 215)
        syncProgressTitleLabel.frame = NSRect(x: margin, y: progressY + 68, width: width - (2 * margin), height: 20)
        syncProgressBar.frame = NSRect(x: margin, y: progressY + 46, width: width - (2 * margin), height: 12)
        syncProgressDetailLabel.frame = NSRect(x: margin, y: progressY + 20, width: width - (2 * margin), height: 20)
        syncProgressSpeedLabel.frame = NSRect(x: margin, y: progressY - 4, width: width - (2 * margin), height: 20)

        syncStatusLabel.frame = NSRect(x: margin, y: 24, width: width - (2 * margin), height: 20)
    }

    @objc func chooseSrc() {
        if let p = pickFolder(start: srcField.stringValue) {
            setSrcPath(p, rememberRecent: true)
        }
    }

    @objc func chooseDst() {
        if let p = pickFolder(start: dstField.stringValue) {
            setDstPath(p, rememberRecent: true)
        }
    }

    @objc func chooseSyncSrc() {
        if let p = pickFolder(start: syncSrcField.stringValue) {
            syncSrcField.stringValue = p
        }
    }

    @objc func chooseSyncDst() {
        if let p = pickFolder(start: syncDstField.stringValue) {
            syncDstField.stringValue = p
        }
    }

    @objc func applySrc() { setSrcPath(srcField.stringValue, rememberRecent: true) }
    @objc func applyDst() { setDstPath(dstField.stringValue, rememberRecent: true) }
    @objc func goBackSrc() { popHistory(isSource: true) }
    @objc func goBackDst() { popHistory(isSource: false) }
    @objc func togglePreScan(_ sender: NSButton) { preScanEnabled = sender.state == .on }
    @objc func toggleSkipEmptyFolders(_ sender: NSButton) { skipEmptyFoldersEnabled = sender.state == .on }
    @objc func toggleDeleteSource(_ sender: NSButton) { deleteSourceEnabled = sender.state == .on }
    @objc func toggleXattrs(_ sender: NSButton) { copyXattrsEnabled = sender.state == .on }
    @objc func cancelTransfer() {
        if isTransferCancelRequested() { return }
        if !pendingTransferQueue.isEmpty {
            let choice = NSAlert()
            choice.messageText = "Overdracht annuleren"
            choice.informativeText = "Er staan nog \(pendingTransferQueue.count) opdracht(en) in de wachtrij. Wat wil je annuleren?"
            choice.addButton(withTitle: "Alleen deze overdracht")
            choice.addButton(withTitle: "Deze en de hele wachtrij")
            choice.addButton(withTitle: "Terug")
            switch choice.runModal() {
            case .alertFirstButtonReturn:
                break
            case .alertSecondButtonReturn:
                discardQueuedTransfers(reason: "geannuleerd met de lopende overdracht")
            default:
                return
            }
        }
        log("Annuleren aangevraagd door gebruiker")
        requestTransferCancellation()
        DispatchQueue.main.async {
            self.progressPhase?.stringValue = "Annuleren..."
            self.progressDetail?.stringValue = "Lopende overdracht wordt onderbroken..."
            self.progressCancelButton?.isEnabled = false
        }
    }
    @objc func swapPaths() {
        let tmp = srcField.stringValue
        setSrcPath(dstField.stringValue)
        setDstPath(tmp, rememberRecent: true)
    }

    func pickFolder(start: String) -> String? {
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = false
        if !start.isEmpty { panel.directoryURL = URL(fileURLWithPath: start) }
        let resp = panel.runModal()
        return resp == .OK ? panel.url?.path : nil
    }

    @objc func selectRecentSource(_ sender: NSPopUpButton) {
        defer { sender.selectItem(at: 0) }
        guard let path = sender.selectedItem?.representedObject as? String else { return }
        setSrcPath(path, rememberRecent: true)
    }

    @objc func selectRecentDestination(_ sender: NSPopUpButton) {
        defer { sender.selectItem(at: 0) }
        guard let path = sender.selectedItem?.representedObject as? String else { return }
        setDstPath(path, rememberRecent: true)
    }

    @objc func selectFavoritePreset(_ sender: NSPopUpButton) {
        defer { sender.selectItem(at: 0) }
        guard let id = sender.selectedItem?.representedObject as? String,
              let favorite = favoritePresets.first(where: { $0.id == id }) else { return }
        setSrcPath(favorite.srcPath, rememberRecent: true)
        setDstPath(favorite.dstPath, rememberRecent: true)
        applyTransferOptions(favorite.options)
        log("Favoriet toegepast: \(favorite.name)")
    }

    @objc func saveCurrentFavorite() {
        let alert = NSAlert()
        alert.messageText = "Favoriet bewaren"
        alert.informativeText = "Bewaar de huidige bron, doel en opties als favoriet."
        let input = NSTextField(frame: NSRect(x: 0, y: 0, width: 320, height: 24))
        let srcName = (srcField.stringValue as NSString).lastPathComponent
        input.stringValue = srcName.isEmpty ? "Nieuwe favoriet" : srcName
        alert.accessoryView = input
        alert.addButton(withTitle: "Bewaar")
        alert.addButton(withTitle: "Annuleer")
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        let name = input.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else { return }

        let preset = FavoriteTransferPreset(
            id: UUID().uuidString,
            name: name,
            srcPath: normalizePath(srcField.stringValue),
            dstPath: normalizePath(dstField.stringValue),
            options: currentTransferOptions(),
            updatedAt: Date()
        )

        favoritePresets.removeAll { $0.name.caseInsensitiveCompare(name) == .orderedSame }
        favoritePresets.insert(preset, at: 0)
        if favoritePresets.count > favoritePresetLimit {
            favoritePresets.removeSubrange(favoritePresetLimit..<favoritePresets.count)
        }
        saveFavoritePresets()
        log("Favoriet bewaard: \(name)")
    }

    func refreshSrc() {
        let path = srcField.stringValue
        let sortIndex = srcSort.indexOfSelectedItem
        srcListToken += 1
        let token = srcListToken
        DispatchQueue.main.async {
            self.srcAdapter.items = [TableAdapter.Item(name: "Laden...", isDir: false, modDate: Date())]
            self.srcTable.isEnabled = false
            self.srcTable.reloadData()
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 8) {
            guard self.srcListToken == token, self.srcTable.isEnabled == false else { return }
            self.srcAdapter.items = [TableAdapter.Item(name: "Volume reageert traag...", isDir: false, modDate: Date())]
            self.srcTable.isEnabled = true
            self.srcTable.reloadData()
            self.log("Bronlijst reageert traag: \(path)")
        }
        DispatchQueue.global(qos: .userInitiated).async {
            let names = self.listNames(path)
            let fastSort = sortIndex <= 1 ? sortIndex : 0
            let fastItems = self.sortItems(self.buildFastItems(names), sort: fastSort)
            DispatchQueue.main.async {
                guard self.srcListToken == token else { return }
                self.applyListUpdate(fastItems, to: self.srcTable, adapter: self.srcAdapter)
                self.srcTable.isEnabled = true
            }
            let withDates = sortIndex >= 2
            guard !names.isEmpty, withDates else { return }
            let metaItems = self.sortItems(self.buildMetadataItems(names, base: path, includeDates: withDates), sort: sortIndex)
            DispatchQueue.main.async {
                guard self.srcListToken == token else { return }
                self.applyListUpdate(metaItems, to: self.srcTable, adapter: self.srcAdapter)
            }
        }
    }
    func refreshDst() {
        let path = dstField.stringValue
        let sortIndex = dstSort.indexOfSelectedItem
        dstListToken += 1
        let token = dstListToken
        DispatchQueue.main.async {
            self.dstAdapter.items = [TableAdapter.Item(name: "Laden...", isDir: false, modDate: Date())]
            self.dstTable.isEnabled = false
            self.dstTable.reloadData()
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 8) {
            guard self.dstListToken == token, self.dstTable.isEnabled == false else { return }
            self.dstAdapter.items = [TableAdapter.Item(name: "Volume reageert traag...", isDir: false, modDate: Date())]
            self.dstTable.isEnabled = true
            self.dstTable.reloadData()
            self.log("Doellijst reageert traag: \(path)")
        }
        DispatchQueue.global(qos: .userInitiated).async {
            let names = self.listNames(path)
            let fastSort = sortIndex <= 1 ? sortIndex : 0
            let fastItems = self.sortItems(self.buildFastItems(names), sort: fastSort)
            DispatchQueue.main.async {
                guard self.dstListToken == token else { return }
                self.applyListUpdate(fastItems, to: self.dstTable, adapter: self.dstAdapter)
                self.dstTable.isEnabled = true
            }
            let withDates = sortIndex >= 2
            guard !names.isEmpty, withDates else { return }
            let metaItems = self.sortItems(self.buildMetadataItems(names, base: path, includeDates: withDates), sort: sortIndex)
            DispatchQueue.main.async {
                guard self.dstListToken == token else { return }
                self.applyListUpdate(metaItems, to: self.dstTable, adapter: self.dstAdapter)
            }
        }
    }

    func selectedNames(in table: NSTableView, adapter: TableAdapter) -> Set<String> {
        var names: Set<String> = []
        for idx in table.selectedRowIndexes {
            guard idx >= 0 && idx < adapter.items.count else { continue }
            names.insert(adapter.items[idx].name)
        }
        return names
    }

    func applyListUpdate(_ items: [TableAdapter.Item], to table: NSTableView, adapter: TableAdapter) {
        let selected = selectedNames(in: table, adapter: adapter)
        adapter.items = items
        table.reloadData()
        guard !selected.isEmpty else { return }
        var indexes = IndexSet()
        for (idx, item) in items.enumerated() {
            if selected.contains(item.name) {
                indexes.insert(idx)
            }
        }
        if !indexes.isEmpty {
            table.selectRowIndexes(indexes, byExtendingSelection: false)
        }
    }

    func listNames(_ path: String) -> [String] {
        let fm = FileManager.default
        guard let items = try? fm.contentsOfDirectory(atPath: path) else { return [] }
        return items.filter { !$0.hasPrefix(".") }
    }

    func buildFastItems(_ names: [String]) -> [TableAdapter.Item] {
        var out: [TableAdapter.Item] = []
        out.reserveCapacity(names.count)
        for nm in names {
            out.append(.init(name: nm, isDir: false, modDate: Date.distantPast))
        }
        return out
    }

    func buildMetadataItems(_ names: [String], base: String, includeDates: Bool) -> [TableAdapter.Item] {
        let fm = FileManager.default
        var out: [TableAdapter.Item] = []
        out.reserveCapacity(names.count)
        for nm in names {
            let full = (base as NSString).appendingPathComponent(nm)
            var isDir: ObjCBool = false
            fm.fileExists(atPath: full, isDirectory: &isDir)
            let mod: Date
            if includeDates {
                let attrs = try? fm.attributesOfItem(atPath: full)
                mod = (attrs?[.modificationDate] as? Date) ?? Date.distantPast
            } else {
                mod = Date.distantPast
            }
            out.append(.init(name: nm, isDir: isDir.boolValue, modDate: mod))
        }
        return out
    }

    func sortItems(_ items: [TableAdapter.Item], sort: Int) -> [TableAdapter.Item] {
        var out = items
        out.sort {
            if $0.isDir != $1.isDir { return $0.isDir && !$1.isDir }
            switch sort {
            case 0: return $0.name.lowercased() < $1.name.lowercased()
            case 1: return $0.name.lowercased() > $1.name.lowercased()
            case 2: return $0.modDate < $1.modDate
            case 3: return $0.modDate > $1.modDate
            default: return $0.name.lowercased() < $1.name.lowercased()
            }
        }
        return out
    }

    func setSrcPath(_ path: String, rememberRecent: Bool = true) {
        setPath(field: srcField, newPath: path, history: &srcHistory, refresh: refreshSrc)
        if rememberRecent {
            rememberRecentSource(srcField.stringValue)
        }
        schedulePendingDeleteCleanup(basePath: srcField.stringValue)
    }

    func setDstPath(_ path: String, rememberRecent: Bool = false) {
        setPath(field: dstField, newPath: path, history: &dstHistory, refresh: refreshDst)
        if rememberRecent {
            rememberRecentDestination(dstField.stringValue)
        }
    }

    func normalizeSourcePath(_ path: String) -> String {
        normalizePath(path)
    }

    func normalizePath(_ path: String) -> String {
        let trimmed = path.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "" }
        return (trimmed as NSString).standardizingPath
    }

    func compactPathTitle(for path: String) -> String {
        let parts = path.split(separator: "/").map(String.init)
        guard parts.count > 3 else { return path }
        return ".../" + parts.suffix(3).joined(separator: "/")
    }

    func loadRecentSourcePaths() -> [String] {
        let stored = recentSourceDefaults.stringArray(forKey: recentSourceDefaultsKey) ?? []
        return cleanRecentPaths(stored)
    }

    func loadRecentDestinationPaths() -> [String] {
        let stored = recentSourceDefaults.stringArray(forKey: recentDestinationDefaultsKey) ?? []
        return cleanRecentPaths(stored)
    }

    func cleanRecentPaths(_ stored: [String]) -> [String] {
        var seen = Set<String>()
        var result: [String] = []
        for rawPath in stored {
            let path = normalizePath(rawPath)
            guard !path.isEmpty, !seen.contains(path) else { continue }
            seen.insert(path)
            result.append(path)
            if result.count >= recentSourceLimit { break }
        }
        return result
    }

    func recentSourceTitle(for path: String) -> String {
        compactPathTitle(for: path)
    }

    func refreshRecentSourceMenu() {
        guard recentSourcePopup != nil else { return }
        recentSourcePopup.removeAllItems()
        recentSourcePopup.addItem(withTitle: "Laatste bronnen")
        recentSourcePopup.item(at: 0)?.isEnabled = false

        if recentSourcePaths.isEmpty {
            recentSourcePopup.addItem(withTitle: "Geen recente bronnen")
            recentSourcePopup.lastItem?.isEnabled = false
            recentSourcePopup.isEnabled = false
            recentSourcePopup.selectItem(at: 0)
            return
        }

        recentSourcePopup.menu?.addItem(NSMenuItem.separator())
        for path in recentSourcePaths {
            recentSourcePopup.addItem(withTitle: recentSourceTitle(for: path))
            recentSourcePopup.lastItem?.representedObject = path
            recentSourcePopup.lastItem?.toolTip = path
        }
        recentSourcePopup.isEnabled = true
        recentSourcePopup.selectItem(at: 0)
    }

    func refreshRecentDestinationMenu() {
        guard recentDestinationPopup != nil else { return }
        recentDestinationPopup.removeAllItems()
        recentDestinationPopup.addItem(withTitle: "Laatste doelen")
        recentDestinationPopup.item(at: 0)?.isEnabled = false

        if recentDestinationPaths.isEmpty {
            recentDestinationPopup.addItem(withTitle: "Geen recente doelen")
            recentDestinationPopup.lastItem?.isEnabled = false
            recentDestinationPopup.isEnabled = false
            recentDestinationPopup.selectItem(at: 0)
            return
        }

        recentDestinationPopup.menu?.addItem(NSMenuItem.separator())
        for path in recentDestinationPaths {
            recentDestinationPopup.addItem(withTitle: compactPathTitle(for: path))
            recentDestinationPopup.lastItem?.representedObject = path
            recentDestinationPopup.lastItem?.toolTip = path
        }
        recentDestinationPopup.isEnabled = true
        recentDestinationPopup.selectItem(at: 0)
    }

    func refreshFavoriteMenu() {
        guard favoritePopup != nil else { return }
        favoritePopup.removeAllItems()
        favoritePopup.addItem(withTitle: "Favorieten")
        favoritePopup.item(at: 0)?.isEnabled = false

        if favoritePresets.isEmpty {
            favoritePopup.addItem(withTitle: "Geen favorieten")
            favoritePopup.lastItem?.isEnabled = false
            favoritePopup.isEnabled = false
            favoritePopup.selectItem(at: 0)
            return
        }

        favoritePopup.menu?.addItem(NSMenuItem.separator())
        for favorite in favoritePresets {
            favoritePopup.addItem(withTitle: favorite.name)
            favoritePopup.lastItem?.representedObject = favorite.id
            favoritePopup.lastItem?.toolTip = "\(favorite.srcPath) -> \(favorite.dstPath)"
        }
        favoritePopup.isEnabled = true
        favoritePopup.selectItem(at: 0)
    }

    func rememberRecentSource(_ path: String) {
        let normalized = normalizePath(path)
        guard !normalized.isEmpty else { return }
        recentSourcePaths.removeAll { $0 == normalized }
        recentSourcePaths.insert(normalized, at: 0)
        if recentSourcePaths.count > recentSourceLimit {
            recentSourcePaths.removeSubrange(recentSourceLimit..<recentSourcePaths.count)
        }
        recentSourceDefaults.set(recentSourcePaths, forKey: recentSourceDefaultsKey)
        refreshRecentSourceMenu()
    }

    func rememberRecentDestination(_ path: String) {
        let normalized = normalizePath(path)
        guard !normalized.isEmpty else { return }
        recentDestinationPaths.removeAll { $0 == normalized }
        recentDestinationPaths.insert(normalized, at: 0)
        if recentDestinationPaths.count > recentSourceLimit {
            recentDestinationPaths.removeSubrange(recentSourceLimit..<recentDestinationPaths.count)
        }
        recentSourceDefaults.set(recentDestinationPaths, forKey: recentDestinationDefaultsKey)
        refreshRecentDestinationMenu()
    }

    func currentTransferOptions() -> TransferOptions {
        TransferOptions(
            preScanEnabled: preScanEnabled,
            skipEmptyFoldersEnabled: skipEmptyFoldersEnabled,
            deleteSourceEnabled: deleteSourceEnabled,
            copyXattrsEnabled: copyXattrsEnabled
        )
    }

    // Opties van de lopende overdracht; buiten een overdracht gelden de actuele schermopties.
    func effectiveTransferOptions() -> TransferOptions {
        activeTransferOptions ?? currentTransferOptions()
    }

    func applyTransferOptions(_ options: TransferOptions) {
        preScanEnabled = options.preScanEnabled
        skipEmptyFoldersEnabled = options.skipEmptyFoldersEnabled
        deleteSourceEnabled = options.deleteSourceEnabled
        copyXattrsEnabled = options.copyXattrsEnabled
        preScanCheckbox?.state = preScanEnabled ? .on : .off
        skipEmptyFoldersCheckbox?.state = skipEmptyFoldersEnabled ? .on : .off
        deleteSourceCheckbox?.state = deleteSourceEnabled ? .on : .off
        xattrsCheckbox?.state = copyXattrsEnabled ? .on : .off
    }

    func loadFavoritePresets() -> [FavoriteTransferPreset] {
        guard let data = recentSourceDefaults.data(forKey: favoritePresetsDefaultsKey),
              let decoded = try? JSONDecoder().decode([FavoriteTransferPreset].self, from: data) else { return [] }
        return Array(decoded.prefix(favoritePresetLimit))
    }

    func saveFavoritePresets() {
        guard let data = try? JSONEncoder().encode(favoritePresets) else { return }
        recentSourceDefaults.set(data, forKey: favoritePresetsDefaultsKey)
        refreshFavoriteMenu()
    }

    func setPath(field: NSTextField, newPath: String, history: inout [String], refresh: () -> Void) {
        let trimmed = newPath.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        let current = field.stringValue
        if !current.isEmpty && current != trimmed {
            history.append(current)
            if history.count > 50 { history.removeFirst(history.count - 50) }
        }
        field.stringValue = trimmed
        refresh()
    }

    func popHistory(isSource: Bool) {
        if isSource {
            guard let prev = srcHistory.popLast() else { return }
            srcField.stringValue = prev
            refreshSrc()
        } else {
            guard let prev = dstHistory.popLast() else { return }
            dstField.stringValue = prev
            refreshDst()
        }
    }

    @objc func openSrcItem() {
        navigateIntoSelection(table: srcTable, basePath: srcField.stringValue) { path in
            self.setSrcPath(path, rememberRecent: false)
        }
    }
    @objc func openDstItem() {
        navigateIntoSelection(table: dstTable, basePath: dstField.stringValue) { path in
            self.setDstPath(path, rememberRecent: false)
        }
    }

    func navigateIntoSelection(table: NSTableView, basePath: String, setter: (String) -> Void) {
        let row = table.clickedRow
        guard row >= 0 else { return }
        let adapter = table === srcTable ? srcAdapter : dstAdapter
        guard row < adapter.items.count else { return }
        let name = adapter.items[row].name
        guard name != "Laden..." else { return }
        let fullPath = (basePath as NSString).appendingPathComponent(name)
        var isDir: ObjCBool = false
        if FileManager.default.fileExists(atPath: fullPath, isDirectory: &isDir), isDir.boolValue {
            setter(fullPath)
        }
    }
}
