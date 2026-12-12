import AppKit
import SwiftUI

/// Grupy połączeń: utwórz grupę z PIN-em albo dołącz do grupy z sieci — kto zna PIN, łączy się z całą grupą.
struct GroupsPage: View {
    @Environment(FerryModel.self) private var model

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: Theme.Spacing.l) {
                PageHeader(symbol: "person.3", title: "Grupy",
                           subtitle: Text("Utwórz grupę i podaj jej PIN innym. Kto go wpisze, połączy się ze wszystkimi w grupie — bez porównywania kodów."))
                ForEach(model.groups) { GroupCard(group: $0) }
                let nearby = model.nearbyGroups
                if !nearby.isEmpty {
                    Text("Grupy w sieci").font(.headline).foregroundStyle(Theme.Colors.textPrimary)
                    ForEach(nearby) { NearbyGroupRow(group: $0) }
                }
                NewGroupCard()
                Text("Grupy działają na Macu i Windows z Ferry 1.8.3 lub nowszym.")
                    .font(.caption)
                    .foregroundStyle(Theme.Colors.textSecondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .frame(maxWidth: 720, alignment: .leading)
            .padding(.horizontal, Theme.Spacing.xl)
            .padding(.top, 34)
            .padding(.bottom, Theme.Spacing.xl)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }
}

/// Moja grupa: członkowie, PIN, wysyłka do wszystkich, wyjście.
private struct GroupCard: View {
    @Environment(FerryModel.self) private var model
    let group: FerryGroup
    @State private var showPIN = false
    @State private var confirmLeave = false

    var body: some View {
        let members = model.members(of: group)
        VStack(alignment: .leading, spacing: Theme.Spacing.m) {
            HStack {
                Image(systemName: "person.3.fill").foregroundStyle(Theme.accentGradient)
                Text(verbatim: group.name).font(.title3.weight(.semibold)).foregroundStyle(Theme.Colors.textPrimary)
                Spacer()
                Text("\(members.count) w grupie").font(.caption).foregroundStyle(Theme.Colors.textSecondary)
            }
            if group.locked {
                HStack {
                    Label("Zablokowana po zbyt wielu błędnych PIN-ach — nikt nie dołączy.", systemImage: "lock.fill")
                        .font(.caption).foregroundStyle(Theme.Colors.warning)
                    Spacer()
                    Button("Odblokuj") { model.unlockGroup(group) }
                }
            }
            ForEach(model.streamers(in: group.id)) { device in
                HStack {
                    Label("\(device.name) nadaje ekran", systemImage: "dot.radiowaves.left.and.right")
                        .foregroundStyle(Theme.Colors.accentLight)
                    Spacer()
                    Button("Oglądaj", systemImage: "play.rectangle") { model.watchStream(of: device) }
                        .buttonStyle(.borderedProminent)
                }
                .padding(Theme.Spacing.s)
                .background(RoundedRectangle(cornerRadius: 10).fill(Theme.Colors.accent.opacity(0.12)))
            }
            VStack(alignment: .leading, spacing: 6) {
                ForEach(members) { member in
                    HStack(spacing: Theme.Spacing.s) {
                        Image(systemName: member.symbol)
                            .foregroundStyle(member.online ? AnyShapeStyle(Theme.accentGradient) : AnyShapeStyle(Theme.Colors.textSecondary))
                            .frame(width: 20)
                        Text(verbatim: member.name).foregroundStyle(Theme.Colors.textPrimary)
                        if member.isMe {
                            Text("(ten Mac)").font(.caption).foregroundStyle(Theme.Colors.textSecondary)
                        }
                        Spacer()
                        if member.pending {
                            Text("łączenie…").font(.caption).foregroundStyle(Theme.Colors.textSecondary)
                        } else if !member.isMe {
                            if member.online, let device = model.devices.first(where: { $0.id == member.id && $0.paired }) {
                                Button { model.openScreen(of: device, control: false) } label: { Image(systemName: "display") }
                                    .buttonStyle(.borderless)
                                    .help(Text("Podgląd ekranu"))
                                Button { model.openScreen(of: device, control: true) } label: { Image(systemName: "cursorarrow.motionlines") }
                                    .buttonStyle(.borderless)
                                    .help(Text("Steruj"))
                            }
                            Circle().fill(member.online ? Color.green : Theme.Colors.textSecondary).frame(width: 6, height: 6)
                            Text(member.online ? "w sieci" : "poza siecią").font(.caption).foregroundStyle(Theme.Colors.textSecondary)
                        }
                    }
                }
            }
            GroupSyncRow(group: group)
            VStack(alignment: .leading, spacing: 4) {
                Toggle(isOn: Binding(get: { model.isStreaming(to: group.id) }, set: { model.setStreaming($0, to: group) })) {
                    Text("Nadawaj mój ekran grupie")
                }
                Toggle(isOn: Binding(get: { model.allowsGroupControl(group.id) }, set: { model.setGroupControl($0, for: group) })) {
                    Text("Pozwól członkom grupy oglądać i sterować tym Makiem")
                }
                Text("Nadawanie: członkowie dostają „Oglądaj” i widzą Twój ekran (bez sterowania), do wyłączenia albo zamknięcia Ferry. Każde oglądanie i sterowanie widać w powiadomieniu.")
                    .font(.caption)
                    .foregroundStyle(Theme.Colors.textSecondary)
                    .fixedSize(horizontal: false, vertical: true)
                if model.allowScreenView || model.allowControl {
                    globalAccessWarning
                }
            }
            .toggleStyle(.trailingSwitch)
            HStack(spacing: Theme.Spacing.s) {
                Text("PIN:").font(.callout).foregroundStyle(Theme.Colors.textSecondary)
                Text(verbatim: showPIN ? group.pin : String(repeating: "•", count: group.pin.count))
                    .font(.callout.monospacedDigit().weight(.semibold))
                    .foregroundStyle(Theme.Colors.textPrimary)
                    .textSelection(.enabled)
                Button(showPIN ? "Ukryj" : "Pokaż") { showPIN.toggle() }.buttonStyle(.accentLink).font(.caption)
            }
            HStack(spacing: Theme.Spacing.m) {
                Button("Wyślij pliki do grupy…", systemImage: "paperplane") { pickAndSend() }
                    .disabled(!members.contains { !$0.isMe && $0.online && !$0.pending })
                Spacer()
                Button("Wyjdź z grupy", role: .destructive) { confirmLeave = true }
            }
        }
        .card()
        .confirmationDialog(Text("Wyjść z grupy „\(group.name)”?"), isPresented: $confirmLeave) {
            Button("Wyjdź", role: .destructive) { model.leaveGroup(group) }
        } message: {
            Text("Komputery sparowane tylko przez tę grupę zostaną zapomniane (po obu stronach). Sparowane kodem zostają.")
        }
    }

