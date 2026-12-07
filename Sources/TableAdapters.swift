import Cocoa
import Darwin
import NetFS
import ServiceManagement

class TableAdapter: NSObject, NSTableViewDataSource, NSTableViewDelegate {
    struct Item {
        let name: String
        let isDir: Bool
        let modDate: Date
    }
    var items: [Item] = []
    func numberOfRows(in tableView: NSTableView) -> Int { items.count }
    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        let id = NSUserInterfaceItemIdentifier("cell")
        let view: NSTableCellView
        if let existing = tableView.makeView(withIdentifier: id, owner: self) as? NSTableCellView {
            view = existing
        } else {
            view = NSTableCellView(frame: NSRect(x: 0, y: 0, width: tableView.bounds.width, height: 24))
            view.identifier = id
            let tf = NSTextField(frame: NSRect(x: 0, y: 2, width: tableView.bounds.width - 4, height: 20))
            tf.isBordered = false
            tf.isEditable = false
            tf.drawsBackground = false
            view.textField = tf
            view.addSubview(tf)
        }
        let item = items[row]
        if item.name == "Laden..." {
            view.textField?.stringValue = item.name
        } else {
            let prefix = item.isDir ? "📁 " : "📄 "
            view.textField?.stringValue = "\(prefix)\(item.name)"
        }
        return view
    }
}

class TransferQueueAdapter: NSObject, NSTableViewDataSource, NSTableViewDelegate {
    struct Row {
        let id: String
        let position: String
        let items: String
        let srcPath: String
        let dstPath: String
        let options: String
    }

    var rows: [Row] = []

    func numberOfRows(in tableView: NSTableView) -> Int { rows.count }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        guard row >= 0 && row < rows.count else { return nil }
        let item = rows[row]
        let columnId = tableColumn?.identifier.rawValue ?? ""
        let id = NSUserInterfaceItemIdentifier("queueCell_\(columnId)")
        let tf: NSTextField
        if let existing = tableView.makeView(withIdentifier: id, owner: self) as? NSTextField {
            tf = existing
        } else {
            tf = NSTextField(labelWithString: "")
            tf.identifier = id
            tf.lineBreakMode = .byTruncatingMiddle
        }
        switch columnId {
        case "position": tf.stringValue = item.position
        case "items": tf.stringValue = item.items
        case "src": tf.stringValue = item.srcPath
        case "dst": tf.stringValue = item.dstPath
        case "options": tf.stringValue = item.options
        default: tf.stringValue = ""
        }
        return tf
    }
}
