import SwiftUI
import UserNotifications

@main
struct FerryApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate

    var body: some Scene {
        MenuBarExtra {
            MenuBarView()
                .environment(appDelegate.model)
                .preferredColorScheme(.dark)
        } label: {
            MenuBarLabel(model: appDelegate.model)
        }
        .menuBarExtraStyle(.window)
    }
}

/// Ikona w pasku menu: wypełniona, gdy coś się przesyła.
struct MenuBarLabel: View {
    let model: FerryModel

    var body: some View {
        let busy = model.transfers.contains { $0.state == .running }
        Image(systemName: busy ? "arrow.left.arrow.right.circle.fill" : "arrow.left.arrow.right.circle")
            .accessibilityLabel(Text("Ferry"))
    }
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, UNUserNotificationCenterDelegate {
    /// Jeden model na całą aplikację (sieć startuje razem z aplikacją, nie z pierwszym otwarciem menu).
    let model = FerryModel()

    private var announcedQuit = false

    /// Zamknięcie Ferry: połączone komputery od razu dostają „rozłączony” (bez czekania, aż zgasną rozgłoszenia).
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard !FerryModel.isRunningTests, !announcedQuit, !model.onlinePaired.isEmpty else { return .terminateNow }
        announcedQuit = true
        Task { @MainActor in
            await model.announceQuit()
            NSApp.reply(toApplicationShouldTerminate: true)
        }
        return .terminateLater
    }

    /// Kliknięcie ikony w Docku (gdy okno jest schowane) albo ponowne otwarcie Ferry z Findera — okno sieci.
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        if !flag { MainWindow.show(model: model) }
        return true
    }

    func applicationWillFinishLaunching(_ notification: Notification) {
        NSApp.appearance = NSAppearance(named: .darkAqua)
        let event = NSAppleEventManager.shared().currentAppleEvent
        // Start przy logowaniu: stary znacznik zdarzenia albo świeżo po włączeniu komputera z włączonym „Uruchamiaj przy logowaniu”.
        launchedAtLogin = event?.paramDescriptor(forKeyword: keyAEPropData)?.enumCodeValue == keyAELaunchedAsLogInItem
            || (model.launchAtLogin && ProcessInfo.processInfo.systemUptime < 300)
    }

    private var launchedAtLogin = false

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.servicesProvider = self
        NSUpdateDynamicServices()
        UNUserNotificationCenter.current().delegate = self
        // Powiadomienie z prośbą (pliki, zmiany w Ferry Sync): przyciski „Akceptuj” i „Odrzuć”.
        UNUserNotificationCenter.current().setNotificationCategories([
            UNNotificationCategory(identifier: FerryModel.approvalCategory, actions: [
                UNNotificationAction(identifier: "accept", title: String(localized: "Akceptuj"), options: []),
                UNNotificationAction(identifier: "decline", title: String(localized: "Odrzuć"), options: [.destructive]),
            ], intentIdentifiers: []),
        ])
        guard !FerryModel.isRunningTests else { return }
        MoveToApplications.offerIfNeeded()
        MenuBarDrop.install { [weak self] urls in self?.send(urls) }
        SendHotKey.shared.action = { [weak self] in
            let urls = SendHotKey.finderSelection()
            if urls.isEmpty { NSSound.beep() } else { self?.send(urls) }
        }
        if model.sendHotkey { SendHotKey.shared.register() }
        PasteHotKey.shared.action = { [weak self] in self?.model.pasteFromRemote() }
        if model.pasteHotkey { PasteHotKey.shared.register() }
        if model.showWindowAtLaunch, !launchedAtLogin { MainWindow.show(model: model) }
    }

    /// Wysyła pliki: jeden komputer w sieci — od razu; kilka — menu z wyborem; żaden — komunikat.
    func send(_ urls: [URL]) {
        let targets = model.onlinePaired
        let paired = model.devices.filter(\.paired)
        switch targets.count {
        case 0 where paired.count == 1:
            // Jedyny sparowany komputer jest poza siecią — pliki czekają w kolejce.
            model.sendFiles(urls, to: paired[0])
        case 0:
            let alert = NSAlert()
            alert.messageText = String(localized: "Brak komputerów w sieci")
            alert.informativeText = String(localized: "Uruchom Ferry na drugim komputerze i sparuj go z menu w pasku.")
            NSApp.activate(ignoringOtherApps: true)
            alert.runModal()
        case 1:
            model.sendFiles(urls, to: targets[0])
        default:
            let menu = NSMenu(title: String(localized: "Wyślij do"))
            for device in targets {
                let item = NSMenuItem(title: device.name, action: #selector(chooseTarget(_:)), keyEquivalent: "")
                item.target = self
                item.representedObject = ServiceTarget(device: device, urls: urls)
                menu.addItem(item)
            }
            NSApp.activate(ignoringOtherApps: true)
            menu.popUp(positioning: nil, at: NSEvent.mouseLocation, in: nil)
        }
    }

    /// Finder → Usługi → „Wyślij przez Ferry”.
    @objc func sendFiles(_ pasteboard: NSPasteboard, userData: String?, error: AutoreleasingUnsafeMutablePointer<NSString?>) {
        let urls = (pasteboard.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL]) ?? []
        guard !urls.isEmpty else { return }
        if model.onlinePaired.isEmpty {
            error.pointee = String(localized: "Żaden sparowany komputer nie jest teraz w sieci.") as NSString
        }
        send(urls)
    }

    @objc private func chooseTarget(_ sender: NSMenuItem) {
        guard let target = sender.representedObject as? ServiceTarget else { return }
        model.sendFiles(target.urls, to: target.device)
    }

    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse) async {
        let paths = response.notification.request.content.userInfo["reveal"] as? [String] ?? []
        let approval = (response.notification.request.content.userInfo["approval"] as? String).flatMap(UUID.init(uuidString:))
        let action = response.actionIdentifier
        await MainActor.run {
            if let approval {
                switch action {
                case "accept": model.answerApproval(approval, accept: true)
                case "decline": model.answerApproval(approval, accept: false)
                default: MainWindow.show(model: model) // klik w powiadomienie: pasek z prośbą w oknie
                }
                return
            }
            let urls = paths.map { URL(fileURLWithPath: $0) }.filter { FileManager.default.fileExists(atPath: $0.path) }
            if urls.isEmpty {
                if model.pairingPrompt != nil { PairingWindow.show(model: model) }
            } else {
                NSWorkspace.shared.activateFileViewerSelecting(urls)
            }
        }
    }

    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter,
                                            willPresent notification: UNNotification) async -> UNNotificationPresentationOptions {
        [.banner, .sound]
    }
}

/// Wybór komputera w menu usługi Findera.
final class ServiceTarget: NSObject {
    let device: DeviceItem
    let urls: [URL]

    init(device: DeviceItem, urls: [URL]) {
        self.device = device
        self.urls = urls
    }
}
