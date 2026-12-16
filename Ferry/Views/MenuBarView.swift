import SwiftUI
import UniformTypeIdentifiers

/// Okienko z ikony w pasku menu.
struct MenuBarView: View {
    @Environment(FerryModel.self) private var model

    var body: some View {
        @Bindable var model = model
        VStack(alignment: .leading, spacing: Theme.Spacing.m) {
            header
            UpdateBanner(checker: model.updates)
            if let error = model.startError {
                Label(error, systemImage: "exclamationmark.triangle.fill")
                    .font(.caption)
                    .foregroundStyle(Theme.Colors.warning)
            }
            ApprovalBanner()
            ActivityBanner()
            if model.guestActive { GuestBanner() }
            DeviceList()
            ForEach(model.syncPeerIDs, id: \.self) { SyncStatusRow(peerID: $0) }
            if !model.transfers.isEmpty { TransferList(limit: 4) }
            if !model.clipHistory.isEmpty { ClipHistoryList(compact: true) }
            Hairline()
            footer
        }
        .padding(Theme.Spacing.l)
        .frame(width: 360)
        .background(AuroraBackground(radius: 300))
        .tint(Theme.Colors.accent)
        .buttonStyle(.subtle)
        .onAppear { model.refreshNow() }
    }

    private var header: some View {
        HStack(spacing: Theme.Spacing.s) {
            Image(nsImage: NSApp.applicationIconImage)
                .resizable()
                .interpolation(.high)
                .frame(width: 30, height: 30)
                .shadow(color: Theme.Colors.accent.opacity(0.35), radius: 8)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 0) {
                Text("Ferry").font(.system(size: 16, weight: .bold)).foregroundStyle(Theme.Colors.textPrimary)
                Text(model.deviceName).font(.caption).foregroundStyle(Theme.Colors.textSecondary)
            }
            Spacer()
            Button("Otwórz okno", systemImage: "macwindow") { MainWindow.show(model: model) }
                .buttonStyle(.subtle)
                .controlSize(.small)
                .help(Text("Ferry jako zwykła aplikacja: urządzenia, sieć 3D, przesyłanie, schowek, telefon i ustawienia"))
            Button {
                MainWindow.show(model: model, section: .settings)
            } label: {
                Image(systemName: "gearshape")
            }
            .buttonStyle(.circleIcon)
            .help(Text("Ustawienia"))
            .accessibilityLabel(Text("Ustawienia"))
        }
    }

    private var footer: some View {
        @Bindable var model = model
        return VStack(alignment: .leading, spacing: Theme.Spacing.s) {
            Toggle(isOn: $model.clipboardSync) {
                VStack(alignment: .leading, spacing: 0) {
                    Text("Wspólny schowek")
                    if let last = model.lastClipboard {
                        Text("Ostatnio z: \(last.from), \(last.date.formatted(date: .omitted, time: .shortened))")
                            .font(.caption2)
                            .foregroundStyle(Theme.Colors.textSecondary)
                    }
                }
            }
            .toggleStyle(.trailingSwitch)
            if !model.guestActive {
                Button("Przyjmij od gościa (10 min)", systemImage: "person.badge.plus") { model.setGuestMode(true) }
                    .buttonStyle(.borderless)
                    .font(.callout)
                    .help(Text("Niesparowane komputery w tej sieci mogą przez 10 minut wysłać Ci pliki"))
            }
            HStack {
                Button("Folder Ferry", systemImage: "folder") { model.openDownloads() }
                    .buttonStyle(.borderless)
                Button("Historia", systemImage: "clock.arrow.circlepath") { MainWindow.show(model: model, section: .transfers) }
                    .buttonStyle(.borderless)
                Button("Telefon", systemImage: "iphone.gen3") { MainWindow.show(model: model, section: .phone) }
                    .buttonStyle(.borderless)
                Spacer()
                Button("Zakończ") { NSApp.terminate(nil) }
                    .buttonStyle(.borderless)
                    .keyboardShortcut("q")
            }
            .font(.callout)
        }
    }
}

