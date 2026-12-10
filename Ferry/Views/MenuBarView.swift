import SwiftUI
import UniformTypeIdentifiers

/// Okienko z ikony w pasku menu.
struct MenuBarView: View {
    @Environment(FerryModel.self) private var model
    @Environment(\.openWindow) private var openWindow
    @State private var manualAddress = ""
    @State private var showManual = false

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
            devices
            if !model.transfers.isEmpty { transfers }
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
                    TextField("Adres IP, np. 192.168.1.20", text: $manualAddress)
                        .textFieldStyle(.roundedBorder)
                        .onSubmit(connectManual)
                    Button("Paruj", action: connectManual)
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
            HStack {
                Button("Folder Ferry", systemImage: "folder") { model.openDownloads() }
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
                    Menu {
                        Button("Zapomnij to urządzenie", role: .destructive) { model.forget(device) }
                    } label: { Image(systemName: "ellipsis") }
                        .menuIndicator(.hidden)
                        .fixedSize()
                } else {
                    Button("Sparuj") { model.pair(device) }
                        .buttonStyle(.borderedProminent)
                        .controlSize(.small)
                }
            }
            .buttonStyle(.borderless)
            if targeted {
                Text("Upuść, żeby wysłać do: \(device.name)").font(.caption).foregroundStyle(Theme.Colors.accentLight)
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
        .onDrop(of: [.fileURL], isTargeted: device.paired ? $targeted : .constant(false)) { providers in
            guard device.paired else { return false }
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
        if !device.paired { return String(localized: "W pobliżu · niesparowane") }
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
