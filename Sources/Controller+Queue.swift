import Cocoa
import Darwin
import NetFS
import ServiceManagement

extension Controller {
    // Wachtrij uit de vorige sessie: nooit uit zichzelf starten, altijd eerst vragen.
    func offerToResumeStoredQueue() {
        guard !pendingTransferQueue.isEmpty, !transferInProgress else { return }
        guard let window, window.isVisible else {
            log("Wachtrij uit vorige sessie (\(pendingTransferQueue.count)) wacht; hoofdvenster is verborgen")
            return
        }

        let count = pendingTransferQueue.count
        let overview = pendingTransferQueue.prefix(5).map { request in
            "• \(summarizeList(request.items, maxItems: 3)) → \(request.dstPath)"
        }.joined(separator: "\n")
        let remaining = count > 5 ? "\n• … (+\(count - 5) meer)" : ""

        NSApp.activate(ignoringOtherApps: true)
        let alert = NSAlert()
        alert.messageText = "Wachtrij van de vorige sessie"
        alert.informativeText = "Er staan nog \(count) opdracht(en) klaar die niet meer zijn uitgevoerd.\n\n\(overview)\(remaining)"
        alert.addButton(withTitle: "Start wachtrij")
        alert.addButton(withTitle: "Laat staan")
        alert.addButton(withTitle: "Wis wachtrij")
        switch alert.runModal() {
        case .alertFirstButtonReturn:
            log("Wachtrij uit vorige sessie hervat door gebruiker: \(count) opdracht(en)")
            startNextQueuedTransferIfIdle(notifyUser: true)
        case .alertSecondButtonReturn:
            log("Wachtrij uit vorige sessie blijft wachten: \(count) opdracht(en)")
        default:
            discardQueuedTransfers(reason: "niet hervat na herstart")
        }
    }

    func startNextQueuedTransferIfIdle(notifyUser: Bool = false) {
        guard !transferInProgress else { return }
        guard !pendingTransferQueue.isEmpty else {
            queueBlockedReason = nil
            updateQueueUI()
            return
        }
        // Een doelmap op een losgekoppeld volume zou anders als gewone map op de opstartschijf
        // worden aangemaakt; de opdracht blijft dan wachten tot het volume er weer is.
        let next = pendingTransferQueue[0]
        let fileManager = FileManager.default
        var unavailable: [String] = []
        if !fileManager.fileExists(atPath: next.srcPath) { unavailable.append("bron \(next.srcPath)") }
        if !fileManager.fileExists(atPath: next.dstPath) { unavailable.append("doel \(next.dstPath)") }
        guard unavailable.isEmpty else {
            let detail = unavailable.joined(separator: " en ")
            queueBlockedReason = "\(detail) niet beschikbaar"
            log("Wachtrij wacht: \(detail) niet beschikbaar voor \(summarizeList(next.items))")
            recordTransferLog(
                status: "WACHTRIJ WACHT",
                relativePath: summarizeList(next.items),
                detail: "\(detail) niet beschikbaar"
            )
            updateQueueUI()
            // Alleen bij een directe handeling van de gebruiker een venster; anders zou de wachtrij
            // opnieuw worden onderbroken door een melding.
            if notifyUser {
                alert("De volgende wachtrij-opdracht kan nog niet starten.\n\nNiet beschikbaar: \(detail)\n\nKoppel het volume en start de wachtrij daarna opnieuw.")
            }
            return
        }
        queueBlockedReason = nil
        pendingTransferQueue.removeFirst()
        updateQueueUI()
        log("Wachtrij: volgende opdracht starten (\(pendingTransferQueue.count) daarna nog wachtend)")
        startTransfer(items: next.items, srcPath: next.srcPath, dstPath: next.dstPath, resumed: next.resumed, options: next.options)
    }

