import SwiftUI

struct SettingsView: View {
    @Environment(FerryModel.self) private var model
    @State private var launchAtLogin = false

    var body: some View {
        @Bindable var model = model
        ScrollView {
            VStack(alignment: .leading, spacing: Theme.Spacing.l) {
                section("Ten komputer") {
                    HStack {
                        Text("Nazwa")
                        TextField("Nazwa", text: $model.deviceName)
                            .textFieldStyle(.roundedBorder)
                    }
                    Text("Tak widzą ten Mac inne komputery. Nowa nazwa działa po ponownym uruchomieniu Ferry.")
                        .font(.caption).foregroundStyle(Theme.Colors.textSecondary)
                    let addresses = model.localAddresses
                    if !addresses.isEmpty {
                        Text("Adres w sieci: \(addresses.joined(separator: ", "))")
                            .font(.caption).foregroundStyle(Theme.Colors.textSecondary)
                            .textSelection(.enabled)
                    }
                }
                section("Odbieranie") {
                    Toggle("Wspólny schowek (wysyłaj i odbieraj tekst)", isOn: $model.clipboardSync)
                    Toggle("Odbieraj pliki", isOn: $model.receiveFiles)
                    Toggle("Pokaż w Finderze po odebraniu", isOn: $model.revealReceived)
                    HStack {
                        Text("Pliki trafiają do: \(model.downloads.path.replacingOccurrences(of: NSHomeDirectory(), with: "~"))")
                            .font(.caption).foregroundStyle(Theme.Colors.textSecondary)
                        Spacer()
                        Button("Otwórz") { model.openDownloads() }
                    }
                    Text("Schowek z menedżerów haseł nie jest wysyłany. Wszystko idzie bezpośrednio między komputerami w sieci lokalnej, szyfrowane (AES-256-GCM) — bez chmury.")
                        .font(.caption2).foregroundStyle(Theme.Colors.textSecondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                section("Sparowane urządzenia") {
                    let paired = model.devices.filter(\.paired)
                    if paired.isEmpty {
                        Text("Brak. Sparuj komputer z menu w pasku.").font(.caption).foregroundStyle(Theme.Colors.textSecondary)
                    }
                    ForEach(paired) { device in
                        HStack {
                            Image(systemName: device.symbol).foregroundStyle(Theme.accentGradient)
                            Text(device.name)
                            Spacer()
                            Button("Zapomnij", role: .destructive) { model.forget(device) }
                        }
                    }
                }
                section("Ogólne") {
                    Toggle("Uruchamiaj przy logowaniu", isOn: $launchAtLogin)
                        .onChange(of: launchAtLogin) { _, value in model.launchAtLogin = value }
                    Text("Wysyłanie z Findera: zaznacz pliki → prawy przycisk → Usługi → „Wyślij przez Ferry”.")
                        .font(.caption).foregroundStyle(Theme.Colors.textSecondary)
                }
                section("Aktualizacje") {
                    UpdateSettingsSection(checker: model.updates)
                }
            }
            .padding(Theme.Spacing.xl)
        }
        .frame(minWidth: 480, minHeight: 560)
        .background(Theme.Colors.background)
        .tint(Theme.Colors.accent)
        .onAppear { launchAtLogin = model.launchAtLogin }
    }

    private func section(_ title: LocalizedStringKey, @ViewBuilder content: () -> some View) -> some View {
        VStack(alignment: .leading, spacing: Theme.Spacing.s) {
            Text(title).font(.headline).foregroundStyle(Theme.Colors.textPrimary)
            VStack(alignment: .leading, spacing: Theme.Spacing.s) { content() }.card()
        }
    }
}