    /// Ogólna zgoda z Ustawień i tak pozwala każdemu sparowanemu komputerowi oglądać/sterować — przełączniki grupy tylko dokładają.
    private var globalAccessWarning: some View {
        HStack(alignment: .center, spacing: Theme.Spacing.s) {
            Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(Theme.Colors.warning)
            Group {
                if model.allowControl {
                    Text("Ustawienia pozwalają każdemu sparowanemu komputerowi oglądać ten ekran i sterować tym Makiem — także bez tych przełączników.")
                } else {
                    Text("Ustawienia pozwalają każdemu sparowanemu komputerowi oglądać ten ekran — także bez tych przełączników.")
                }
            }
                .font(.caption)
                .foregroundStyle(Theme.Colors.warning)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
            Button("Wyłącz") {
                model.allowScreenView = false
                model.allowControl = false
            }
            .help(Text("Wyłącza „Pozwól sparowanym komputerom oglądać ten ekran” i „Pozwól sterować myszą i klawiaturą” w Ustawieniach"))
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 7)
        .background(Theme.Colors.warning.opacity(0.12), in: RoundedRectangle(cornerRadius: 8))
        .padding(.top, 6)
    }

    private func pickAndSend() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = true
        panel.prompt = String(localized: "Wyślij")
        NSApp.activate(ignoringOtherApps: true)
        guard panel.runModal() == .OK else { return }
        model.sendFiles(panel.urls, toGroup: group)
    }
}

/// Wspólny folder grupy: włącznik, stan, otwarcie.
private struct GroupSyncRow: View {
    @Environment(FerryModel.self) private var model
    let group: FerryGroup

