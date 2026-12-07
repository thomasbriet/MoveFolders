import Cocoa
import Darwin
import NetFS
import ServiceManagement

extension Controller {
    @objc func showSettings(_ sender: Any?) {
        if settingsWindow == nil {
            setupSettingsWindow()
        }
        refreshLoginItemSettingsUI()
        settingsWindow?.center()
        settingsWindow?.makeKeyAndOrderFront(nil)
        NSApplication.shared.activate(ignoringOtherApps: true)
    }

    func setupSettingsWindow() {
        let panel = NSPanel(
            contentRect: NSRect(x: 0, y: 0, width: 600, height: 300),
            styleMask: [.titled, .closable],
            backing: .buffered,
            defer: false
        )
        panel.title = "Instellingen"
        panel.isReleasedWhenClosed = false
        panel.hidesOnDeactivate = false
        let content = panel.contentView!

        let title = NSTextField(labelWithString: "Automatisch starten en achtergrondmodus")
        title.frame = NSRect(x: 24, y: 248, width: 550, height: 24)
        title.font = NSFont.systemFont(ofSize: 17, weight: .semibold)
        content.addSubview(title)

        let loginCheckbox = NSButton(checkboxWithTitle: "Start MoveFolders bij inloggen", target: self, action: #selector(toggleLaunchAtLogin(_:)))
        loginCheckbox.frame = NSRect(x: 24, y: 204, width: 320, height: 24)
        content.addSubview(loginCheckbox)
        launchAtLoginCheckbox = loginCheckbox

        let loginStatus = NSTextField(wrappingLabelWithString: "Status wordt geladen…")
        loginStatus.frame = NSRect(x: 44, y: 158, width: 520, height: 44)
        loginStatus.textColor = .secondaryLabelColor
        content.addSubview(loginStatus)
        launchAtLoginStatusLabel = loginStatus

        let openSettingsButton = NSButton(frame: NSRect(x: 370, y: 202, width: 205, height: 28))
        openSettingsButton.title = "Open inloginstellingen"
        openSettingsButton.bezelStyle = .rounded
        openSettingsButton.target = self
        openSettingsButton.action = #selector(openLoginItemsSettings(_:))
        content.addSubview(openSettingsButton)
        openLoginItemsSettingsButton = openSettingsButton

        let separator = NSBox(frame: NSRect(x: 24, y: 140, width: 552, height: 1))
        separator.boxType = .separator
        content.addSubview(separator)

        let hiddenCheckbox = NSButton(checkboxWithTitle: "Start zonder hoofdvenster in de menubalk", target: self, action: #selector(toggleStartHiddenInMenuBar(_:)))
        hiddenCheckbox.frame = NSRect(x: 24, y: 100, width: 420, height: 24)
        hiddenCheckbox.state = startHiddenInMenuBar ? .on : .off
        content.addSubview(hiddenCheckbox)
        startHiddenCheckbox = hiddenCheckbox

        let hiddenInfo = NSTextField(wrappingLabelWithString: "De menubalk blijft beschikbaar voor status, Sync nu, pauzeren, het log en het openen of afsluiten van MoveFolders. Deze keuze geldt volledig vanaf de volgende start.")
        hiddenInfo.frame = NSRect(x: 44, y: 50, width: 520, height: 44)
        hiddenInfo.textColor = .secondaryLabelColor
        content.addSubview(hiddenInfo)

        let doneButton = NSButton(frame: NSRect(x: 480, y: 14, width: 96, height: 28))
        doneButton.title = "Gereed"
        doneButton.bezelStyle = .rounded
        doneButton.target = self
        doneButton.action = #selector(closeSettings(_:))
        doneButton.keyEquivalent = "\r"
        content.addSubview(doneButton)

        settingsWindow = panel
        refreshLoginItemSettingsUI()
    }

    func refreshLoginItemSettingsUI() {
        guard let checkbox = launchAtLoginCheckbox,
              let statusLabel = launchAtLoginStatusLabel else { return }
        startHiddenCheckbox?.state = startHiddenInMenuBar ? .on : .off
        if #available(macOS 13.0, *) {
            let status = SMAppService.mainApp.status
            checkbox.isEnabled = true
            openLoginItemsSettingsButton?.isEnabled = true
            switch status {
            case .enabled:
                checkbox.state = .on
                statusLabel.stringValue = "Ingeschakeld. macOS start MoveFolders bij de volgende aanmelding."
            case .requiresApproval:
                checkbox.state = .on
                statusLabel.stringValue = "Goedkeuring nodig. Sta MoveFolders toe bij Systeeminstellingen → Algemeen → Inloggen en extensies."
            case .notRegistered:
                checkbox.state = .off
                statusLabel.stringValue = "Uitgeschakeld. MoveFolders start niet automatisch bij het inloggen."
            case .notFound:
                checkbox.state = .off
                statusLabel.stringValue = "De loginservice kon deze app niet vinden. Installeer MoveFolders in de map Programma’s en probeer opnieuw."
            @unknown default:
                checkbox.state = .off
                statusLabel.stringValue = "De status van automatisch starten is onbekend."
            }
        } else {
            checkbox.state = .off
            checkbox.isEnabled = false
            openLoginItemsSettingsButton?.isEnabled = false
            statusLabel.stringValue = "Automatisch starten via MoveFolders vereist macOS 13 of nieuwer."
        }
    }

    @objc func toggleLaunchAtLogin(_ sender: NSButton) {
        guard #available(macOS 13.0, *) else {
            refreshLoginItemSettingsUI()
            return
        }
        sender.isEnabled = false
        let service = SMAppService.mainApp
        do {
            if sender.state == .on {
                if service.status != .enabled && service.status != .requiresApproval {
                    try service.register()
                }
            } else if service.status != .notRegistered {
                try service.unregister()
            }
            refreshLoginItemSettingsUI()
            if sender.state == .on && service.status == .requiresApproval {
                SMAppService.openSystemSettingsLoginItems()
                alert("macOS vraagt nog om toestemming. Schakel MoveFolders in bij ‘Open bij inloggen’ in Systeeminstellingen.")
            } else {
                log("Automatisch starten bij inloggen: \(sender.state == .on ? "aan" : "uit")")
            }
        } catch {
            refreshLoginItemSettingsUI()
            if sender.state == .on && service.status == .requiresApproval {
                SMAppService.openSystemSettingsLoginItems()
                alert("macOS vraagt nog om toestemming. Schakel MoveFolders in bij ‘Open bij inloggen’ in Systeeminstellingen.")
            } else {
                alert("Automatisch starten kon niet worden aangepast:\n\(error.localizedDescription)\n\nControleer of MoveFolders in de map Programma’s staat.")
            }
        }
        sender.isEnabled = true
    }

    @objc func openLoginItemsSettings(_ sender: Any?) {
        guard #available(macOS 13.0, *) else { return }
        SMAppService.openSystemSettingsLoginItems()
    }

    @objc func toggleStartHiddenInMenuBar(_ sender: NSButton) {
        startHiddenInMenuBar = sender.state == .on
        recentSourceDefaults.set(startHiddenInMenuBar, forKey: startHiddenInMenuBarDefaultsKey)
        recentSourceDefaults.synchronize()
        _ = NSApplication.shared.setActivationPolicy(startHiddenInMenuBar ? .accessory : .regular)
        log("Starten in menubalkmodus: \(startHiddenInMenuBar ? "aan" : "uit")")
        updateStatusItemAppearance()
    }

    @objc func closeSettings(_ sender: Any?) {
        settingsWindow?.orderOut(nil)
    }
}
