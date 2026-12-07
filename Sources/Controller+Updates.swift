import Cocoa
import Darwin
import NetFS
import ServiceManagement

extension Controller {
    @objc func checkForUpdates() {
        performUpdateCheck(isAutomatic: false)
    }

    func finishUpdateCheck(errorMessage: String?, isAutomatic: Bool) {
        updateCheckInProgress = false
        updatesButton?.isEnabled = true
        guard let errorMessage else { return }
        log("Updatecontrole mislukt: \(errorMessage)")
        if !isAutomatic {
            alert("Updatecontrole mislukt:\n\(errorMessage)")
        }
    }

    func performUpdateCheck(isAutomatic: Bool) {
        guard !updateCheckInProgress else {
            if !isAutomatic { alert("Updatecontrole is al bezig.") }
            return
        }
        guard updateGitHubOwner != "TODO_GITHUB_OWNER", updateGitHubOwner.isEmpty == false else {
            let message = "Updatecontrole is nog niet gekoppeld aan GitHub. Stel updateGitHubOwner/updateGitHubRepo in en publiceer releases met een .pkg installer."
            log(message)
            if !isAutomatic { alert(message) }
            return
        }
        guard let url = URL(string: "https://api.github.com/repos/\(updateGitHubOwner)/\(updateGitHubRepo)/releases/latest") else {
            let message = "Update-URL is ongeldig."
            log(message)
            if !isAutomatic { alert(message) }
            return
        }

        updateCheckInProgress = true
        updatesButton?.isEnabled = false
        log("\(isAutomatic ? "Automatische updatecontrole" : "Updatecontrole") start: \(url.absoluteString)")
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 20)
        let currentVersion = (Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String) ?? "0"
        request.setValue("MoveFolders/\(currentVersion)", forHTTPHeaderField: "User-Agent")
        let task = URLSession.shared.dataTask(with: request) { data, response, error in
            if let error = error {
                DispatchQueue.main.async {
                    self.finishUpdateCheck(errorMessage: error.localizedDescription, isAutomatic: isAutomatic)
                }
                return
            }
            if let http = response as? HTTPURLResponse, !(200...299).contains(http.statusCode) {
                DispatchQueue.main.async {
                    self.finishUpdateCheck(errorMessage: "GitHub gaf HTTP \(http.statusCode).", isAutomatic: isAutomatic)
                }
                return
            }
            guard let data = data else {
                DispatchQueue.main.async {
                    self.finishUpdateCheck(errorMessage: "Geen response ontvangen.", isAutomatic: isAutomatic)
                }
                return
            }
            guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                DispatchQueue.main.async {
                    self.finishUpdateCheck(errorMessage: "De response kon niet worden gelezen.", isAutomatic: isAutomatic)
                }
                return
            }
            if let message = json["message"] as? String, json["tag_name"] == nil {
                DispatchQueue.main.async {
                    self.finishUpdateCheck(errorMessage: message, isAutomatic: isAutomatic)
                }
                return
            }

            let latestVersion = (json["tag_name"] as? String) ?? (json["name"] as? String) ?? ""
            let releaseURLString = (json["html_url"] as? String) ?? ""
            let assets = json["assets"] as? [[String: Any]] ?? []
            let pkgURLString = assets.compactMap { asset -> String? in
                guard let name = asset["name"] as? String,
                      name.lowercased().hasSuffix(".pkg") else { return nil }
                return asset["browser_download_url"] as? String
            }.first