    var body: some View {
        let on = model.isGroupSyncing(group.id)
        let state = model.groupSyncState(group.id)
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: Theme.Spacing.m) {
                Text("Wspólny folder grupy")
                Spacer(minLength: Theme.Spacing.m)
                if on {
                    if state.syncing { ProgressView().controlSize(.small) }
                    Button("Otwórz folder", systemImage: "folder") { model.openGroupSyncFolder(group) }.controlSize(.small)
                }
                Toggle(isOn: Binding(get: { on }, set: { model.setGroupSync($0, for: group) })) {
                    Text("Wspólny folder grupy")
                }
                .toggleStyle(.switch).controlSize(.small).labelsHidden()
            }
            if on {
                Group {
                    if let text = state.state {
                        Text(verbatim: text).foregroundStyle(Theme.Colors.warning)
                    } else if let last = state.last {
                        Text("Ferry Sync/\(model.groupSyncFolderName(group)) · ostatnio \(last.date.formatted(date: .omitted, time: .shortened))")
                    } else {
                        Text("Ferry Sync/\(model.groupSyncFolderName(group)) — ten sam u każdego członka, który go włączy.")
                    }
                }
                .font(.caption)
                .foregroundStyle(Theme.Colors.textSecondary)
            }
        }
    }
}

/// Grupa w sieci, do której można dołączyć PIN-em.
private struct NearbyGroupRow: View {
    @Environment(FerryModel.self) private var model
    let group: NearbyGroup
    @State private var pin = ""
    @State private var error: String?

    var body: some View {
        let joining = model.joiningGroup == group.id
        VStack(alignment: .leading, spacing: Theme.Spacing.s) {
            HStack(spacing: Theme.Spacing.m) {
                Image(systemName: "person.3").foregroundStyle(Theme.accentGradient)
                VStack(alignment: .leading, spacing: 0) {
                    Text(verbatim: group.name).foregroundStyle(Theme.Colors.textPrimary)
                    Text("\(group.hosts.count) w sieci").font(.caption).foregroundStyle(Theme.Colors.textSecondary)
                }
                Spacer()
                SecureField("PIN", text: $pin)
                    .textFieldStyle(.roundedBorder)
                    .frame(width: 110)
                    .onSubmit(join)
                if joining {
                    ProgressView().controlSize(.small)
                } else {
                    Button("Dołącz", action: join).disabled(pin.isEmpty)
                }
            }
            if let error {
                Text(verbatim: error).font(.caption).foregroundStyle(Theme.Colors.error)
            }
        }
        .card()
    }

    private func join() {
        guard model.joiningGroup == nil, !pin.isEmpty else { return }
        error = nil
        Task {
            error = await model.joinGroup(group, pin: pin)
            if error == nil { pin = "" }
        }
    }
}

/// Nowa grupa: nazwa i PIN (losowy, można zmienić).
private struct NewGroupCard: View {
    @Environment(FerryModel.self) private var model
    @State private var name = ""
    @State private var pin = GroupCrypto.randomPIN()
    @State private var error: String?

    var body: some View {
        VStack(alignment: .leading, spacing: Theme.Spacing.s) {
            Text("Nowa grupa").font(.headline).foregroundStyle(Theme.Colors.textPrimary)
            HStack(spacing: Theme.Spacing.m) {
                TextField("Nazwa, np. Biuro", text: $name)
                    .textFieldStyle(.roundedBorder)
                    .onSubmit(create)
                TextField("PIN", text: $pin)
                    .textFieldStyle(.roundedBorder)
                    .font(.body.monospacedDigit())
                    .frame(width: 110)
                Button("Utwórz", action: create).disabled(name.trimmingCharacters(in: .whitespaces).isEmpty)
            }
            Text("PIN: 4–8 cyfr. Podaj go tylko osobom, które mają dołączyć — kto go zna, łączy się ze wszystkimi w grupie. Po 10 błędnych PIN-ach grupa się blokuje.")
                .font(.caption)
                .foregroundStyle(Theme.Colors.textSecondary)
                .fixedSize(horizontal: false, vertical: true)
            if let error {
                Text(verbatim: error).font(.caption).foregroundStyle(Theme.Colors.error)
            }
        }
        .card()
    }

    private func create() {
        error = model.createGroup(name: name, pin: pin)
        if error == nil {
            name = ""
            pin = GroupCrypto.randomPIN()
        }
    }
}