/// Urządzenie: stan, wysyłanie plików (także przeciąganiem) i schowka.
struct DeviceRow: View {
    @Environment(FerryModel.self) private var model
    let device: DeviceItem
    /// Okienko z paska menu: przy urządzeniu tylko spinacz i „…”, bez wiersza ze stanem baterii i procesora.
    var compact = false
    @State private var targeted = false

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: Theme.Spacing.m) {
                IconTile(symbol: device.symbol, size: 34, isActive: device.online)
                VStack(alignment: .leading, spacing: 2) {
                    Text(device.name).font(.callout.weight(.medium)).foregroundStyle(Theme.Colors.textPrimary)
                    HStack(spacing: 4) {
                        Circle().fill(device.online ? Color.green : Theme.Colors.textSecondary).frame(width: 6, height: 6)
                        Text(status).font(.caption).foregroundStyle(Theme.Colors.textSecondary)
                    }
                }
                Spacer()
                if device.paired, device.disconnected {
                    Button("Połącz") { model.connect(device) }
                        .buttonStyle(.glow)
                        .controlSize(.small)
                        .help(Text("Połącz z powrotem po obu stronach: pliki, schowek i synchronizacja"))
                    Menu {
                        connectionItems
                        Divider()
                        Button("Zapomnij to urządzenie", role: .destructive) { model.forget(device) }
                    } label: { Image(systemName: "ellipsis") }
                        .menuIndicator(.hidden)
                        .fixedSize()
                } else if device.paired {
                    if model.busyDevices.contains(device.id) { ProgressView().controlSize(.small) }
                    Button { chooseFiles() } label: { Image(systemName: "paperclip") }
                        .help(Text("Wyślij pliki…"))
                    // Poza siecią: pliki idą do kolejki (spinacz działa), schowek i ekran nie mają sensu — wyszarzone.
                    if !compact {
                        Button { model.sendClipboard(to: device) } label: { Image(systemName: "doc.on.clipboard") }
                            .help(Text("Wyślij schowek"))
                            .disabled(!device.online)
                        Button { model.openScreen(of: device, control: true) } label: { Image(systemName: "display") }
                            .help(Text("Pokaż ekran i steruj"))
                            .disabled(!device.online)
                    }
                    Menu {
                        if compact {
                            Button("Wyślij schowek", systemImage: "doc.on.clipboard") { model.sendClipboard(to: device) }
                                .disabled(!device.online)
                        }
                        Button("Pokaż ekran (tylko podgląd)", systemImage: "eye") { model.openScreen(of: device, control: false) }
                            .disabled(!device.online)
                        Button("Pokaż ekran i steruj", systemImage: "cursorarrow.click") { model.openScreen(of: device, control: true) }
                            .disabled(!device.online)
                        Divider()
                        Button("Pobierz schowek", systemImage: "arrow.down.doc") { model.pullClipboard(from: device, paste: false) }
                        Button(model.isSyncing(with: device.id) ? "Wyłącz synchronizację folderu" : "Synchronizuj folder Ferry Sync",
                               systemImage: "arrow.triangle.2.circlepath") {
                            model.setSync(!model.isSyncing(with: device.id), with: device)
                        }
                        Button(model.isSharing(with: device.id) ? "Wyłącz wspólną mysz" : "Wspólna mysz i klawiatura",
                               systemImage: "cursorarrow.motionlines") {
                            model.setSharing(!model.isSharing(with: device.id), with: device.id)
                        }
                        if model.isSharing(with: device.id) {
                            Button("Układ ekranów…", systemImage: "rectangle.split.2x1") { LayoutWindow.show(model: model, device: device) }
                        }
                        if device.manualHost != nil {
                            Divider()
                            Button("Usuń stały adres (\(device.manualHost ?? ""))", systemImage: "network.slash") { model.clearManualAddress(device) }
                        }
                        Divider()
                        Button("Rozłącz (bez zapominania)", systemImage: "pause.circle") { model.disconnect(device) }
                        connectionItems
                        Divider()
                        Button("Zapomnij to urządzenie", role: .destructive) { model.forget(device) }
                    } label: { Image(systemName: "ellipsis") }
                        .menuIndicator(.hidden)
                        .fixedSize()
                } else {
                    if device.acceptsGuests {
                        Button("Wyślij") { chooseFiles() }
                            .controlSize(.small)
                            .help(Text("Ten komputer przyjmuje teraz pliki od gości — bez parowania"))
                    }
                    Button("Sparuj") { model.pair(device) }
                        .buttonStyle(.glow)
                        .controlSize(.small)
                }
            }
            .buttonStyle(.borderless)
            if !compact, let status = model.peerStatus[device.id] {
                let low = (status.battery ?? 1) < 0.15 && !status.charging
                Label(status.summary, systemImage: low ? "battery.25" : "gauge.with.dots.needle.33percent")
                    .font(.caption2)
                    .foregroundStyle(low ? Theme.Colors.warning : Theme.Colors.textSecondary)
                    .lineLimit(1)
                    .padding(.leading, 40)
            }
            if targeted {
                Text("Upuść, żeby wysłać do: \(device.name)").font(.caption).foregroundStyle(Theme.Colors.accentLight)
            }
            if let queued = model.queuedText(for: device) {
                HStack(spacing: 4) {
                    Image(systemName: "tray.full").font(.caption2)
                    Text(queued).font(.caption).lineLimit(2)
                    Spacer(minLength: 4)
                    Button("Anuluj") { model.cancelQueue(device) }.buttonStyle(.accentLink).font(.caption)
                }
                .foregroundStyle(Theme.Colors.accentLight)
            }
            if device.unreachable, model.deviceErrors[device.id] == nil {
                Text((device.failure ?? .other).advice).font(.caption).foregroundStyle(Theme.Colors.warning)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if let error = model.deviceErrors[device.id] {
                Text(error).font(.caption).foregroundStyle(Theme.Colors.error).fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(Theme.Spacing.m)
        .background(RoundedRectangle(cornerRadius: 12, style: .continuous)
            .fill(targeted ? Theme.Colors.accent.opacity(0.18) : Theme.Colors.surface))
        .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous)
            .strokeBorder(targeted ? Theme.Colors.accent : Theme.Colors.border, lineWidth: targeted ? 2 : 1))
        .onDrop(of: [.fileURL], isTargeted: device.paired || device.acceptsGuests ? $targeted : .constant(false)) { providers in
            guard device.paired || device.acceptsGuests else { return false }
            Task { @MainActor in
                var urls: [URL] = []
                for provider in providers {
                    if let url = try? await provider.loadFileURL() { urls.append(url) }
                }
                model.sendFiles(urls, to: device)
            }
            return true
        }
        .animation(Theme.spring, value: targeted)
    }

    @ViewBuilder private var connectionItems: some View {
        Toggle("Łącz automatycznie", isOn: Binding(get: { model.autoConnects(device) }, set: { model.setAutoConnect($0, for: device) }))
    }

    private var status: String {
        if device.disconnected, device.peerQuit { return String(localized: "Ferry wyłączony na drugim komputerze") }
        if device.disconnected, device.pausedByPeer { return String(localized: "Rozłączony przez drugi komputer") }
        if device.disconnected { return device.nearby ? String(localized: "Rozłączony · w sieci") : String(localized: "Rozłączony") }
        if !device.paired, device.acceptsGuests { return String(localized: "W pobliżu · przyjmuje pliki od gości") }
        if !device.paired { return String(localized: "W pobliżu · niesparowane") }
        if device.unreachable { return String(localized: "W sieci, ale nie można się połączyć") }
        if device.online, device.direct { return device.host.map { String(localized: "Po adresie · \($0)") } ?? String(localized: "W sieci") }
        if device.online { return device.host.map { String(localized: "W sieci · \($0)") } ?? String(localized: "W sieci") }
        return String(localized: "Poza siecią")
    }

    private func chooseFiles() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = true
        panel.prompt = String(localized: "Wyślij")
        panel.message = String(localized: "Wybierz pliki albo foldery dla: \(device.name)")
        NSApp.activate(ignoringOtherApps: true)
        if panel.runModal() == .OK { model.sendFiles(panel.urls, to: device) }
    }
}