    func queueOptionsSummary(_ options: TransferOptions) -> String {
        var parts: [String] = []
        parts.append(options.preScanEnabled ? "pre-scan" : "geen pre-scan")
        if options.skipEmptyFoldersEnabled { parts.append("lege mappen overslaan") }
        parts.append(options.deleteSourceEnabled ? "bron verwijderen" : "bron behouden")
        if options.copyXattrsEnabled { parts.append("xattrs") }
        return parts.joined(separator: ", ")
    }

    func progressWindowTitle() -> String {
        let queued = pendingTransferQueue.count
        return queued > 0 ? "Overdracht bezig... (+\(queued) in wachtrij)" : "Overdracht bezig..."
    }

    func savePendingTransferQueue() {
        resumeStateQueue.sync {
            if pendingTransferQueue.isEmpty {
                recentSourceDefaults.removeObject(forKey: pendingQueueDefaultsKey)
            } else if let data = try? JSONEncoder().encode(pendingTransferQueue) {
                recentSourceDefaults.set(data, forKey: pendingQueueDefaultsKey)
            }
            recentSourceDefaults.synchronize()
        }
    }

    // Opdrachten waarvan de bronmap intussen is verdwenen, vervallen bij het opstarten.
    func loadPendingTransferQueue() -> [QueuedTransferRequest] {
        guard let data = recentSourceDefaults.data(forKey: pendingQueueDefaultsKey),
              let stored = try? JSONDecoder().decode([QueuedTransferRequest].self, from: data) else { return [] }
        let fileManager = FileManager.default
        var restored: [QueuedTransferRequest] = []
        var droppedItems = 0
        for request in stored {
            let available = request.items.filter {
                fileManager.fileExists(atPath: (request.srcPath as NSString).appendingPathComponent($0))
            }
            droppedItems += request.items.count - available.count
            guard !available.isEmpty else { continue }
            restored.append(
                QueuedTransferRequest(
                    id: request.id,
                    srcPath: request.srcPath,
                    dstPath: request.dstPath,
                    items: available,
                    options: request.options,
                    resumed: request.resumed,
                    queuedAt: request.queuedAt
                )
            )
        }
        if droppedItems > 0 {
            log("Wachtrij hersteld: \(droppedItems) item(s) vervallen omdat de bronmap niet meer bestaat")
        }
        return restored
    }

    func updateQueueUI() {
        savePendingTransferQueue()
        progressWindow?.title = progressWindowTitle()
        guard queueButton != nil else { return }
        let count = pendingTransferQueue.count
        queueButton.title = count > 0 ? "Wachtrij (\(count))" : "Wachtrij"
        queueButton.toolTip = count > 0
            ? "\(count) opdracht(en) wachten op de lopende overdracht"
            : "Geen wachtende opdrachten. Selecties die je tijdens een lopende overdracht start, komen hier."
        refreshQueueWindow()
        updateStatusItemAppearance()
    }

    @objc func toggleQueueWindow() {
        if queueWindow == nil { setupQueueWindow() }
        guard let panel = queueWindow else { return }
        if panel.isVisible {
            panel.orderOut(nil)
            return
        }
        refreshQueueWindow()
        panel.center()
        panel.makeKeyAndOrderFront(nil)
    }

