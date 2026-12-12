import SwiftUI
import UserNotifications

/// Pierwsze uruchomienie: trzy kroki — sparuj komputer, zgody macOS, folder Ferry Sync.
struct WelcomePage: View {
    @Environment(FerryModel.self) private var model
    @State private var notifications: UNAuthorizationStatus = .notDetermined
    @State private var canControl = RemotePermissions.canControl
    @State private var canCapture = RemotePermissions.canCaptureScreen

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: Theme.Spacing.l) {
                HStack(spacing: Theme.Spacing.m) {
                    Image(systemName: "point.3.connected.trianglepath.dotted")
                        .font(.largeTitle)
                        .foregroundStyle(Theme.accentGradient)
                        .frame(width: 64, height: 64)
                        .background(RoundedRectangle(cornerRadius: 16).fill(Theme.Colors.accent.opacity(0.14)))
                    VStack(alignment: .leading, spacing: 4) {
                        Text("Witaj w Ferry").font(.largeTitle.weight(.bold)).foregroundStyle(Theme.Colors.textPrimary)
                        Text("Pliki, schowek, ekran i wspólna mysz między Twoimi komputerami — bezpośrednio w sieci, bez chmury. Trzy kroki na start:")
                            .font(.callout).foregroundStyle(Theme.Colors.textSecondary).fixedSize(horizontal: false, vertical: true)
                    }
                }

                step(1, "Sparuj komputer", done: !model.paired.isEmpty,
                     detail: "Uruchom Ferry na drugim komputerze (Mac albo Windows) w tej samej sieci Wi-Fi. Pojawi się poniżej — kliknij „Sparuj” i sprawdź, czy kod jest taki sam na obu ekranach.") {
                    DeviceList()
                }

                step(2, "Zgody macOS", done: notifications == .authorized && canControl && canCapture,
                     detail: "Powiadomienia są potrzebne do próśb „Akceptuj / Odrzuć”, a dwie pozostałe — tylko do podglądu ekranu, sterowania i wspólnej myszy.") {
                    VStack(alignment: .leading, spacing: 8) {
                        permission("Powiadomienia", granted: notifications == .authorized) {
                            UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound]) { _, _ in }
                            if notifications == .denied, let url = URL(string: "x-apple.systempreferences:com.apple.Notifications-Settings.extension") {
                                NSWorkspace.shared.open(url)
                            }
                        }
                        permission("Dostępność (sterowanie i wspólna mysz)", granted: canControl) { RemotePermissions.requestControl() }
                        permission("Nagrywanie ekranu (podgląd ekranu)", granted: canCapture) { RemotePermissions.requestScreenCapture() }
                    }
                }

                step(3, "Folder Ferry Sync (opcjonalnie)", done: !model.syncPeerIDs.isEmpty,
                     detail: "Wybierz komputery, z którymi ma być wspólny folder — każdy dostanie własny folder w ~/Ferry Sync.") {
                    VStack(alignment: .leading, spacing: Theme.Spacing.s) { SyncSettings() }
                }

                HStack {
                    Button("Pomiń") { model.welcomeDone = true }.buttonStyle(.accentLink)
                    Spacer()
                    Button("Gotowe — przejdź do Ferry") { model.welcomeDone = true }
                        .buttonStyle(.borderedProminent)
                        .keyboardShortcut(.defaultAction)
                }
            }
            .frame(maxWidth: 720, alignment: .leading)
            .padding(.horizontal, Theme.Spacing.xl)
            .padding(.top, 34)
            .padding(.bottom, Theme.Spacing.xl)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .task {
            // Zgody nadaje się w Ustawieniach systemowych — stan odświeżany co 2 s.
            while !Task.isCancelled {
                notifications = await UNUserNotificationCenter.current().notificationSettings().authorizationStatus
                canControl = RemotePermissions.canControl
                canCapture = RemotePermissions.canCaptureScreen
                try? await Task.sleep(for: .seconds(2))
            }
        }
    }

    private func step(_ number: Int, _ title: LocalizedStringKey, done: Bool, detail: LocalizedStringKey,
                      @ViewBuilder content: () -> some View) -> some View {
        VStack(alignment: .leading, spacing: Theme.Spacing.s) {
            HStack(spacing: Theme.Spacing.s) {
                ZStack {
                    Circle().fill(done ? Color.green.opacity(0.2) : Theme.Colors.accent.opacity(0.18)).frame(width: 30, height: 30)
                    if done {
                        Image(systemName: "checkmark").font(.callout.weight(.bold)).foregroundStyle(.green)
                    } else {
                        Text(verbatim: "\(number)").font(.callout.weight(.bold)).foregroundStyle(Theme.Colors.accentLight)
                    }
                }
                Text(title).font(.headline).foregroundStyle(Theme.Colors.textPrimary)
            }
            Text(detail).font(.caption).foregroundStyle(Theme.Colors.textSecondary).fixedSize(horizontal: false, vertical: true)
            content()
        }
        .card()
    }

    private func permission(_ title: LocalizedStringKey, granted: Bool, request: @escaping () -> Void) -> some View {
        HStack {
            Image(systemName: granted ? "checkmark.circle.fill" : "exclamationmark.circle")
                .foregroundStyle(granted ? Color.green : Theme.Colors.warning)
            Text(title).font(.callout)
            Spacer()
            if !granted { Button("Zezwól…", action: request).controlSize(.small) }
        }
    }
}
