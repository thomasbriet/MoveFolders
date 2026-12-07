import Cocoa
import Darwin
import NetFS
import ServiceManagement

enum MismatchKind { case missingDest, timeDiff, sizeDiff, extraDest }
struct Mismatch { let kind: MismatchKind; let relPath: String }

struct MismatchDetail {
    let kind: MismatchKind
    let relPath: String
    let reason: String
    let srcInfo: String
    let dstInfo: String
    let canOverwrite: Bool
    var selected: Bool
}

struct FileEntry {
    let size: Int64?
    let modDate: Date?
}

class MismatchTableAdapter: NSObject, NSTableViewDataSource, NSTableViewDelegate {
    var rows: [MismatchDetail]
    var selectionChanged: (() -> Void)?

    init(rows: [MismatchDetail]) {
        self.rows = rows
    }

    func numberOfRows(in tableView: NSTableView) -> Int { rows.count }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        guard row >= 0 && row < rows.count else { return nil }
        let item = rows[row]
        let columnId = tableColumn?.identifier.rawValue ?? ""

        if columnId == "check" {
            let id = NSUserInterfaceItemIdentifier("checkCell")
            let btn: NSButton
            if let existing = tableView.makeView(withIdentifier: id, owner: self) as? NSButton {
                btn = existing
            } else {
                btn = NSButton(frame: NSRect(x: 6, y: 2, width: 18, height: 18))
                btn.setButtonType(.switch)
                btn.title = ""
                btn.identifier = id
                btn.target = self
                btn.action = #selector(toggleSelection(_:))
            }
            btn.tag = row
            btn.state = item.selected ? .on : .off
            btn.isEnabled = item.canOverwrite
            return btn
        }

        let id = NSUserInterfaceItemIdentifier("textCell_\(columnId)")
        let tf: NSTextField
        if let existing = tableView.makeView(withIdentifier: id, owner: self) as? NSTextField {
            tf = existing
        } else {
            tf = NSTextField(labelWithString: "")
            tf.identifier = id
            tf.lineBreakMode = .byTruncatingMiddle
        }

        switch columnId {
        case "path": tf.stringValue = item.relPath
        case "reason": tf.stringValue = item.reason
        case "src": tf.stringValue = item.srcInfo
        case "dst": tf.stringValue = item.dstInfo
        default: tf.stringValue = ""
        }
        return tf
    }

    @objc func toggleSelection(_ sender: NSButton) {
        let idx = sender.tag
        guard idx >= 0 && idx < rows.count else { return }
        guard rows[idx].canOverwrite else {
            sender.state = .off
            return
        }
        rows[idx].selected = sender.state == .on
        selectionChanged?()
    }

    func setAll(_ selected: Bool) {
        var changed = false
        for idx in rows.indices {
            guard rows[idx].canOverwrite else { continue }
            if rows[idx].selected != selected {
                rows[idx].selected = selected
                changed = true
            }
        }
        if changed { selectionChanged?() }
    }

    func invertSelection() {
        var changed = false
        for idx in rows.indices {
            guard rows[idx].canOverwrite else { continue }
            rows[idx].selected.toggle()
            changed = true
        }
        if changed { selectionChanged?() }
    }

    func selectWhere(_ predicate: (MismatchDetail) -> Bool) {
        var changed = false
        for idx in rows.indices {
            guard rows[idx].canOverwrite else { continue }
            let newValue = predicate(rows[idx])
            if rows[idx].selected != newValue {
                rows[idx].selected = newValue
                changed = true
            }
        }
        if changed { selectionChanged?() }
    }
}

class MismatchWindowController: NSObject, NSWindowDelegate {
    enum Result { case overwrite([MismatchDetail]), skip }

    private let adapter: MismatchTableAdapter
    private let window: NSWindow
    private let headerLabel: NSTextField
    private let overwriteButton: NSButton
    private let skipButton: NSButton
    private let selectAllButton: NSButton
    private let selectNoneButton: NSButton
    private let invertButton: NSButton
    private let selectNewerButton: NSButton
    private let tableView: NSTableView
    private let headerBaseText: String
    private var result: Result = .skip

    init(details: [MismatchDetail], headerText: String = "Selecteer bestanden om te overschrijven:") {
        self.adapter = MismatchTableAdapter(rows: details)
        self.headerBaseText = headerText

        let frame = NSRect(x: 0, y: 0, width: 1100, height: 520)
        self.window = NSWindow(contentRect: frame, styleMask: [.titled, .closable, .resizable], backing: .buffered, defer: false)
        self.window.title = "Mismatchs gevonden"

        let content = window.contentView!
        let margin: CGFloat = 20
        let topLabel = NSTextField(labelWithString: headerText)
        topLabel.frame = NSRect(x: margin, y: frame.height - 40, width: frame.width - 2 * margin, height: 20)
        content.addSubview(topLabel)
        headerLabel = topLabel

        let scroll = NSScrollView(frame: NSRect(x: margin, y: 70, width: frame.width - 2 * margin, height: frame.height - 130))
        scroll.hasVerticalScroller = true
        scroll.autoresizingMask = [.width, .height]
        let table = NSTableView(frame: scroll.bounds)
        table.autoresizingMask = [.width, .height]
        table.usesAlternatingRowBackgroundColors = true
        table.rowHeight = 22
        table.allowsColumnReordering = false
        table.allowsMultipleSelection = false
        table.allowsEmptySelection = true
        table.headerView = NSTableHeaderView(frame: NSRect(x: 0, y: 0, width: scroll.bounds.width, height: 24))

        let colCheck = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("check"))
        colCheck.title = ""
        colCheck.width = 30
        colCheck.minWidth = 30
        colCheck.maxWidth = 30
        table.addTableColumn(colCheck)

