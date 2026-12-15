import SwiftUI

struct SettingsView: View {
    @Environment(FerryModel.self) private var model
    @State private var launchAtLogin = false

    var body: some View {
        @Bindable var model = model
        ScrollView {
            VStack(alignment: .leading, spacing: Theme.Spacing.xl) {
                PageHeader(symbol: "gearshape", title: "Ustawienia")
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
                    Toggle("Pliki skopiowane w Finderze też przez schowek (do 100 MB, między Makami)", isOn: $model.clipboardFiles)
                    Toggle("Pamiętaj historię schowka po ponownym uruchomieniu", isOn: $model.keepClipHistory)
                    Toggle(isOn: $model.allowClipboardPull) {
                        ToggleLabel(title: "Pozwól sparowanym komputerom pobrać schowek tego Maca", detail: "Ich skrót ⌃⌥V / Ctrl+Alt+V")
                    }
                    Toggle("Odbieraj pliki", isOn: $model.receiveFiles)
                    Toggle(isOn: $model.confirmIncomingFiles) {
                        ToggleLabel(title: "Pytaj przed przyjęciem plików", detail: "Akceptuj / Odrzuć — do 2 min; z Ferry na Windows 1.4 — 25 s")
                    }
                        .disabled(!model.receiveFiles)
                    Toggle("Pokaż w Finderze po odebraniu", isOn: $model.revealReceived)
                    Toggle(isOn: $model.shareStatus) {
                        ToggleLabel(title: "Pokazuj stan tego Maca sparowanym komputerom", detail: "Bateria, procesor, pamięć, dysk")
                    }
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
                section("Folder synchronizowany") {
                    SyncSettings()
                }
                section("Ekran i sterowanie") {
                    Toggle("Pozwól sparowanym komputerom oglądać ten ekran", isOn: $model.allowScreenView)
                    Toggle("Pozwól sterować myszą i klawiaturą", isOn: $model.allowControl)
                    Toggle("Zamieniaj Ctrl i ⌘ przy sterowaniu z Windows i na Windows", isOn: $model.swapCommandControl)
                    permissionRow(String(localized: "Nagrywanie ekranu (do podglądu)"), granted: RemotePermissions.canCaptureScreen) {
                        RemotePermissions.requestScreenCapture()
                    }
                    permissionRow(String(localized: "Dostępność (do sterowania i wspólnej myszy)"), granted: RemotePermissions.canControl) {
                        RemotePermissions.requestControl()
                    }
                    Text("Gdy ktoś ogląda ten ekran albo steruje, w menu Ferry widać ostrzeżenie i pojawia się powiadomienie.")
                        .font(.caption2).foregroundStyle(Theme.Colors.textSecondary).fixedSize(horizontal: false, vertical: true)
                }
                section("Wspólna mysz i klawiatura") {
                    let paired = model.devices.filter(\.paired)
                    if paired.isEmpty {
                        Text("Brak sparowanych komputerów.").font(.caption).foregroundStyle(Theme.Colors.textSecondary)
                    }
                    ForEach(paired) { device in
                        sharedMouseRow(device)
                    }
                    HStack {
                        Text("Szybkość kursora na drugim komputerze")
                        Slider(value: $model.sharedSpeed, in: SharedMouseTap.Options.speedRange, step: 0.1)
                        Text(model.sharedSpeed, format: .number.precision(.fractionLength(1))).monospacedDigit()
                            .foregroundStyle(Theme.Colors.textSecondary)
                        Text(verbatim: "×").foregroundStyle(Theme.Colors.textSecondary)
                    }
                    Picker("Przejście przez krawędź", selection: $model.sharedEdgeDelay) {
                        Text("od razu").tag(0.0)
                        Text("po krótkim dociśnięciu").tag(0.15)
                        Text("po dłuższym dociśnięciu").tag(0.35)
                    }
                    Toggle("Bez przejścia przy rogach ekranu", isOn: $model.sharedDeadCorners)
                    Toggle("Podświetl kursor po przejściu", isOn: $model.sharedHighlight)
                    Toggle("Skróty: ⌃⌥K — przełącz komputer, ⌃⌥L — zablokuj kursor na tym Macu", isOn: $model.sharedHotkeys)
                    Toggle("Kursor zablokowany na tym Macu", isOn: $model.sharedLocked)
                    if let error = model.sharedError {
                        Text(error).font(.caption).foregroundStyle(Theme.Colors.warning)
                    }
                    Text("Przesuń kursor za krawędź ekranu Maca — mysz i klawiatura zaczną sterować drugim komputerem. Powrót: wyjedź kursorem z powrotem albo ⌃⌥⎋. Drugi komputer musi pozwalać na sterowanie.")
                        .font(.caption2).foregroundStyle(Theme.Colors.textSecondary).fixedSize(horizontal: false, vertical: true)
                }
                section("Sparowane urządzenia") {
                    let paired = model.devices.filter(\.paired)
                    if paired.isEmpty {
                        Text("Brak. Sparuj komputer z menu w pasku.").font(.caption).foregroundStyle(Theme.Colors.textSecondary)
                    } else {
                        Text("„Rozłącz” wstrzymuje wymianę z komputerem bez zapominania go. Bez „Łącz automatycznie” komputer po uruchomieniu Ferry czeka na „Połącz”.")
                            .font(.caption2).foregroundStyle(Theme.Colors.textSecondary).fixedSize(horizontal: false, vertical: true)
                    }
                    ForEach(paired) { device in
                        HStack {
                            Image(systemName: device.symbol).foregroundStyle(Theme.accentGradient)
                            Text(device.name)
                            Spacer()
                            Toggle("Łącz automatycznie", isOn: Binding(get: { model.autoConnects(device) },
                                                                      set: { model.setAutoConnect($0, for: device) }))
                                .toggleStyle(.switch)
                                .controlSize(.small)
                                .fixedSize()
                            if device.disconnected {
                                Button("Połącz") { model.connect(device) }
                            } else {
                                Button("Rozłącz") { model.disconnect(device) }
                            }
                            Button("Zapomnij", role: .destructive) { model.forget(device) }
                        }
                    }
                }
                section("Ogólne") {
                    Button("Pokaż ekran powitalny") { model.welcomeDone = false }
                    Toggle("Uruchamiaj przy logowaniu", isOn: $launchAtLogin)
                        .onChange(of: launchAtLogin) { _, value in model.launchAtLogin = value }
                    Toggle("Otwieraj okno Ferry po uruchomieniu (nie przy logowaniu)", isOn: $model.showWindowAtLaunch)
                    Toggle("Skrót ⌃⌥F wysyła pliki zaznaczone w Finderze", isOn: $model.sendHotkey)
                    Toggle("Skrót ⌃⌥V wkleja schowek drugiego komputera", isOn: $model.pasteHotkey)
                    Text("Wysyłanie z Findera: przeciągnij pliki na ikonę Ferry w pasku menu, naciśnij ⌃⌥F albo prawy przycisk → Usługi → „Wyślij przez Ferry”. ⌃⌥V wkleja schowek komputera ze wspólnej myszy albo jedynego w sieci (wklejanie wymaga zgody „Dostępność”).")
                        .font(.caption).foregroundStyle(Theme.Colors.textSecondary)
                }
                section("Aktualizacje") {
                    UpdateSettingsSection(checker: model.updates)
                }
            }
            .frame(maxWidth: 720, alignment: .leading)
            .padding(.horizontal, Theme.Spacing.xl)
            .padding(.top, 34)
            .padding(.bottom, Theme.Spacing.xl)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .frame(minWidth: 480, minHeight: 560)
        .background(AuroraBackground())
        .tint(Theme.Colors.accent)
        .onAppear { launchAtLogin = model.launchAtLogin }
    }

    private func permissionRow(_ title: String, granted: Bool, request: @escaping () -> Void) -> some View {
        HStack {
            Image(systemName: granted ? "checkmark.circle.fill" : "exclamationmark.circle")
                .foregroundStyle(granted ? Color.green : Theme.Colors.warning)
            Text(title).font(.caption)
            Spacer()
            if !granted { Button("Zezwól…", action: request).controlSize(.small) }
        }
    }

    /// Komputer wspólnej myszy: włączony, przez którą krawędź wyjeżdża kursor i układ ekranów.
    @ViewBuilder
    private func sharedMouseRow(_ device: DeviceItem) -> some View {
        let on = model.isSharing(with: device.id)
        VStack(alignment: .leading, spacing: 4) {
            Toggle(isOn: Binding(get: { on }, set: { model.setSharing($0, with: device.id) })) {
                Label(device.name, systemImage: device.symbol)
            }
            if on {
                Picker("Kursor wyjeżdża przez krawędź", selection: Binding(get: { model.sharedEdge(for: device.id) },
                                                                          set: { model.setSharedEdge($0, for: device.id) })) {
                    Text("prawą").tag(ScreenEdge.right)
                    Text("lewą").tag(ScreenEdge.left)
                    Text("górną").tag(ScreenEdge.top)
                    Text("dolną").tag(ScreenEdge.bottom)
                }
                HStack {
                    Text("Układ ekranów: \(model.kvmLayoutText(for: device.id))").font(.caption).foregroundStyle(Theme.Colors.textSecondary)
                    Spacer()
                    Button("Ustaw…") { LayoutWindow.show(model: model, device: device) }
                }
            }
        }
    }

    private func section(_ title: LocalizedStringKey, @ViewBuilder content: () -> some View) -> some View {
        VStack(alignment: .leading, spacing: Theme.Spacing.s) {
            Text(title).font(.subheadline.weight(.semibold)).foregroundStyle(Theme.Colors.textSecondary).padding(.leading, Theme.Spacing.xs)
            VStack(alignment: .leading, spacing: Theme.Spacing.m) { content() }
                .toggleStyle(.trailingSwitch)
                .card()
        }
    }
}
