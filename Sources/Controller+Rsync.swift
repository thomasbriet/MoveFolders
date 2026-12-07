import Cocoa
import Darwin
import NetFS
import ServiceManagement

extension Controller {
    func shellQuote(_ value: String) -> String {
        return "'" + value.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    // --help en --version zeggen hier niets betrouwbaars; daarom een echte proef in een tijdelijke map.
    func rsyncHonorsPerishableFilter(_ path: String) -> Bool {
        let fm = FileManager.default
        let root = (NSTemporaryDirectory() as NSString).appendingPathComponent("MoveFolders-rsynctest-\(UUID().uuidString)")
        defer { try? fm.removeItem(atPath: root) }
        let src = (root as NSString).appendingPathComponent("src")
        let staleDir = (root as NSString).appendingPathComponent("dst/weg")
        do {
            try fm.createDirectory(atPath: src, withIntermediateDirectories: true)
            try fm.createDirectory(atPath: staleDir, withIntermediateDirectories: true)
            guard fm.createFile(atPath: (staleDir as NSString).appendingPathComponent(".DS_Store"), contents: Data()) else { return false }
        } catch {
            return false
        }
        let result = runCommand("\(shellQuote(path)) -r --delete --filter='-p .DS_Store' \(shellQuote(src + "/")) \(shellQuote((root as NSString).appendingPathComponent("dst") + "/"))")
        return result.exitCode == 0 && !fm.fileExists(atPath: staleDir)
    }

    func detectRsyncConfig() -> RSyncConfig {
        let fm = FileManager.default
        let bundled = Bundle.main.bundlePath + "/Contents/Resources/bin/rsync"
        let candidates = [bundled, "/opt/homebrew/bin/rsync", "/usr/local/bin/rsync", "/usr/bin/rsync"]

        for path in candidates {
            guard fm.isExecutableFile(atPath: path) else { continue }
            let quoted = shellQuote(path)
            let version = runCommand("\(quoted) --version")
            if version.exitCode != 0 { continue }

            let help = runCommand("\(quoted) --help").output.lowercased()
            let supportsNoOwner = runCommand("\(quoted) --no-owner --version").exitCode == 0
            let supportsNoGroup = runCommand("\(quoted) --no-group --version").exitCode == 0
            var config = RSyncConfig(
                path: path,
                supportsProtectArgs: help.contains("--protect-args"),
                supportsInfo: help.contains("--info"),
                supportsOutFormat: help.contains("--out-format"),
                supportsCrtimes: help.contains("--crtimes"),
                supportsXattrs: help.contains("--xattrs"),
                supportsExtendedAttributes: help.contains("--extended-attributes"),
                // Niet iedere rsync-variant vermeldt --no-OPTION in --help.
                // Test deze opties daarom rechtstreeks.
                supportsNoOwner: supportsNoOwner,
                supportsNoGroup: supportsNoGroup,
                supportsIconv: help.contains("--iconv")
            )
            config.supportsPerishableFilter = rsyncHonorsPerishableFilter(path)
            log("Rsync geselecteerd: \(path)")
            log("Rsync features: info=\(config.supportsInfo) outFormat=\(config.supportsOutFormat) protectArgs=\(config.supportsProtectArgs) crtimes=\(config.supportsCrtimes) xattrs=\(config.supportsXattrs || config.supportsExtendedAttributes) noOwner=\(config.supportsNoOwner) noGroup=\(config.supportsNoGroup) iconv=\(config.supportsIconv) perishable=\(config.supportsPerishableFilter)")
            return config
        }

        let fallback = RSyncConfig(
            path: "/usr/bin/rsync",
            supportsProtectArgs: false,
            supportsInfo: false,
            supportsOutFormat: false,
            supportsCrtimes: false,
            supportsXattrs: false,
            supportsExtendedAttributes: true,
            supportsNoOwner: true,
            supportsNoGroup: true,
            supportsIconv: false
        )
        log("Waarschuwing: geen bruikbare rsync gevonden, fallback \(fallback.path)")
        return fallback
    }

    func rsyncFlags(includeUpdate: Bool = false, includePartial: Bool = false, includeInplace: Bool = false, includeDryRun: Bool = false, includeItemize: Bool = false, includeProgress: Bool = false, includePerFileProgress: Bool = false, includeStats: Bool = false, includeXattrs: Bool = true, includePermissions: Bool = true, includeDelete: Bool = false, outFormatMarker: String? = nil) -> String {
        let cfg = rsyncConfig
        // Perishable: .DS_Store blijft uitgesloten, maar houdt het verwijderen van een verder lege map
        // niet meer tegen. Anders eindigt iedere sync met "cannot delete non-empty directory".
        let dsStoreFilter = cfg.supportsPerishableFilter ? "--filter='-p .DS_Store'" : "--exclude '.DS_Store'"
        var flags: [String] = ["-ah", "--modify-window=2", dsStoreFilter]

        if includeDryRun { flags.append("-n") }
        if includeUpdate { flags.append("--update") }
        if includePartial { flags.append("--partial") }
        if includeInplace { flags.append("--inplace") }
        if includeItemize { flags.append("--itemize-changes") }
        if includeDelete { flags.append("--delete") }
        if !includePermissions { flags.append("--no-perms") }
        if cfg.supportsNoGroup { flags.append("--no-group") }
        if cfg.supportsNoOwner { flags.append("--no-owner") }
        if cfg.supportsProtectArgs { flags.append("--protect-args") }
        if cfg.supportsCrtimes { flags.append("--crtimes") }
        if includeXattrs {
            if cfg.supportsXattrs { flags.append("--xattrs") }
            else if cfg.supportsExtendedAttributes { flags.append("--extended-attributes") }
        }
        if let marker = outFormatMarker, cfg.supportsOutFormat {
            flags.append("--out-format='\(marker)%n'")
        } else if outFormatMarker != nil {
            // Fallback: force per-bestand output wanneer --out-format niet beschikbaar is.
            flags.append("-v")
        }

        if includeProgress {
            if includePerFileProgress {
                flags.append("--progress")
            } else if cfg.supportsInfo {
                let infoItems = includeStats ? "progress2,flist2,stats2" : "progress2,flist2"
                flags.append("--info=\(infoItems)")
            } else {
                flags.append("--progress")
                if includeStats { flags.append("--stats") }
            }
        } else if includeStats {
            if cfg.supportsInfo { flags.append("--info=stats2") }
            else { flags.append("--stats") }
        }
        return flags.joined(separator: " ")
    }

    func runCommand(_ cmd: String) -> (exitCode: Int32, output: String) {
        log("Run command: \(cmd)")
        let task = Process()
        task.launchPath = "/bin/sh"
        task.arguments = ["-c", cmd]
        let pipe = Pipe()
        task.standardOutput = pipe
        task.standardError = pipe
        task.launch()
        task.waitUntilExit()
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        let output = String(decoding: data, as: UTF8.self)
        log("Command exit: \(task.terminationStatus)")
        return (task.terminationStatus, output)
    }

    func runCommandStreaming(_ cmd: String, timeout: TimeInterval? = nil, killGrace: TimeInterval = 5, processStarted: ((Process) -> Void)? = nil, processFinished: ((Process) -> Void)? = nil, onLine: @escaping (String) -> Void) -> (exitCode: Int32, output: String, timedOut: Bool) {
        log("Run command (stream): \(cmd)")
        let task = Process()
        task.launchPath = "/bin/sh"
        task.arguments = ["-c", cmd]
        let pipe = Pipe()
        task.standardOutput = pipe
        task.standardError = pipe

        let streamOutput = StreamingProcessOutput(captureLimit: streamingOutputCaptureLimit)
        let sem = DispatchSemaphore(value: 0)
        let lastOutputQueue = DispatchQueue(label: "MoveFolders.runCommandStreaming.lastOutput")
        var lastOutput = self.activeUptimeSeconds()
        let timeoutQueue = DispatchQueue(label: "MoveFolders.runCommandStreaming.timeout")
        var didTimeout = false
        let heartbeatTimer = DispatchSource.makeTimerSource(queue: DispatchQueue.global(qos: .utility))
        heartbeatTimer.schedule(deadline: .now() + 5, repeating: 5)
        heartbeatTimer.setEventHandler {
            let since = lastOutputQueue.sync { self.activeUptimeSeconds() - lastOutput }
            if since >= 5 {
                self.log("Command running, no output for \(Int(since))s")
            }
        }
        let timeoutTimer: DispatchSourceTimer?
        if let timeout = timeout {
            let t = DispatchSource.makeTimerSource(queue: DispatchQueue.global(qos: .utility))
            t.schedule(deadline: .now() + timeout)
            t.setEventHandler {
                let alreadyTimedOut = timeoutQueue.sync { didTimeout }
                if alreadyTimedOut { return }
                timeoutQueue.sync { didTimeout = true }
                self.log("Command timeout after \(Int(timeout))s, sending SIGTERM")
                if task.isRunning {
                    task.terminate()
                    DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + killGrace) {
                        if task.isRunning {
                            self.log("Command still running after \(Int(killGrace))s, sending SIGKILL")
                            kill(task.processIdentifier, SIGKILL)
                        }
                    }
                }
            }
            timeoutTimer = t
        } else {
            timeoutTimer = nil
        }

        pipe.fileHandleForReading.readabilityHandler = { handle in
            streamOutput.readAvailable(
                from: handle,
                onData: { lastOutputQueue.sync { lastOutput = self.activeUptimeSeconds() } },
                onRecord: onLine
            )
        }

        task.terminationHandler = { _ in
            pipe.fileHandleForReading.readabilityHandler = nil
            heartbeatTimer.cancel()
            timeoutTimer?.cancel()
            streamOutput.finishReading(from: pipe.fileHandleForReading, onRecord: onLine)
            processFinished?(task)
            sem.signal()
        }

        do {
            try task.run()
        } catch {
            pipe.fileHandleForReading.readabilityHandler = nil
            streamOutput.stopWithoutDraining()
            heartbeatTimer.cancel()
            timeoutTimer?.cancel()
            log("Command start failed: \(error.localizedDescription)")
            return (1, "", false)
        }
        log("Command pid: \(task.processIdentifier)")
        processStarted?(task)
        heartbeatTimer.resume()
        timeoutTimer?.resume()
        sem.wait()
        log("Command exit: \(task.terminationStatus) reason \(task.terminationReason.rawValue)")
        let timedOut = timeoutQueue.sync { didTimeout }
        let outputSnapshot = streamOutput.snapshot()
        var output = String(decoding: outputSnapshot.data, as: UTF8.self)
        if outputSnapshot.wasTruncated {
            output = "[Eerdere command-uitvoer weggelaten; laatste 4 MB getoond]\n" + output
        }
        return (task.terminationStatus, output, timedOut)
    }
}
