import SwiftUI

// Części wspólne okienka w pasku menu i głównego okna Ferry.

/// Ktoś ogląda / steruje tym Makiem albo wspólna mysz steruje innym komputerem.
struct ActivityBanner: View {
    @Environment(FerryModel.self) private var model

    var body: some View {
        if !model.remoteViewers.isEmpty {
            Label("Połączony: \(Array(Set(model.remoteViewers)).sorted().joined(separator: ", "))", systemImage: "eye.fill")
                .font(.caption.weight(.medium))
                .foregroundStyle(Theme.Colors.warning)
        }
        if let active = model.sharedActive {
            Label("Mysz i klawiatura sterują: \(active) (⌃⌥⎋ — powrót)", systemImage: "cursorarrow.motionlines")
                .font(.caption.weight(.medium))
                .foregroundStyle(Theme.Colors.accentLight)
        } else if model.sharedLocked, model.sharedPeerID != nil {
            HStack {
                Label("Kursor zablokowany na tym Macu", systemImage: "lock.fill")
                    .font(.caption.weight(.medium))
                    .foregroundStyle(Theme.Colors.accentLight)
                Spacer(minLength: 4)
                Button("Odblokuj") { model.sharedLocked = false }.buttonStyle(.accentLink).font(.caption)
            }
        } else if let error = model.sharedError {
            Label(error, systemImage: "exclamationmark.triangle.fill").font(.caption).foregroundStyle(Theme.Colors.warning)
        }
    }
}

/// Tryb gościa: każdy w tej sieci może wysłać pliki — z paskiem odliczania.
struct GuestBanner: View {
    @Environment(FerryModel.self) private var model

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(alignment: .top) {
                Label("Tryb gościa: każdy w tej sieci może wysłać Ci pliki", systemImage: "person.badge.clock")
                    .font(.caption.weight(.medium))
                    .foregroundStyle(Theme.Colors.accentLight)
                    .fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 4)
                Button("Wyłącz") { model.setGuestMode(false) }.buttonStyle(.accentLink).font(.caption)
            }
            ProgressView(value: model.guestRemaining, total: FerryModel.guestDuration).controlSize(.small).tint(Theme.Colors.accent)
            Text("Jeszcze \(Int((model.guestRemaining / 60).rounded(.up))) min")
                .font(.caption2).foregroundStyle(Theme.Colors.textSecondary)
        }
        .padding(Theme.Spacing.m)
        .background(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(Theme.Colors.accent.opacity(0.12)))
        .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(Theme.Colors.accent.opacity(0.5)))
    }
}

/// Stan Ferry Sync z jednym komputerem: przyciski „Synchronizuj teraz” i „Otwórz folder”.
struct SyncStatusRow: View {
    @Environment(FerryModel.self) private var model
    let peerID: String

    private var device: DeviceItem? { model.devices.first { $0.id == peerID } }

    var body: some View {
        let state = model.syncState(for: peerID)
        HStack(spacing: Theme.Spacing.s) {
            Image(systemName: state.syncing ? "arrow.triangle.2.circlepath.circle.fill" : "arrow.triangle.2.circlepath")
                .foregroundStyle(Theme.accentGradient)
            VStack(alignment: .leading, spacing: 1) {
                Text("Ferry Sync · \(device?.name ?? model.syncFolderName(for: peerID))")
                    .font(.caption.weight(.medium)).foregroundStyle(Theme.Colors.textPrimary)
                Text(syncText(state)).font(.caption2).foregroundStyle(Theme.Colors.textSecondary).lineLimit(2)
            }
            Spacer()
            Button { model.syncNow(peerID) } label: { Image(systemName: "arrow.clockwise") }
                .buttonStyle(.borderless)
                .disabled(state.syncing)
                .help(Text("Synchronizuj teraz"))
            Button { model.openSyncFolder(peerID) } label: { Image(systemName: "folder") }
                .buttonStyle(.borderless)
                .help(Text("Otwórz folder tego komputera"))
        }
    }