        let colPath = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("path"))
        colPath.title = "Bestand"
        colPath.width = 420
        table.addTableColumn(colPath)

        let colReason = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("reason"))
        colReason.title = "Mismatch"
        colReason.width = 180
        table.addTableColumn(colReason)

        let colSrc = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("src"))
        colSrc.title = "Bron (grootte | datum)"
        colSrc.width = 200
        table.addTableColumn(colSrc)

        let colDst = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("dst"))
        colDst.title = "Doel (grootte | datum)"
        colDst.width = 200
        table.addTableColumn(colDst)

        table.dataSource = adapter
        table.delegate = adapter
        tableView = table
        scroll.documentView = table
        content.addSubview(scroll)

        selectAllButton = NSButton(frame: NSRect(x: margin, y: 20, width: 90, height: 28))
        selectAllButton.title = "Alles"
        selectAllButton.bezelStyle = .rounded
        selectAllButton.autoresizingMask = [.maxXMargin, .maxYMargin]
        content.addSubview(selectAllButton)

        selectNoneButton = NSButton(frame: NSRect(x: margin + 100, y: 20, width: 90, height: 28))
        selectNoneButton.title = "Niets"
        selectNoneButton.bezelStyle = .rounded
        selectNoneButton.autoresizingMask = [.maxXMargin, .maxYMargin]
        content.addSubview(selectNoneButton)

        invertButton = NSButton(frame: NSRect(x: margin + 200, y: 20, width: 100, height: 28))
        invertButton.title = "Inverteer"
        invertButton.bezelStyle = .rounded
        invertButton.autoresizingMask = [.maxXMargin, .maxYMargin]
        content.addSubview(invertButton)

        selectNewerButton = NSButton(frame: NSRect(x: margin + 310, y: 20, width: 190, height: 28))
        selectNewerButton.title = "Alleen bron nieuwer"
        selectNewerButton.bezelStyle = .rounded
        selectNewerButton.autoresizingMask = [.maxXMargin, .maxYMargin]
        content.addSubview(selectNewerButton)

        overwriteButton = NSButton(frame: NSRect(x: frame.width - 300, y: 20, width: 200, height: 28))
        overwriteButton.title = "Overschrijven geselecteerd"
        overwriteButton.bezelStyle = .rounded
        overwriteButton.autoresizingMask = [.minXMargin, .maxYMargin]
        content.addSubview(overwriteButton)

        skipButton = NSButton(frame: NSRect(x: frame.width - 90, y: 20, width: 70, height: 28))
        skipButton.title = "Overslaan"
        skipButton.bezelStyle = .rounded
        skipButton.autoresizingMask = [.minXMargin, .maxYMargin]
        content.addSubview(skipButton)

        super.init()

        overwriteButton.target = self
        overwriteButton.action = #selector(overwriteAction(_:))
        skipButton.target = self
        skipButton.action = #selector(skipAction(_:))
        selectAllButton.target = self
        selectAllButton.action = #selector(selectAllAction(_:))
        selectNoneButton.target = self
        selectNoneButton.action = #selector(selectNoneAction(_:))
        invertButton.target = self
        invertButton.action = #selector(invertAction(_:))
        selectNewerButton.target = self
        selectNewerButton.action = #selector(selectNewerAction(_:))

        overwriteButton.keyEquivalent = "\r"
        skipButton.keyEquivalent = "\u{1b}"
        selectAllButton.keyEquivalent = "a"
        selectAllButton.keyEquivalentModifierMask = [.command]

        adapter.selectionChanged = { [weak self] in
            self?.updateButtons()
            self?.tableView.reloadData()
        }
        updateButtons()

        window.center()
        window.delegate = self
    }

    func runModal() -> Result {
        window.makeKeyAndOrderFront(nil)
        NSApp.runModal(for: window)
        return result
    }

    private func updateButtons() {
        let hasSelection = adapter.rows.contains { $0.selected }
        overwriteButton.isEnabled = hasSelection
        skipButton.isEnabled = true
        let selectableCount = adapter.rows.filter { $0.canOverwrite }.count
        let selectedCount = adapter.rows.filter { $0.selected }.count
        headerLabel.stringValue = "\(headerBaseText) \(selectedCount)/\(selectableCount) geselecteerd"
    }

    @objc private func overwriteAction(_ sender: Any) {
        let selected = adapter.rows.filter { $0.selected }
        guard !selected.isEmpty else { return }
        result = .overwrite(selected)
        NSApp.stopModal()
        window.orderOut(nil)
    }

    @objc private func skipAction(_ sender: Any) {
        result = .skip
        NSApp.stopModal()
        window.orderOut(nil)
    }

    @objc private func selectAllAction(_ sender: Any) {
        adapter.setAll(true)
        tableView.reloadData()
    }

    @objc private func selectNoneAction(_ sender: Any) {
        adapter.setAll(false)
        tableView.reloadData()
    }

    @objc private func invertAction(_ sender: Any) {
        adapter.invertSelection()
        tableView.reloadData()
    }

    @objc private func selectNewerAction(_ sender: Any) {
        adapter.selectWhere { row in row.reason.contains("Bron nieuwer") || row.kind == .missingDest }
        tableView.reloadData()
    }

    func windowWillClose(_ notification: Notification) {
        result = .skip
        NSApp.stopModal()
    }
}
