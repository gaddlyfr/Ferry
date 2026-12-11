import SwiftUI
import UniformTypeIdentifiers

/// Okienko z ikony w pasku menu.
struct MenuBarView: View {
    @Environment(FerryModel.self) private var model
    @Environment(\.openWindow) private var openWindow
    @State private var manualAddress = ""
    @State private var showManual = false
    @State private var showAllHistory = false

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
            activity
            if model.guestActive { guestBanner }
            devices
            if model.syncPeerID != nil { syncStatus }
            if !model.transfers.isEmpty { transfers }
            if !model.clipHistory.isEmpty { history }
            Divider().overlay(Theme.Colors.border)
            footer
        }
        .padding(Theme.Spacing.l)
        .frame(width: 360)
        .background(Theme.Colors.background)
        .tint(Theme.Colors.accent)
        .onAppear { model.refreshNow() }
    }

    private var header: some View {
        HStack(spacing: Theme.Spacing.s) {
            Image(systemName: "point.3.connected.trianglepath.dotted")
                .font(.title2)
                .foregroundStyle(Theme.accentGradient)
            VStack(alignment: .leading, spacing: 0) {
                Text("Ferry").font(.headline).foregroundStyle(Theme.Colors.textPrimary)
                Text(model.deviceName).font(.caption).foregroundStyle(Theme.Colors.textSecondary)
            }
            Spacer()
            Button("Sieć", systemImage: "circle.hexagongrid") { NetworkWindow.show(model: model) }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .help(Text("Okno Ferry: komputery i ich pliki w 3D"))
            Button {
                openWindow(id: FerryApp.settingsWindowID)
                NSApp.activate(ignoringOtherApps: true)
            } label: {
                Image(systemName: "gearshape")
            }
            .buttonStyle(.borderless)
            .help(Text("Ustawienia"))
        }
    }

    /// Ktoś ogląda / steruje tym Makiem albo wspólna mysz steruje innym komputerem.
    @ViewBuilder private var activity: some View {
        if !model.remoteViewers.isEmpty {
            Label("Połączony: \(Array(Set(model.remoteViewers)).sorted().joined(separator: ", "))", systemImage: "eye.fill")
                .font(.caption.weight(.medium))
                .foregroundStyle(Theme.Colors.warning)
        }
        if let active = model.sharedActive {
            Label("Mysz i klawiatura sterują: \(active) (⌃⌥⎋ — powrót)", systemImage: "cursorarrow.motionlines")
                .font(.caption.weight(.medium))
                .foregroundStyle(Theme.Colors.accentLight)
        } else if let error = model.sharedError {
            Label(error, systemImage: "exclamationmark.triangle.fill").font(.caption).foregroundStyle(Theme.Colors.warning)
        }
    }

    /// Tryb gościa: każdy w tej sieci może wysłać pliki — z paskiem odliczania.
    private var guestBanner: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(alignment: .top) {
                Label("Tryb gościa: każdy w tej sieci może wysłać Ci pliki", systemImage: "person.badge.clock")
                    .font(.caption.weight(.medium))
                    .foregroundStyle(Theme.Colors.accentLight)
                    .fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 4)
                Button("Wyłącz") { model.setGuestMode(false) }.buttonStyle(.link).font(.caption)
            }
            ProgressView(value: model.guestRemaining, total: FerryModel.guestDuration).controlSize(.small).tint(Theme.Colors.accent)
            Text("Jeszcze \(Int((model.guestRemaining / 60).rounded(.up))) min")
                .font(.caption2).foregroundStyle(Theme.Colors.textSecondary)
        }
        .padding(Theme.Spacing.m)
        .background(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(Theme.Colors.accent.opacity(0.12)))
        .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(Theme.Colors.accent.opacity(0.5)))
    }

    private var syncStatus: some View {
        HStack(spacing: Theme.Spacing.s) {
            Image(systemName: model.syncing ? "arrow.triangle.2.circlepath.circle.fill" : "arrow.triangle.2.circlepath")
                .foregroundStyle(Theme.accentGradient)
            VStack(alignment: .leading, spacing: 1) {
                Text("Ferry Sync · \(model.syncDevice?.name ?? "?")").font(.caption.weight(.medium)).foregroundStyle(Theme.Colors.textPrimary)
                Text(syncText).font(.caption2).foregroundStyle(Theme.Colors.textSecondary).lineLimit(2)
            }
            Spacer()
            Button { model.syncNow() } label: { Image(systemName: "arrow.clockwise") }
                .buttonStyle(.borderless)
                .disabled(model.syncing)
                .help(Text("Synchronizuj teraz"))
            Button { model.openSyncFolder() } label: { Image(systemName: "folder") }
                .buttonStyle(.borderless)
                .help(Text("Otwórz folder Ferry Sync"))
        }
    }

    private var syncText: String {
        if let state = model.syncState { return state }
        if model.syncing { return String(localized: "Synchronizuję…") }
        guard let last = model.lastSync else {
            return model.syncDevice?.online == true ? String(localized: "Czekam na pierwszą synchronizację…") : String(localized: "Drugi komputer jest poza siecią.")
        }
        var parts = [String(localized: "Zsynchronizowano \(last.date.formatted(date: .omitted, time: .shortened))")]
        if last.pulled + last.pushed > 0 { parts.append("↓\(last.pulled) ↑\(last.pushed)") }
        if last.conflicts > 0 { parts.append(String(localized: "konflikty: \(last.conflicts)")) }
        return parts.joined(separator: " · ")
    }

    private var history: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text("Historia schowka").font(.caption.weight(.semibold)).foregroundStyle(Theme.Colors.textSecondary)
                Spacer()
                Button(showAllHistory ? "Mniej" : "Więcej") { showAllHistory.toggle() }
                    .buttonStyle(.link)
                    .font(.caption)
                    .opacity(model.clipHistory.count > 4 ? 1 : 0)
                Button("Wyczyść") { model.clearHistory() }
                    .buttonStyle(.link)
                    .font(.caption)
            }
            ScrollView {
                VStack(alignment: .leading, spacing: 2) {
                    ForEach(model.clipHistory.prefix(showAllHistory ? FerryModel.historyLimit : 4)) { item in
                        ClipRow(item: item)
                    }
                }
            }
            .frame(maxHeight: showAllHistory ? 220 : nil)
        }
    }

    @ViewBuilder private var devices: some View {
        let list = model.devices
        VStack(alignment: .leading, spacing: Theme.Spacing.s) {
            if list.isEmpty {
                VStack(alignment: .leading, spacing: 6) {
                    Text("Szukam komputerów w sieci…")
                        .font(.callout.weight(.medium))
                        .foregroundStyle(Theme.Colors.textPrimary)
                    Text("Uruchom Ferry na drugim komputerze (Mac albo Windows) w tej samej sieci Wi-Fi.")
                        .font(.caption)
                        .foregroundStyle(Theme.Colors.textSecondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .card()
            }
            ForEach(list) { device in
                DeviceRow(device: device)
            }
            if let error = model.pairingError {
                Text(error).font(.caption).foregroundStyle(Theme.Colors.error)
            }
            if showManual {
                HStack {
                    TextField("Adres IP (też Tailscale), np. 192.168.1.20", text: $manualAddress)
                        .textFieldStyle(.roundedBorder)
                        .onSubmit(connectManual)
                    Button("Połącz", action: connectManual)
                        .disabled(manualAddress.trimmingCharacters(in: .whitespaces).isEmpty)
                }
            } else {
                Button("Połącz po adresie IP…") { showManual = true }
                    .buttonStyle(.link)
                    .font(.caption)
            }
        }
    }

    private func connectManual() {
        model.pair(address: manualAddress)
        manualAddress = ""
        showManual = false
    }

    private var transfers: some View {
        VStack(alignment: .leading, spacing: Theme.Spacing.s) {
            HStack {
                Text("Przesyłanie").font(.caption.weight(.semibold)).foregroundStyle(Theme.Colors.textSecondary)
                Spacer()
                if model.transfers.contains(where: { $0.state != .running }) {
                    Button("Wyczyść") { model.clearFinishedTransfers() }
                        .buttonStyle(.link)
                        .font(.caption)
                }
            }
            ForEach(model.transfers.prefix(4)) { transfer in
                TransferRow(transfer: transfer)
            }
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
            .toggleStyle(.switch)
            if !model.guestActive {
                Button("Przyjmij od gościa (10 min)", systemImage: "person.badge.plus") { model.setGuestMode(true) }
                    .buttonStyle(.borderless)
                    .font(.callout)
                    .help(Text("Niesparowane komputery w tej sieci mogą przez 10 minut wysłać Ci pliki"))
            }
            HStack {
                Button("Folder Ferry", systemImage: "folder") { model.openDownloads() }
                    .buttonStyle(.borderless)
                Button("Historia", systemImage: "clock.arrow.circlepath") { HistoryWindow.show(model: model) }
                    .buttonStyle(.borderless)
                Button("Telefon", systemImage: "iphone.gen3") { PhoneWindow.show(model: model) }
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
    @State private var targeted = false

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: Theme.Spacing.m) {
                Image(systemName: device.symbol)
                    .font(.title3)
                    .foregroundStyle(device.online ? AnyShapeStyle(Theme.accentGradient) : AnyShapeStyle(Theme.Colors.textSecondary))
                    .frame(width: 28)
                VStack(alignment: .leading, spacing: 2) {
                    Text(device.name).font(.callout.weight(.medium)).foregroundStyle(Theme.Colors.textPrimary)
                    HStack(spacing: 4) {
                        Circle().fill(device.online ? Color.green : Theme.Colors.textSecondary).frame(width: 6, height: 6)
                        Text(status).font(.caption).foregroundStyle(Theme.Colors.textSecondary)
                    }
                }
                Spacer()
                if device.paired {
                    if model.busyDevices.contains(device.id) { ProgressView().controlSize(.small) }
                    Button { chooseFiles() } label: { Image(systemName: "paperclip") }
                        .help(Text("Wyślij pliki…"))
                    Button { model.sendClipboard(to: device) } label: { Image(systemName: "doc.on.clipboard") }
                        .help(Text("Wyślij schowek"))
                    Button { model.openScreen(of: device, control: true) } label: { Image(systemName: "display") }
                        .help(Text("Pokaż ekran i steruj"))
                    Menu {
                        Button("Pokaż ekran (tylko podgląd)", systemImage: "eye") { model.openScreen(of: device, control: false) }
                        Button("Pokaż ekran i steruj", systemImage: "cursorarrow.click") { model.openScreen(of: device, control: true) }
                        Divider()
                        Button("Pobierz schowek", systemImage: "arrow.down.doc") { model.pullClipboard(from: device, paste: false) }
                        Button(model.syncPeerID == device.id ? "Wyłącz synchronizację folderu" : "Synchronizuj folder Ferry Sync",
                               systemImage: "arrow.triangle.2.circlepath") {
                            model.syncPeerID = model.syncPeerID == device.id ? nil : device.id
                        }
                        Button(model.sharedPeerID == device.id ? "Wyłącz wspólną mysz" : "Wspólna mysz i klawiatura",
                               systemImage: "cursorarrow.motionlines") {
                            model.sharedPeerID = model.sharedPeerID == device.id ? nil : device.id
                        }
                        if model.sharedPeerID == device.id {
                            Button("Układ ekranów…", systemImage: "rectangle.split.2x1") { LayoutWindow.show(model: model, device: device) }
                        }
                        if device.manualHost != nil {
                            Divider()
                            Button("Usuń stały adres (\(device.manualHost ?? ""))", systemImage: "network.slash") { model.clearManualAddress(device) }
                        }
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
                        .buttonStyle(.borderedProminent)
                        .controlSize(.small)
                }
            }
            .buttonStyle(.borderless)
            if let status = model.peerStatus[device.id] {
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
                    Button("Anuluj") { model.cancelQueue(device) }.buttonStyle(.link).font(.caption)
                }
                .foregroundStyle(Theme.Colors.accentLight)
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

    private var status: String {
        if !device.paired, device.acceptsGuests { return String(localized: "W pobliżu · przyjmuje pliki od gości") }
        if !device.paired { return String(localized: "W pobliżu · niesparowane") }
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
                case .text:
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