            DispatchQueue.main.async {
                self.finishUpdateCheck(errorMessage: nil, isAutomatic: isAutomatic)
                self.handleUpdateResult(
                    latestVersion: latestVersion,
                    releaseURLString: releaseURLString,
                    packageURLString: pkgURLString,
                    showNoUpdateAlert: !isAutomatic
                )
            }
        }
        task.resume()
    }

    func handleUpdateResult(latestVersion: String, releaseURLString: String, packageURLString: String?, showNoUpdateAlert: Bool) {
        let currentVersion = (Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String) ?? "0"
        guard compareVersions(latestVersion, currentVersion) == .orderedDescending else {
            log("Updatecontrole klaar: huidige versie \(currentVersion), laatste versie \(latestVersion.isEmpty ? "-" : latestVersion)")
            if showNoUpdateAlert {
                alert("Je gebruikt de nieuwste versie.\nHuidig: \(currentVersion)\nLaatste: \(latestVersion.isEmpty ? "-" : latestVersion)")
            }
            return
        }

        log("Update beschikbaar: huidig \(currentVersion), nieuw \(latestVersion)")
        // Haal eerst de wijzigingen op, zodat ook overgeslagen tussenversies zichtbaar zijn.
        fetchReleaseNotes(sinceVersion: currentVersion, upToVersion: latestVersion, releaseTag: latestVersion) { notes in
            self.presentUpdateAlert(
                currentVersion: currentVersion,
                latestVersion: latestVersion,
                releaseURLString: releaseURLString,
                packageURLString: packageURLString,
                notes: notes
            )
        }
    }

    func presentUpdateAlert(currentVersion: String, latestVersion: String, releaseURLString: String, packageURLString: String?, notes: String?) {
        NSApp.activate(ignoringOtherApps: true)
        let alert = NSAlert()
        alert.messageText = "Update beschikbaar"
        var info = "Huidig: \(currentVersion)\nNieuw: \(latestVersion)\n\nMoveFolders downloadt de installer en sluit daarna, zodat de update de bestaande app kan vervangen."
        if notes == nil {
            info += "\n\nDe lijst met wijzigingen kon niet worden opgehaald; die staat wel op de release-pagina."
        }
        alert.informativeText = info
        if let notes = notes, !notes.isEmpty {
            alert.accessoryView = makeReleaseNotesView(notes)
        }
        let hasPackage = packageURLString != nil
        if hasPackage {
            alert.addButton(withTitle: "Download en open installer")
        }
        alert.addButton(withTitle: "Open release")
        alert.addButton(withTitle: "Later")
        let response = alert.runModal()

        if hasPackage, response == .alertFirstButtonReturn, let pkgURLString = packageURLString, let pkgURL = URL(string: pkgURLString) {
            downloadAndOpenUpdate(packageURL: pkgURL, latestVersion: latestVersion)
        } else if response == (hasPackage ? .alertSecondButtonReturn : .alertFirstButtonReturn), let releaseURL = URL(string: releaseURLString) {
            NSWorkspace.shared.open(releaseURL)
        }
    }

    func makeReleaseNotesView(_ notes: String) -> NSView {
        let scroll = NSScrollView(frame: NSRect(x: 0, y: 0, width: 520, height: 260))
        scroll.hasVerticalScroller = true
        scroll.borderType = .bezelBorder
        let textView = NSTextView(frame: scroll.bounds)
        textView.isEditable = false
        textView.isSelectable = true
        textView.isRichText = false
        textView.drawsBackground = true
        textView.backgroundColor = NSColor.textBackgroundColor
        textView.textColor = NSColor.textColor
        textView.font = NSFont.systemFont(ofSize: 12)
        textView.textContainerInset = NSSize(width: 6, height: 6)
        textView.isVerticallyResizable = true
        textView.isHorizontallyResizable = false
        textView.autoresizingMask = [.width]
        textView.textContainer?.widthTracksTextView = true
        textView.string = notes
        textView.scrollRangeToVisible(NSRange(location: 0, length: 0))
        scroll.documentView = textView
        return scroll
    }

    // Leest CHANGELOG.md van de release en levert alle secties tussen de huidige en de nieuwe versie.
    func fetchReleaseNotes(sinceVersion: String, upToVersion: String, releaseTag: String, completion: @escaping (String?) -> Void) {
        let tag = releaseTag.trimmingCharacters(in: .whitespacesAndNewlines)
        var candidates: [String] = []
        if !tag.isEmpty {
            candidates.append("https://raw.githubusercontent.com/\(updateGitHubOwner)/\(updateGitHubRepo)/\(tag)/CHANGELOG.md")
        }
        candidates.append("https://raw.githubusercontent.com/\(updateGitHubOwner)/\(updateGitHubRepo)/main/CHANGELOG.md")

        func attempt(_ index: Int) {
            guard index < candidates.count, let url = URL(string: candidates[index]) else {
                DispatchQueue.main.async { completion(nil) }
                return
            }
            var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 15)
            request.setValue("MoveFolders/\(sinceVersion)", forHTTPHeaderField: "User-Agent")
            URLSession.shared.dataTask(with: request) { data, response, _ in
                let httpOK = (response as? HTTPURLResponse).map { (200...299).contains($0.statusCode) } ?? false
                guard httpOK, let data = data, let text = String(data: data, encoding: .utf8) else {
                    attempt(index + 1)
                    return
                }
                let notes = self.releaseNotes(fromChangelog: text, sinceVersion: sinceVersion, upToVersion: upToVersion)
                DispatchQueue.main.async { completion(notes) }
            }.resume()
        }
        attempt(0)
    }

    func releaseNotes(fromChangelog text: String, sinceVersion: String, upToVersion: String) -> String? {
        var sections: [(version: String, lines: [String])] = []
        var currentVersion: String?
        var currentLines: [String] = []

        func closeSection() {
            if let version = currentVersion {
                sections.append((version, currentLines))
            }
            currentVersion = nil
            currentLines = []
        }

        for rawLine in text.components(separatedBy: .newlines) {
            if rawLine.hasPrefix("## ["),
               let open = rawLine.firstIndex(of: "["),
               let close = rawLine.firstIndex(of: "]"),
               open < close {
                closeSection()
                currentVersion = String(rawLine[rawLine.index(after: open)..<close])
                currentLines = [rawLine.replacingOccurrences(of: "## ", with: "")]
                continue
            }
            if currentVersion != nil { currentLines.append(rawLine) }
        }
        closeSection()

        let relevant = sections.filter { section in
            guard compareVersions(section.version, sinceVersion) == .orderedDescending else { return false }
            return compareVersions(section.version, upToVersion) != .orderedDescending
        }
        guard !relevant.isEmpty else { return nil }

        var out = "Wijzigingen sinds versie \(sinceVersion):\n"
        for section in relevant.prefix(30) {
            let body = section.lines
                .joined(separator: "\n")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            out += "\n\(body)\n"
        }
        if relevant.count > 30 {
            out += "\n(+\(relevant.count - 30) oudere versies, zie CHANGELOG.md op GitHub)\n"
        }
        return out.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    func downloadAndOpenUpdate(packageURL: URL, latestVersion: String) {
        guard progressWindow == nil, !transferInProgress else {
            alert("Wacht tot de lopende overdracht klaar is voordat je een update installeert.")
            return
        }
        guard pendingTransferQueue.isEmpty else {
            alert("Er staan nog \(pendingTransferQueue.count) opdracht(en) in de wachtrij. Voer deze eerst uit of wis de wachtrij voordat je een update installeert.")
            return
        }
        let runningIds = syncStateQueue.sync { syncRunningProfileIds }
        let runningSyncNames = syncProfiles.filter { runningIds.contains($0.id) }.map(\.name)
        guard runningSyncNames.isEmpty else {
            alert("Wacht tot de lopende sync klaar is of stop deze eerst voordat je een update installeert.\n\nActief: \(runningSyncNames.joined(separator: ", "))")
            return
        }

        log("Update download start: \(packageURL.absoluteString)")
        let task = URLSession.shared.downloadTask(with: packageURL) { tempURL, response, error in
            if let error = error {
                DispatchQueue.main.async {
                    self.alert("Update downloaden mislukt:\n\(error.localizedDescription)")
                }
                return
            }
            if let http = response as? HTTPURLResponse, !(200...299).contains(http.statusCode) {
                DispatchQueue.main.async {
                    self.alert("Update downloaden mislukt: HTTP \(http.statusCode).")
                }
                return
            }
            guard let tempURL = tempURL else {
                DispatchQueue.main.async {
                    self.alert("Update downloaden mislukt: geen tijdelijk bestand ontvangen.")
                }
                return
            }

            let fm = FileManager.default
            let downloads = fm.urls(for: .downloadsDirectory, in: .userDomainMask).first ?? fm.temporaryDirectory
            let fallbackName = "MoveFolders_\(latestVersion.replacingOccurrences(of: "v", with: ""))_installer.pkg"
            let fileName = packageURL.lastPathComponent.isEmpty ? fallbackName : packageURL.lastPathComponent
            let targetURL = downloads.appendingPathComponent(fileName)

            do {
                if fm.fileExists(atPath: targetURL.path) {
                    try fm.removeItem(at: targetURL)
                }
                try fm.moveItem(at: tempURL, to: targetURL)
            } catch {
                DispatchQueue.main.async {
                    self.alert("Update downloaden gelukt, maar bewaren mislukt:\n\(error.localizedDescription)")
                }
                return
            }

            DispatchQueue.main.async {
                self.log("Update installer opgeslagen: \(targetURL.path)")
                if NSWorkspace.shared.open(targetURL) {
                    self.log("Update installer geopend; app sluit voor installatie")
                    DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) {
                        NSApp.terminate(nil)
                    }
                } else {
                    self.alert("Installer kon niet geopend worden:\n\(targetURL.path)")
                }
            }
        }
        task.resume()
    }

    func compareVersions(_ lhs: String, _ rhs: String) -> ComparisonResult {
        let left = versionParts(lhs)
        let right = versionParts(rhs)
        let count = max(left.count, right.count)
        for idx in 0..<count {
            let l = idx < left.count ? left[idx] : 0
            let r = idx < right.count ? right[idx] : 0
            if l < r { return .orderedAscending }
            if l > r { return .orderedDescending }
        }
        return .orderedSame
    }

    func versionParts(_ version: String) -> [Int] {
        version
            .split { !$0.isNumber }
            .compactMap { Int($0) }
    }
}
