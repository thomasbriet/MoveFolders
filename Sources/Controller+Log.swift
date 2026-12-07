import Cocoa
import Darwin
import NetFS
import ServiceManagement

extension Controller {
    func setupTransferLogWindow() {
        let panel = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 920, height: 480),
                            styleMask: [.titled, .closable, .resizable],
                            backing: .buffered,
                            defer: false)
        panel.title = "Overdrachtslog"
        panel.hidesOnDeactivate = false
        panel.isReleasedWhenClosed = false
        panel.contentMinSize = NSSize(width: 620, height: 280)

        let scroll = NSScrollView(frame: panel.contentView?.bounds ?? .zero)
        scroll.hasVerticalScroller = true
        scroll.hasHorizontalScroller = true
        scroll.autoresizingMask = [.width, .height]
        let textView = NSTextView(frame: scroll.bounds)
        textView.isEditable = false
        textView.isSelectable = true
        textView.isRichText = false
        textView.usesFindBar = true
        textView.isIncrementalSearchingEnabled = true
        textView.isHorizontallyResizable = true
        textView.isVerticallyResizable = true
        textView.autoresizingMask = [.width]
        textView.textContainer?.widthTracksTextView = false
        textView.textContainer?.containerSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        textView.font = NSFont.monospacedSystemFont(ofSize: 12, weight: .regular)
        textView.drawsBackground = true
        textView.backgroundColor = NSColor.textBackgroundColor
        textView.textColor = NSColor.textColor
        textView.string = recentTransferLogText()
        scroll.documentView = textView
        panel.contentView?.addSubview(scroll)

        transferLogWindow = panel
        transferLogTextView = textView
        textView.scrollToEndOfDocument(nil)
    }

    func transferLogArchiveURL(_ index: Int) -> URL {
        transferLogURL.deletingLastPathComponent().appendingPathComponent("overdrachten.\(index).log")
    }

    // Alleen aanroepen op transferLogQueue.
    func rotateTransferLog() throws {
        let fm = FileManager.default
        transferLogFileHandle?.synchronizeFile()
        transferLogFileHandle?.closeFile()
        transferLogFileHandle = nil
        try? fm.removeItem(at: transferLogArchiveURL(transferLogArchiveCount))
        for index in stride(from: transferLogArchiveCount - 1, through: 1, by: -1) where fm.fileExists(atPath: transferLogArchiveURL(index).path) {
            try fm.moveItem(at: transferLogArchiveURL(index), to: transferLogArchiveURL(index + 1))
        }
        try fm.moveItem(at: transferLogURL, to: transferLogArchiveURL(1))
        fm.createFile(atPath: transferLogURL.path, contents: nil)
        transferLogFileHandle = try FileHandle(forWritingTo: transferLogURL)
        transferLogBytes = 0
    }

    func recentTransferLogText(maxBytes: UInt64 = 5 * 1024 * 1024) -> String {
        return transferLogQueue.sync {
            transferLogFileHandle?.synchronizeFile()
            guard FileManager.default.fileExists(atPath: transferLogURL.path),
                  let handle = try? FileHandle(forReadingFrom: transferLogURL) else {
                return "Nog geen overdrachten gelogd.\n"
            }
            defer { handle.closeFile() }
            let size = (try? FileManager.default.attributesOfItem(atPath: transferLogURL.path)[.size] as? NSNumber)?.uint64Value ?? 0
            let start = size > maxBytes ? size - maxBytes : 0
            handle.seek(toFileOffset: start)
            let data = handle.readDataToEndOfFile()
            var text = String(decoding: data, as: UTF8.self)
            if start > 0, let newline = text.firstIndex(of: "\n") {
                text = String(text[text.index(after: newline)...])
                text = "— Alleen de laatste 5 MB wordt hier getoond; oudere regels staan in het volledige logbestand en in overdrachten.1–\(transferLogArchiveCount).log. —\n" + text
            }
            return text.isEmpty ? "Nog geen overdrachten gelogd.\n" : text
        }
    }

    func showTransferLogWindow() {
        transferLogPendingWindowText = ""
        if transferLogWindow == nil {
            setupTransferLogWindow()
        } else {
            transferLogTextView?.string = recentTransferLogText()
            transferLogTextView?.scrollToEndOfDocument(nil)
        }
        transferLogWindow?.center()
        transferLogWindow?.makeKeyAndOrderFront(nil)
    }

    @objc func toggleTransferLog() {
        guard let win = transferLogWindow else {
            showTransferLogWindow()
            return
        }
        if win.isVisible {
            win.orderOut(nil)
        } else {
            showTransferLogWindow()
        }
    }

    func transferLogIsNearBottom(_ textView: NSTextView, tolerance: CGFloat = 36) -> Bool {
        let visibleRect = textView.visibleRect
        let contentMaxY = textView.bounds.maxY
        return contentMaxY - visibleRect.maxY <= tolerance
    }

    func enqueueTransferLogWindowUpdate(_ line: String) {
        guard transferLogWindow?.isVisible == true, transferLogTextView != nil else { return }
        transferLogPendingWindowText += line
        guard !transferLogWindowFlushScheduled else { return }

        transferLogWindowFlushScheduled = true
        DispatchQueue.main.asyncAfter(deadline: .now() + transferLogWindowRefreshInterval) {
            self.flushTransferLogWindowUpdates()
        }
    }

    func flushTransferLogWindowUpdates() {
        transferLogWindowFlushScheduled = false
        let pendingText = transferLogPendingWindowText
        transferLogPendingWindowText = ""
        guard !pendingText.isEmpty,
              transferLogWindow?.isVisible == true,
              let textView = transferLogTextView,
              let storage = textView.textStorage else { return }

        let shouldFollowTail = transferLogIsNearBottom(textView)
        let attrs: [NSAttributedString.Key: Any] = [
            .foregroundColor: NSColor.textColor,
            .font: textView.font ?? NSFont.monospacedSystemFont(ofSize: 12, weight: .regular)
        ]
        storage.append(NSAttributedString(string: pendingText, attributes: attrs))
        if shouldFollowTail {
            textView.layoutManager?.ensureLayout(for: textView.textContainer!)
            textView.scrollRangeToVisible(NSRange(location: storage.length, length: 0))
        }
    }

    func recordTransferLog(status: String, relativePath: String, srcBase: String? = nil, dstBase: String? = nil, detail: String? = nil) {
        let timestamp = transferLogFormatterQueue.sync { transferLogFormatter.string(from: Date()) }
        let cleanPath = relativePath.replacingOccurrences(of: "\n", with: " ").replacingOccurrences(of: "\r", with: " ")
        var parts = ["[\(timestamp)]", status, cleanPath]
        if let srcBase = srcBase, !srcBase.isEmpty {
            parts.append("bron: \((srcBase as NSString).appendingPathComponent(cleanPath))")
        }
        if let dstBase = dstBase, !dstBase.isEmpty {
            parts.append("doel: \((dstBase as NSString).appendingPathComponent(cleanPath))")
        }
        if let detail = detail, !detail.isEmpty {
            parts.append(detail.replacingOccurrences(of: "\n", with: " ").replacingOccurrences(of: "\r", with: " "))
        }
        let line = parts.joined(separator: " | ") + "\n"

        transferLogQueue.async {
            do {
                let directory = self.transferLogURL.deletingLastPathComponent()
                try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
                if !FileManager.default.fileExists(atPath: self.transferLogURL.path) {
                    FileManager.default.createFile(atPath: self.transferLogURL.path, contents: nil)
                }
                if self.transferLogFileHandle == nil {
                    self.transferLogFileHandle = try FileHandle(forWritingTo: self.transferLogURL)
                    self.transferLogBytes = self.transferLogFileHandle?.seekToEndOfFile() ?? 0
                }
                if let data = line.data(using: .utf8) {
                    if self.transferLogBytes > 0 && self.transferLogBytes + UInt64(data.count) > self.transferLogMaxBytes {
                        try self.rotateTransferLog()
                    }
                    self.transferLogFileHandle?.write(data)
                    self.transferLogBytes += UInt64(data.count)
                }
            } catch {
                print("MoveFolders overdrachtslog kon niet worden geschreven: \(error.localizedDescription)")
            }

            DispatchQueue.main.async {
                self.enqueueTransferLogWindowUpdate(line)
            }
        }
    }

    func setupDebugWindow() {
        let panel = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 700, height: 300),
                            styleMask: [.titled, .closable, .resizable],
                            backing: .buffered,
                            defer: false)
        panel.title = "Debug logs"
        panel.hidesOnDeactivate = false
        panel.isReleasedWhenClosed = false

        let scroll = NSScrollView(frame: panel.contentView?.bounds ?? .zero)
        scroll.hasVerticalScroller = true
        scroll.autoresizingMask = [.width, .height]
        let textView = NSTextView(frame: scroll.bounds)
        textView.isEditable = false
        textView.isSelectable = true
        textView.font = NSFont.monospacedSystemFont(ofSize: 12, weight: .regular)
        textView.drawsBackground = true
        textView.backgroundColor = NSColor.black
        textView.textColor = NSColor.white
        textView.insertionPointColor = NSColor.white
        textView.selectedTextAttributes = [.backgroundColor: NSColor.darkGray, .foregroundColor: NSColor.white]
        textView.typingAttributes = [.foregroundColor: NSColor.white]
        textView.autoresizingMask = [.width, .height]
        scroll.documentView = textView
        panel.contentView?.addSubview(scroll)

        self.debugWindow = panel
        self.debugTextView = textView
    }

    func showDebugWindow() {
        let recentText = debugLogQueue.sync { () -> String in
            debugLogPendingWindowLines.removeAll(keepingCapacity: true)
            return debugLogRecentLines.joined()
        }
        debugTextView?.string = recentText
        debugTextView?.scrollToEndOfDocument(nil)
        debugWindow?.center()
        debugWindow?.makeKeyAndOrderFront(nil)
    }

    @objc func toggleDebug() {
        guard let win = debugWindow else {
            setupDebugWindow()
            showDebugWindow()
            return
        }
        if win.isVisible {
            win.orderOut(nil)
        } else {
            showDebugWindow()
        }
    }

    func enqueueDebugLog(_ line: String) {
        debugLogQueue.async {
            self.debugLogRecentLines.append(line)
            if self.debugLogRecentLines.count > self.debugLogRecentLineLimit + 500 {
                let removeCount = self.debugLogRecentLines.count - self.debugLogRecentLineLimit
                self.debugLogRecentLines.removeFirst(removeCount)
            }
            self.debugLogPendingWindowLines.append(line)
            if self.debugLogPendingWindowLines.count > self.debugLogRecentLineLimit + 500 {
                let removeCount = self.debugLogPendingWindowLines.count - self.debugLogRecentLineLimit
                self.debugLogPendingWindowLines.removeFirst(removeCount)
            }
            guard !self.debugLogFlushRequested else { return }
            self.debugLogFlushRequested = true
            DispatchQueue.main.asyncAfter(deadline: .now() + self.debugLogWindowRefreshInterval) {
                self.flushDebugLogWindowUpdates()
            }
        }
    }

    func flushDebugLogWindowUpdates() {
        let pendingText = debugLogQueue.sync { () -> String in
            debugLogFlushRequested = false
            let text = debugLogPendingWindowLines.joined()
            debugLogPendingWindowLines.removeAll(keepingCapacity: true)
            return text
        }
        guard !pendingText.isEmpty,
              debugWindow?.isVisible == true,
              let textView = debugTextView,
              let storage = textView.textStorage else { return }

        let shouldFollowTail = transferLogIsNearBottom(textView)
        let attrs: [NSAttributedString.Key: Any] = [
            .foregroundColor: NSColor.white,
            .font: textView.font ?? NSFont.monospacedSystemFont(ofSize: 12, weight: .regular)
        ]
        storage.append(NSAttributedString(string: pendingText, attributes: attrs))
        if storage.length > 250_000 {
            storage.deleteCharacters(in: NSRange(location: 0, length: storage.length - 200_000))
        }
        if shouldFollowTail {
            textView.scrollRangeToVisible(NSRange(location: storage.length, length: 0))
        }
    }

    func log(_ message: String) {
        let ts = logFormatterQueue.sync { logFormatter.string(from: Date()) }
        let line = "[\(ts)] \(message)"
        print(line)
        enqueueDebugLog(line + "\n")
    }
}