    private func syncText(_ state: FerryModel.SyncPeerState) -> String {
        if let text = state.state { return text }
        if state.syncing { return String(localized: "Synchronizuję…") }
        guard let last = state.last else {
            return device?.online == true ? String(localized: "Czekam na pierwszą synchronizację…") : String(localized: "Drugi komputer jest poza siecią.")
        }
        var parts = [String(localized: "Zsynchronizowano \(last.date.formatted(date: .omitted, time: .shortened))")]
        if last.pulled + last.pushed > 0 { parts.append("↓\(last.pulled) ↑\(last.pushed)") }
        if last.conflicts > 0 { parts.append(String(localized: "konflikty: \(last.conflicts)")) }
        return parts.joined(separator: " · ")
    }
}

/// Z którymi komputerami synchronizować (każdy we własnym folderze) i pytanie przed zmianami.
struct SyncSettings: View {
    @Environment(FerryModel.self) private var model

    var body: some View {
        @Bindable var model = model
        let paired = model.devices.filter(\.paired)
        if paired.isEmpty {
            Text("Najpierw sparuj komputer.").font(.caption).foregroundStyle(Theme.Colors.textSecondary)
        }
        // Wiersze: opis po lewej, przyciski i przełącznik równo przy prawej krawędzi (wcześniej przełącznik stał tuż za nazwą,
        // w innym miejscu w każdym wierszu).
        ForEach(paired) { device in
            let syncing = model.isSyncing(with: device.id)
            HStack(spacing: Theme.Spacing.m) {
                VStack(alignment: .leading, spacing: 1) {
                    Text(verbatim: device.name)
                    if syncing {
                        Text(verbatim: "~/Ferry Sync/\(model.syncFolderName(for: device.id))")
                            .font(.caption2).foregroundStyle(Theme.Colors.textSecondary)
                    }
                }
                Spacer(minLength: Theme.Spacing.m)
                if syncing {
                    Button("Otwórz") { model.openSyncFolder(device.id) }.controlSize(.small)
                }
                Toggle(isOn: Binding(get: { syncing }, set: { model.setSync($0, with: device) })) { Text(verbatim: device.name) }
                    .toggleStyle(.switch).controlSize(.small).labelsHidden()
            }
        }
        Hairline()
        HStack(spacing: Theme.Spacing.m) {
            Text("Folder główny: \(model.syncRoot.path.replacingOccurrences(of: NSHomeDirectory(), with: "~"))")
                .font(.caption).foregroundStyle(Theme.Colors.textSecondary)
            Spacer(minLength: Theme.Spacing.m)
            Button("Otwórz") { model.openSyncFolder() }.controlSize(.small)
        }
        HStack(spacing: Theme.Spacing.m) {
            Text("Pytaj, zanim drugi komputer zmieni albo usunie moje pliki (Akceptuj / Odrzuć)")
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: Theme.Spacing.m)
            Toggle("Pytaj, zanim drugi komputer zmieni albo usunie moje pliki (Akceptuj / Odrzuć)", isOn: $model.confirmSyncChanges)
                .toggleStyle(.switch).controlSize(.small).labelsHidden()
        }
        Text("Każdy komputer ma własny folder w Ferry Sync, a jego zawartość jest taka sama na obu komputerach. Usunięte pliki trafiają do Kosza, a przy zmianie po obu stronach naraz zostają obie wersje. Odrzucona zmiana nie ginie — Twoja wersja zostaje. Na drugim komputerze wybierz ten komputer.")
            .font(.caption2).foregroundStyle(Theme.Colors.textSecondary).fixedSize(horizontal: false, vertical: true)
    }
}

/// Lista komputerów z „Połącz po adresie IP…”.
struct DeviceList: View {
    @Environment(FerryModel.self) private var model
    /// Okienko z paska menu: bez „Połącz po adresie IP…” (jest w menu „Więcej”) i z mniejszą liczbą przycisków.
    var compact = false
    @State private var manualAddress = ""
    @State private var showManual = false