    func setupQueueWindow() {
        let frame = NSRect(x: 0, y: 0, width: 900, height: 380)
        let panel = NSPanel(contentRect: frame,
                            styleMask: [.titled, .closable, .resizable],
                            backing: .buffered,
                            defer: false)
        panel.title = "Wachtrij overdrachten"
        panel.hidesOnDeactivate = false
        panel.isReleasedWhenClosed = false
        panel.contentMinSize = NSSize(width: 640, height: 260)
        let content = panel.contentView ?? NSView(frame: frame)
        let margin: CGFloat = 20

        let header = NSTextField(labelWithString: "")
        header.frame = NSRect(x: margin, y: frame.height - 40, width: frame.width - 2 * margin, height: 20)
        header.lineBreakMode = .byTruncatingMiddle
        header.autoresizingMask = [.width, .minYMargin]
        content.addSubview(header)
        queueHeaderLabel = header

        let scroll = NSScrollView(frame: NSRect(x: margin, y: 70, width: frame.width - 2 * margin, height: frame.height - 130))
        scroll.hasVerticalScroller = true
        scroll.autoresizingMask = [.width, .height]
        let table = NSTableView(frame: scroll.bounds)
        table.autoresizingMask = [.width, .height]
        table.usesAlternatingRowBackgroundColors = true
        table.rowHeight = 22
        table.allowsColumnReordering = false
        table.allowsMultipleSelection = true
        table.allowsEmptySelection = true
        table.headerView = NSTableHeaderView(frame: NSRect(x: 0, y: 0, width: scroll.bounds.width, height: 24))

        func addColumn(_ identifier: String, _ title: String, _ width: CGFloat) {
            let column = NSTableColumn(identifier: NSUserInterfaceItemIdentifier(identifier))
            column.title = title
            column.width = width
            table.addTableColumn(column)
        }
        addColumn("position", "#", 30)
        addColumn("items", "Mappen", 250)
        addColumn("src", "Bron", 190)
        addColumn("dst", "Doel", 190)
        addColumn("options", "Opties", 180)

        table.dataSource = queueAdapter
        table.delegate = queueAdapter
        scroll.documentView = table
        content.addSubview(scroll)
        queueTable = table

        let startButton = NSButton(frame: NSRect(x: margin, y: 20, width: 140, height: 28))
        startButton.title = "Start wachtrij"
        startButton.bezelStyle = .rounded
        startButton.target = self
        startButton.action = #selector(startQueueFromWindow)
        startButton.autoresizingMask = [.maxXMargin, .maxYMargin]
        content.addSubview(startButton)
        queueStartButton = startButton

        let removeButton = NSButton(frame: NSRect(x: margin + 150, y: 20, width: 200, height: 28))
        removeButton.title = "Verwijder geselecteerde"
        removeButton.bezelStyle = .rounded
        removeButton.target = self
        removeButton.action = #selector(removeSelectedQueueItems)
        removeButton.autoresizingMask = [.maxXMargin, .maxYMargin]
        content.addSubview(removeButton)
        queueRemoveButton = removeButton

        let clearButton = NSButton(frame: NSRect(x: margin + 360, y: 20, width: 140, height: 28))
        clearButton.title = "Wis wachtrij"
        clearButton.bezelStyle = .rounded
        clearButton.target = self
        clearButton.action = #selector(clearTransferQueue)
        clearButton.autoresizingMask = [.maxXMargin, .maxYMargin]
        content.addSubview(clearButton)
        queueClearButton = clearButton

        let closeButton = NSButton(frame: NSRect(x: frame.width - margin - 90, y: 20, width: 90, height: 28))
        closeButton.title = "Sluit"
        closeButton.bezelStyle = .rounded
        closeButton.target = self
        closeButton.action = #selector(closeQueueWindow)
        closeButton.autoresizingMask = [.minXMargin, .maxYMargin]
        content.addSubview(closeButton)

        queueWindow = panel
        refreshQueueWindow()
    }

    @objc func startQueueFromWindow() {
        guard !transferInProgress else {
            alert("Er loopt al een overdracht. De wachtrij gaat daarna vanzelf verder.")
            return
        }
        guard !pendingTransferQueue.isEmpty else { return }
        log("Wachtrij handmatig gestart vanuit het wachtrijvenster")
        startNextQueuedTransferIfIdle(notifyUser: true)
    }

    @objc func closeQueueWindow() {
        queueWindow?.orderOut(nil)
    }

