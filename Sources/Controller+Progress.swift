import Cocoa
import Darwin
import NetFS
import ServiceManagement

extension Controller {
    func showProgress(_ message: String, detail: String) {
        let panel = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 780, height: 250),
                            styleMask: [.titled, .closable, .resizable],
                            backing: .buffered,
                            defer: false)
        panel.contentMinSize = NSSize(width: 640, height: 240)
        panel.title = progressWindowTitle()
        panel.titleVisibility = .visible
        panel.titlebarAppearsTransparent = false
        panel.isMovableByWindowBackground = false
        panel.isOpaque = true
        panel.backgroundColor = NSColor.windowBackgroundColor
        panel.level = .floating
        panel.isFloatingPanel = true
        panel.hidesOnDeactivate = false
        let content = panel.contentView ?? NSView(frame: panel.frame)

        let labelWidth = content.bounds.width - 40
        let labelHeight: CGFloat = 20
        let speedY: CGFloat = 205
        let etaY: CGFloat = 182
        let topY: CGFloat = 145
        let midY: CGFloat = 95
        let bottomY: CGFloat = 45

        func makeLine(_ text: String, _ y: CGFloat, alignment: NSTextAlignment = .center, rightInset: CGFloat = 0) -> NSTextField {
            let lbl = NSTextField(labelWithString: text)
            lbl.frame = NSRect(x: 20, y: y, width: labelWidth - rightInset, height: labelHeight)
            lbl.alignment = alignment
            lbl.lineBreakMode = .byTruncatingMiddle
            lbl.textColor = NSColor.labelColor
            lbl.font = NSFont.systemFont(ofSize: 13, weight: .regular)
            lbl.autoresizingMask = [.width, .minYMargin]
            content.addSubview(lbl)
            return lbl
        }

        func makeProgressBar(_ y: CGFloat) -> NSProgressIndicator {
            let bar = NSProgressIndicator(frame: NSRect(x: 20, y: y, width: labelWidth, height: 12))
            bar.minValue = 0
            bar.maxValue = 100
            bar.doubleValue = 0
            bar.isIndeterminate = false
            bar.controlSize = .small
            bar.style = .bar
            bar.autoresizingMask = [.width, .minYMargin]
            content.addSubview(bar)
            return bar
        }

        self.progressBarTop = makeProgressBar(130)
        self.progressBarMid = makeProgressBar(80)
        self.progressBarBottom = makeProgressBar(30)

        self.progressSpeed = makeLine("Snelheid: -", speedY, alignment: .left, rightInset: 190)
        self.progressEta = makeLine("ETA bestand: - | map: - | opdracht: -", etaY, alignment: .left)
        self.progressLabel = makeLine(message, topY)
        self.progressDetail = makeLine(detail, midY)
        self.progressPhase = makeLine("Voorbereiden...", bottomY)
        let cancelButton = NSButton(frame: NSRect(x: content.bounds.width - 190, y: 204, width: 170, height: 26))
        cancelButton.title = "Annuleer overdracht"
        cancelButton.bezelStyle = .rounded
        cancelButton.target = self
        cancelButton.action = #selector(cancelTransfer)
        cancelButton.autoresizingMask = [.minXMargin, .minYMargin]
        content.addSubview(cancelButton)
        self.progressCancelButton = cancelButton

        self.progressIndicator = self.progressBarMid

        self.progressFallbackMessage = message
        self.progressFallbackDetail = detail
        self.progressTransferStartDate = Date()
        self.progressTaskStartDate = nil
        self.isCopying = false
        self.updateProgressBars()
        self.progressWindow = panel
        self.updateStatusItemAppearance()
        panel.center()
        panel.makeKeyAndOrderFront(nil)
        log("Progress gestart: \(message) | \(detail)")
    }

    func hideProgress() {
        progressIndicator?.stopAnimation(nil)
        progressWindow?.orderOut(nil)
        progressWindow = nil
        progressIndicator = nil
        progressLabel = nil
        progressDetail = nil
        progressSpeed = nil
        progressEta = nil
        progressPhase = nil
        progressBarTop = nil
        progressBarMid = nil
        progressBarBottom = nil
        progressCancelButton = nil
        progressPostVerifyBusy = false
        progressFallbackMessage = ""
        progressFallbackDetail = ""
        progressPct = 0
        progressTaskIndex = 0
        progressTaskTotal = 0
        progressTaskName = ""
        progressFileDone = nil
        progressFileTotal = nil
        progressCurrentFile = ""
        progressCurrentPath = ""
        progressCurrentSourcePath = ""
        progressCurrentDestinationPath = ""
        progressEtaText = ""
        progressSpeedText = ""
        progressCurrentFilePercent = nil
        progressTransferStartDate = nil
        progressTaskStartDate = nil
        isCopying = false
        progressTaskOrder = []
        progressTaskFileTotals = [:]
        progressOverallFileTotal = nil
        updateStatusItemAppearance()
        log("Progress gesloten")
    }

    func rsyncProgressMetrics(from line: String) -> (percent: Int, speed: String?, eta: String?, toCheck: String?)? {
        guard let pctRange = line.range(of: #"([0-9]+)%"#, options: .regularExpression),
              let percent = Int(line[pctRange].replacingOccurrences(of: "%", with: "")) else { return nil }

        let speed = line.range(of: #"[0-9]+(?:[.,][0-9]+)?\s*[KMGTPE]?B/s"#, options: [.regularExpression, .caseInsensitive]).map {
            formatSpeedInMBPerSecond(String(line[$0]))
        }
        let eta = line.range(of: #"[0-9]+:[0-9]{2}:[0-9]{2}"#, options: .regularExpression).map {
            String(line[$0])
        }
        let toCheck = line.range(of: #"(?:to-chk|to-check|ir-chk)=[0-9]+/[0-9]+"#, options: .regularExpression).map {
            String(line[$0])
        }
        return (max(0, min(100, percent)), speed, eta, toCheck)
    }

    func rsyncOverallProgressPercent(rawPercent: Int, toCheck: String?, supportsOverallProgress: Bool) -> Int? {
        if supportsOverallProgress {
            return max(0, min(100, rawPercent))
        }
        guard let toCheck else { return nil }
        let cleaned = toCheck
            .replacingOccurrences(of: "to-chk=", with: "")
            .replacingOccurrences(of: "to-check=", with: "")
            .replacingOccurrences(of: "ir-chk=", with: "")
        let parts = cleaned.split(separator: "/")
        guard parts.count == 2,
              let remaining = Int(parts[0].filter(\.isNumber)),
              let total = Int(parts[1].filter(\.isNumber)),
              total > 0 else { return nil }
        let completed = max(0, min(total, total - remaining))
        return max(0, min(100, Int((Double(completed) / Double(total) * 100.0).rounded())))
    }

    func syncRsyncFailureDetails(from output: String, limit: Int = 12) -> [String] {
        let indicators = [
            "rsync:", "rsync error", "error", "failed", "denied", "vanished",
            "no such file", "not permitted", "resource busy", "broken pipe",
            "input/output", "io error", "cannot", "skipping"
        ]
        var seen = Set<String>()
        var details: [String] = []
        for rawLine in output.split(whereSeparator: { $0 == "\n" || $0 == "\r" }) {
            let line = String(rawLine).trimmingCharacters(in: .whitespacesAndNewlines)
            guard !line.isEmpty else { continue }
            let lower = line.lowercased()
            guard indicators.contains(where: { lower.contains($0) }) else { continue }
            let compact = line.replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression)
            let bounded = String(compact.prefix(900))
            guard seen.insert(bounded).inserted else { continue }
            details.append(bounded)
            if details.count >= limit { break }
        }
        return details
    }

    func formatSpeedInMBPerSecond(_ raw: String) -> String {
        let cleaned = raw
            .replacingOccurrences(of: " ", with: "")
            .replacingOccurrences(of: ",", with: ".")
        guard let numberRange = cleaned.range(of: #"[0-9]+(?:\.[0-9]+)?"#, options: .regularExpression),
              let value = Double(cleaned[numberRange]) else {
            return raw
        }

        let lower = cleaned.lowercased()
        let mbps: Double
        if lower.contains("gb/s") {
            mbps = value * 1024.0
        } else if lower.contains("tb/s") {
            mbps = value * 1024.0 * 1024.0
        } else if lower.contains("kb/s") {
            mbps = value / 1024.0
        } else if lower.contains("b/s") && !lower.contains("mb/s") {
            mbps = value / 1024.0 / 1024.0
        } else {
            mbps = value
        }
        return String(format: "%.2f MB/s", mbps)
    }

    func formatEtaDuration(_ interval: TimeInterval) -> String {
        let totalSeconds = max(0, Int(interval.rounded()))
        let hours = totalSeconds / 3600
        let minutes = (totalSeconds % 3600) / 60
        let seconds = totalSeconds % 60
        if hours >= 100 {
            return "\(hours)u \(minutes)m"
        }
        return String(format: "%d:%02d:%02d", hours, minutes, seconds)
    }

    func estimatedEtaText(startedAt: Date?, percent: Int) -> String {
        let pct = max(0, min(100, percent))
        guard pct > 0 else { return "-" }
        if pct >= 100 { return "0:00:00" }
        guard let startedAt = startedAt else { return "-" }
        let elapsed = Date().timeIntervalSince(startedAt)
        guard elapsed >= 2 else { return "-" }
        let remaining = elapsed * (Double(100 - pct) / Double(pct))
        return formatEtaDuration(remaining)
    }

    func updateProgressMetrics(speed: String?, eta: String?) {
        guard speed != nil || eta != nil else { return }
        DispatchQueue.main.async {
            guard self.isCopying else { return }
            if let speed = speed { self.progressSpeedText = speed }
            if let eta = eta { self.progressEtaText = eta }
            self.refreshProgressLines()
        }
    }

    func setPhase(_ text: String) {
        DispatchQueue.main.async {
            self.progressPhase?.stringValue = text
            self.setPostVerifyBusy(text.hasPrefix("Post-verify"))
        }
        log("Fase: \(text)")
    }

    func setPostVerifyBusy(_ busy: Bool) {
        guard let mid = progressBarMid else { return }
        if progressPostVerifyBusy == busy { return }
        progressPostVerifyBusy = busy
        if busy {
            mid.isIndeterminate = true
            mid.startAnimation(nil)
        } else {
            mid.stopAnimation(nil)
            mid.isIndeterminate = false
            mid.doubleValue = Double(max(0, min(100, progressPct)))
        }
    }

    func updateProgressTask(index: Int, total: Int, name: String) {
        DispatchQueue.main.async {
            self.isCopying = true
            self.updateStatusItemAppearance()
            self.progressTaskIndex = index
            self.progressTaskTotal = total
            self.progressTaskName = name
            self.progressCurrentFile = ""
            self.progressCurrentPath = ""
            self.progressCurrentSourcePath = ""
            self.progressCurrentDestinationPath = ""
            if let totalFiles = self.progressTaskFileTotals[name] {
                self.progressFileTotal = totalFiles
                self.progressFileDone = 0
            } else {
                self.progressFileDone = nil
                self.progressFileTotal = nil
            }
            self.progressPct = 0
            self.progressEtaText = ""
            self.progressSpeedText = ""
            self.progressCurrentFilePercent = nil
            self.progressTaskStartDate = Date()
            if self.progressTransferStartDate == nil {
                self.progressTransferStartDate = self.progressTaskStartDate
            }
            self.refreshProgressLines()
        }
    }

    func updateCurrentFileProgress(percent: Int) {
        DispatchQueue.main.async {
            guard self.isCopying else { return }
            self.progressCurrentFilePercent = max(0, min(100, percent))
            self.refreshProgressLines()
        }
    }

    func updateProgressFromRsync(toChk: String?) {
        DispatchQueue.main.async {
            guard self.isCopying else { return }
            if let toChk = toChk {
                let cleaned = toChk
                    .replacingOccurrences(of: "to-chk=", with: "")
                    .replacingOccurrences(of: "to-check=", with: "")
                    .replacingOccurrences(of: "ir-chk=", with: "")
                let parts = cleaned.split(separator: "/")
                if parts.count == 2 {
                    let remaining = Int(parts[0].filter { $0.isNumber })
                    let total = Int(parts[1].filter { $0.isNumber })
                    if let remaining = remaining, let total = total, total > 0 {
                        self.progressFileTotal = total
                        self.progressFileDone = max(0, total - remaining)
                        self.progressPct = Int(round(Double(max(0, total - remaining)) / Double(total) * 100.0))
                    }
                }
            }
            self.refreshProgressLines()
        }
    }

    func updateCurrentFile(from line: String, srcBase: String, dstBase: String, taskName: String) {
        let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        let skipPrefixes = [
            "sending incremental file list",
            "receiving incremental file list",
            "sent ",
            "total size is",
            "total bytes",
            "file list size",
            "created directory",
            "building file list",
            "deleting "
        ]
        if skipPrefixes.contains(where: { trimmed.hasPrefix($0) }) { return }
        if trimmed.contains(" to-check=") || trimmed.contains(" to-chk=") { return }

        var pathCandidate: String
        if trimmed.hasPrefix(rsyncOutFormatMarker) {
            pathCandidate = String(trimmed.dropFirst(rsyncOutFormatMarker.count)).trimmingCharacters(in: .whitespaces)
        } else {
            pathCandidate = trimmed
            if let idx = pathCandidate.firstIndex(of: " ") {
                let prefix = pathCandidate[..<idx]
                if prefix.contains(">") {
                    let next = pathCandidate.index(after: idx)
                    pathCandidate = String(pathCandidate[next...]).trimmingCharacters(in: .whitespaces)
                }
            }
        }
        if pathCandidate.hasPrefix("./") {
            pathCandidate.removeFirst(2)
        }
        if pathCandidate.isEmpty || pathCandidate == "." { return }

        let relPath: String
        if pathCandidate.hasPrefix(taskName + "/") || pathCandidate == taskName || pathCandidate.hasPrefix("/") {
            relPath = pathCandidate
        } else {
            relPath = (taskName as NSString).appendingPathComponent(pathCandidate)
        }

        let name = (pathCandidate as NSString).lastPathComponent
        let srcPath: String
        let dstPath: String
        if relPath.hasPrefix("/") {
            srcPath = relPath
            dstPath = (dstBase as NSString).appendingPathComponent((relPath as NSString).lastPathComponent)
        } else {
            srcPath = (srcBase as NSString).appendingPathComponent(relPath)
            dstPath = (dstBase as NSString).appendingPathComponent(relPath)
        }
        let dstDisplay: String
        let dstPrefix = dstBase.hasSuffix("/") ? dstBase : (dstBase + "/")
        if dstPath.hasPrefix(dstPrefix) {
            dstDisplay = String(dstPath.dropFirst(dstPrefix.count))
        } else {
            dstDisplay = relPath
        }
        let dstDisplayDirRaw = (dstDisplay as NSString).deletingLastPathComponent
        let dstDisplayDir = (dstDisplayDirRaw.isEmpty || dstDisplayDirRaw == ".") ? "/" : dstDisplayDirRaw
        DispatchQueue.main.async {
            guard self.isCopying else { return }
            self.progressCurrentFile = name
            self.progressCurrentSourcePath = srcPath
            self.progressCurrentDestinationPath = dstPath
            self.progressCurrentPath = dstDisplayDir
            self.refreshProgressLines()
        }
    }

    func refreshProgressLines() {
        guard let top = progressLabel, let mid = progressDetail, let bottom = progressPhase else { return }
        let taskName = progressTaskName.isEmpty ? progressFallbackDetail : progressTaskName
        let fileName = progressCurrentFile
        let filePath = progressCurrentPath.isEmpty ? "" : progressCurrentPath
        let percents = computeProgressPercents()
        let topPercentText = "\(percents.file)%"
        let midPercentText = "\(percents.map)%"
        let bottomPercentText = "\(percents.overall)%"

        let speedText = progressSpeedText.isEmpty ? "Snelheid: -" : "Snelheid: \(progressSpeedText)"
        progressSpeed?.stringValue = speedText
        let fileEtaText = progressEtaText.isEmpty ? "-" : progressEtaText
        let mapEtaText = estimatedEtaText(startedAt: progressTaskStartDate, percent: percents.map)
        let totalEtaText = estimatedEtaText(startedAt: progressTransferStartDate, percent: percents.overall)
        progressEta?.stringValue = "ETA bestand: \(fileEtaText) | map: \(mapEtaText) | opdracht: \(totalEtaText)"

        if fileName.isEmpty {
            top.stringValue = "Bestand: wachten op rsync... (\(topPercentText))"
        } else {
            top.stringValue = "Bestand: \(fileName) (\(topPercentText))"
        }

        let pathLine: String
        if !filePath.isEmpty {
            pathLine = "Doelpad: \(filePath) (\(midPercentText))"
        } else {
            pathLine = "Doelpad: bezig met wachtrij... (\(midPercentText))"
        }
        mid.stringValue = pathLine

        let taskLine: String
        if progressTaskTotal > 0 {
            taskLine = "Taak \(progressTaskIndex)/\(progressTaskTotal)"
        } else {
            taskLine = "Taak"
        }
        let countPrefix: String
        if let done = progressFileDone, let total = progressFileTotal {
            countPrefix = "Bestand \(done)/\(total) | "
        } else if !taskName.isEmpty {
            countPrefix = "Taak: \(taskName) | "
        } else {
            countPrefix = ""
        }
        if let overall = computeOverallFileProgress() {
            bottom.stringValue = "\(countPrefix)\(taskLine) (\(bottomPercentText)) | \(overall.done)/\(overall.total) bestanden totaal"
        } else if let done = progressFileDone, let total = progressFileTotal {
            bottom.stringValue = "\(countPrefix)\(taskLine) (\(bottomPercentText)) | \(done)/\(total) bestanden"
        } else {
            bottom.stringValue = "\(countPrefix)\(taskLine) (\(bottomPercentText))"
        }
        updateProgressBars()
    }

    func updateProgressBars() {
        let percents = computeProgressPercents()
        setProgressBar(progressBarTop, percent: percents.file)
        if progressPostVerifyBusy == false {
            setProgressBar(progressBarMid, percent: percents.map)
        }
        setProgressBar(progressBarBottom, percent: percents.overall)
    }

    func setProgressBar(_ bar: NSProgressIndicator?, percent: Int) {
        guard let bar = bar else { return }
        bar.doubleValue = Double(percent)
    }

    func computeProgressPercents() -> (file: Int, map: Int, overall: Int) {
        let mapPct = max(0, min(100, progressPct))
        let filePct: Int
        if let currentFilePercent = progressCurrentFilePercent {
            filePct = max(0, min(100, currentFilePercent))
        } else if let done = progressFileDone, let total = progressFileTotal, total > 0 {
            filePct = Int(round(Double(done) / Double(total) * 100.0))
        } else {
            filePct = mapPct
        }
        let overallPct: Int
        if progressTaskTotal > 0 {
            let completed = Double(progressTaskIndex - 1) + (Double(mapPct) / 100.0)
            overallPct = Int(round((completed / Double(progressTaskTotal)) * 100.0))
        } else {
            overallPct = mapPct
        }
        return (filePct, mapPct, overallPct)
    }

    func computeOverallFileProgress() -> (done: Int, total: Int)? {
        guard let totalAll = progressOverallFileTotal, totalAll > 0 else { return nil }
        if progressTaskOrder.isEmpty { return nil }
        var done = 0
        if progressTaskIndex > 1 {
            for i in 0..<(progressTaskIndex - 1) {
                let name = progressTaskOrder[i]
                if let count = progressTaskFileTotals[name] {
                    done += count
                }
            }
        }
        if let currentTotal = progressTaskFileTotals[progressTaskName], let currentDone = progressFileDone {
            done += min(currentDone, currentTotal)
        }
        return (done, totalAll)
    }
}