    var body: some View {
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
                DeviceRow(device: device, compact: compact)
            }
            if let error = model.pairingError {
                Text(error).font(.caption).foregroundStyle(Theme.Colors.error)
            }
            if compact {
                // „Połącz po adresie IP…” jest w menu „Więcej” okienka.
            } else if showManual {
                HStack {
                    TextField("Adres IP (też Tailscale), np. 192.168.1.20", text: $manualAddress)
                        .textFieldStyle(.roundedBorder)
                        .onSubmit(connectManual)
                    Button("Połącz", action: connectManual)
                        .disabled(manualAddress.trimmingCharacters(in: .whitespaces).isEmpty)
                }
            } else {
                Button("Połącz po adresie IP…") { showManual = true }
                    .buttonStyle(.accentLink)
                    .font(.caption)
            }
        }
    }

    private func connectManual() {
        model.pair(address: manualAddress)
        manualAddress = ""
        showManual = false
    }
}

/// Bieżące przesyłanie (z „Wyczyść” dla zakończonych).
struct TransferList: View {
    @Environment(FerryModel.self) private var model
    var limit = Int.max

    var body: some View {
        VStack(alignment: .leading, spacing: Theme.Spacing.s) {
            HStack {
                Text("Przesyłanie").font(.caption.weight(.semibold)).foregroundStyle(Theme.Colors.textSecondary)
                Spacer()
                if model.transfers.contains(where: { $0.state != .running }) {
                    Button("Wyczyść") { model.clearFinishedTransfers() }
                        .buttonStyle(.accentLink)
                        .font(.caption)
                }
            }
            ForEach(model.transfers.prefix(limit)) { transfer in
                TransferRow(transfer: transfer)
            }
        }
    }
}

/// Historia schowka: w menu skrócona (4 + „Więcej”), w oknie cała.
struct ClipHistoryList: View {
    @Environment(FerryModel.self) private var model
    var compact = false
    @State private var showAll = false

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text("Historia schowka").font(.caption.weight(.semibold)).foregroundStyle(Theme.Colors.textSecondary)
                Spacer()
                if compact {
                    Button(showAll ? "Mniej" : "Więcej") { showAll.toggle() }
                        .buttonStyle(.accentLink)
                        .font(.caption)
                        .opacity(model.clipHistory.count > 4 ? 1 : 0)
                }
                Button("Wyczyść") { model.clearHistory() }
                    .buttonStyle(.accentLink)
                    .font(.caption)
            }
            if compact {
                ScrollView {
                    VStack(alignment: .leading, spacing: 2) {
                        ForEach(model.clipHistory.prefix(showAll ? FerryModel.historyLimit : 4)) { item in ClipRow(item: item) }
                    }
                }
                .frame(maxHeight: showAll ? 220 : nil)
            } else {
                VStack(alignment: .leading, spacing: 2) {
                    ForEach(model.clipHistory) { item in ClipRow(item: item) }
                }
            }
        }
    }
}

/// Prośby czekające na decyzję (przychodzące pliki, zmiany w Ferry Sync) — z odliczaniem.
struct ApprovalBanner: View {
    @Environment(FerryModel.self) private var model

    var body: some View {
        ForEach(model.approvals) { request in
            HStack(alignment: .center, spacing: Theme.Spacing.s) {
                Image(systemName: "questionmark.circle.fill").font(.title3).foregroundStyle(Theme.Colors.warning)
                VStack(alignment: .leading, spacing: 1) {
                    Text(verbatim: request.title).font(.callout.weight(.semibold)).foregroundStyle(Theme.Colors.textPrimary)
                    Text(verbatim: request.detail).font(.caption).foregroundStyle(Theme.Colors.textSecondary).lineLimit(2)
                    Text(timerInterval: Date()...request.deadline, countsDown: true)
                        .font(.caption2.monospacedDigit()).foregroundStyle(Theme.Colors.textSecondary)
                }
                Spacer(minLength: 4)
                Button("Odrzuć") { model.answerApproval(request.id, accept: false) }
                Button("Akceptuj") { model.answerApproval(request.id, accept: true) }
                    .buttonStyle(.glow)
                    .keyboardShortcut(.defaultAction)
            }
            .padding(Theme.Spacing.m)
            .background(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(Theme.Colors.warning.opacity(0.1)))
            .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(Theme.Colors.warning.opacity(0.45)))
        }
    }
}