    func refreshQueueWindow() {
        guard let panel = queueWindow else { return }
        // Bewaar de selectie op opdracht-id: rijnummers schuiven op zodra een opdracht aan de beurt is.
        let selectedIds = Set((queueTable?.selectedRowIndexes ?? IndexSet())
            .compactMap { $0 >= 0 && $0 < queueAdapter.rows.count ? queueAdapter.rows[$0].id : nil })
        queueAdapter.rows = pendingTransferQueue.enumerated().map { index, request in
            TransferQueueAdapter.Row(
                id: request.id,
                position: "\(index + 1)",
                items: "\(request.items.count)x \(summarizeList(request.items, maxItems: 3))",
                srcPath: request.srcPath,
                dstPath: request.dstPath,
                options: queueOptionsSummary(request.options)
            )
        }
        queueTable?.reloadData()
        if !selectedIds.isEmpty, let table = queueTable {
            var restored = IndexSet()
            for (index, row) in queueAdapter.rows.enumerated() where selectedIds.contains(row.id) {
                restored.insert(index)
            }
            table.selectRowIndexes(restored, byExtendingSelection: false)
        }
        let count = pendingTransferQueue.count
        let running = transferInProgress ? "Bezig met een overdracht" : "Geen overdracht actief"
        if let blocked = queueBlockedReason, count > 0 {
            queueHeaderLabel?.stringValue = "Wachtrij wacht: \(blocked). \(count) opdracht(en) klaar; start opnieuw zodra het volume er weer is."
        } else {
            queueHeaderLabel?.stringValue = count > 0
                ? "\(running). \(count) opdracht(en) in de wachtrij; deze starten automatisch na elkaar."
                : "\(running). De wachtrij is leeg."
        }
        queueRemoveButton?.isEnabled = count > 0
        queueClearButton?.isEnabled = count > 0
        queueStartButton?.isEnabled = count > 0 && !transferInProgress
        guard panel.isVisible else { return }
        panel.displayIfNeeded()
    }

    @objc func removeSelectedQueueItems() {
        guard let table = queueTable else { return }
        // Verwijder op id, zodat een intussen gestarte opdracht de rijnummers niet kan verschuiven.
        let selectedIds = Set(table.selectedRowIndexes
            .compactMap { $0 >= 0 && $0 < queueAdapter.rows.count ? queueAdapter.rows[$0].id : nil })
        let removed = pendingTransferQueue.filter { selectedIds.contains($0.id) }
        guard !removed.isEmpty else {
            alert("Selecteer eerst één of meer wachtende opdrachten.")
            return
        }
        pendingTransferQueue.removeAll { selectedIds.contains($0.id) }
        for request in removed {
            log("Uit wachtrij verwijderd: \(request.items.joined(separator: ", ")) | bron: \(request.srcPath) | doel: \(request.dstPath)")
            recordTransferLog(
                status: "WACHTRIJ VERWIJDERD",
                relativePath: summarizeList(request.items),
                detail: "bronmap: \(request.srcPath) | doelmap: \(request.dstPath)"
            )
        }
        updateQueueUI()
    }

    @objc func clearTransferQueue() {
        let count = pendingTransferQueue.count
        guard count > 0 else { return }
        let confirm = NSAlert()
        confirm.messageText = "Hele wachtrij wissen?"
        confirm.informativeText = "\(count) wachtende opdracht(en) worden niet uitgevoerd. Een lopende overdracht gaat gewoon door."
        confirm.addButton(withTitle: "Wis wachtrij")
        confirm.addButton(withTitle: "Annuleer")
        guard confirm.runModal() == .alertFirstButtonReturn else { return }
        discardQueuedTransfers(reason: "handmatig gewist")
    }

    func discardQueuedTransfers(reason: String) {
        let removed = pendingTransferQueue
        guard !removed.isEmpty else { return }
        pendingTransferQueue.removeAll()
        for request in removed {
            log("Uit wachtrij verwijderd (\(reason)): \(request.items.joined(separator: ", ")) | bron: \(request.srcPath) | doel: \(request.dstPath)")
        }
        recordTransferLog(status: "WACHTRIJ GEWIST", relativePath: "\(removed.count) opdracht(en)", detail: reason)
        updateQueueUI()
    }
}