struct TransferRow: View {
    @Environment(FerryModel.self) private var model
    let transfer: Transfer

    var body: some View {
        HStack(spacing: Theme.Spacing.s) {
            Image(systemName: transfer.incoming ? "arrow.down.circle.fill" : "arrow.up.circle.fill")
                .foregroundStyle(Theme.accentGradient)
            VStack(alignment: .leading, spacing: 3) {
                Text(title).font(.caption).foregroundStyle(Theme.Colors.textPrimary).lineLimit(1)
                switch transfer.state {
                case .running:
                    ProgressView(value: transfer.progress).controlSize(.small)
                    if let speed = speedText {
                        Text(speed).font(.caption2).foregroundStyle(Theme.Colors.textSecondary)
                    }
                case .done:
                    Text(detail).font(.caption2).foregroundStyle(Theme.Colors.textSecondary)
                case let .failed(message):
                    Text(message).font(.caption2).foregroundStyle(Theme.Colors.error).lineLimit(2)
                }
            }
            Spacer()
            if transfer.state == .done, transfer.incoming {
                Button { model.reveal(transfer) } label: { Image(systemName: "magnifyingglass") }
                    .buttonStyle(.borderless)
                    .help(Text("Pokaż w Finderze"))
            }
        }
    }

    private var title: String {
        let files = String(localized: "\(transfer.files) plików")
        return transfer.incoming ? String(localized: "Od: \(transfer.peerName) · \(files)")
                                 : String(localized: "Do: \(transfer.peerName) · \(files)")
    }

    private var speedText: String? {
        if transfer.retry > 0 { return String(localized: "Połączenie przerwane — próba \(transfer.retry + 1)…") }
        guard transfer.bytesPerSecond > 1 else { return nil }
        var text = ByteCountFormatter.string(fromByteCount: Int64(transfer.bytesPerSecond), countStyle: .file) + "/s"
        if let remaining = transfer.remaining {
            let formatter = DateComponentsFormatter()
            formatter.unitsStyle = .abbreviated
            formatter.allowedUnits = remaining >= 3600 ? [.hour, .minute] : remaining >= 60 ? [.minute] : [.second]
            text += " · " + String(localized: "zostało \(formatter.string(from: max(remaining, 1)) ?? "")")
        }
        return text
    }

    private var detail: String {
        ByteCountFormatter.string(fromByteCount: transfer.totalBytes, countStyle: .file) + " · "
            + transfer.date.formatted(date: .omitted, time: .shortened)
    }
}

extension NSItemProvider {
    func loadFileURL() async throws -> URL? {
        try await withCheckedThrowingContinuation { continuation in
            _ = loadObject(ofClass: URL.self) { url, error in
                if let error { continuation.resume(throwing: error) } else { continuation.resume(returning: url) }
            }
        }
    }
}

/// Wpis historii schowka: kliknięcie = z powrotem do schowka (i na drugi komputer).
struct ClipRow: View {
    @Environment(FerryModel.self) private var model
    let item: ClipItem
    @State private var hover = false

    var body: some View {
        Button { model.copyFromHistory(item) } label: {
            HStack(spacing: Theme.Spacing.s) {
                switch item.content {
                case let .image(png):
                    if let image = NSImage(data: png) {
                        Image(nsImage: image).resizable().aspectRatio(contentMode: .fill).frame(width: 28, height: 20).clipped()
                            .clipShape(RoundedRectangle(cornerRadius: 4))
                    }
                    Text("Obrazek").font(.caption).foregroundStyle(Theme.Colors.textPrimary)
                case .text, .rich:
                    Text(item.preview).font(.caption).foregroundStyle(Theme.Colors.textPrimary).lineLimit(1)
                }
                Spacer(minLength: 4)
                Text(item.from ?? String(localized: "ten Mac")).font(.caption2).foregroundStyle(Theme.Colors.textSecondary).lineLimit(1)
            }
            .padding(.horizontal, 6)
            .padding(.vertical, 4)
            .background(RoundedRectangle(cornerRadius: 6).fill(hover ? Theme.Colors.elevated : .clear))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hover = $0 }
        .help(Text("Kliknij, żeby skopiować"))
    }
}

