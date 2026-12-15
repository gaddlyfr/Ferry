import AppKit
import SwiftUI

/// Sekcje głównego okna Ferry (pasek boczny jak w Sift).
enum MainSection: String, CaseIterable, Identifiable, Hashable {
    case devices
    case groups
    case network
    case transfers
    case clipboard
    case sync
    case phone
    case settings

    var id: String { rawValue }

    var title: LocalizedStringKey {
        switch self {
        case .devices: "Urządzenia"
        case .groups: "Grupy"
        case .network: "Sieć"
        case .transfers: "Przesyłanie"
        case .clipboard: "Schowek"
        case .sync: "Ferry Sync"
        case .phone: "Telefon"
        case .settings: "Ustawienia"
        }
    }

    var symbol: String {
        switch self {
        case .devices: "laptopcomputer.and.iphone"
        case .groups: "person.3"
        case .network: "circle.hexagongrid"
        case .transfers: "arrow.left.arrow.right"
        case .clipboard: "doc.on.clipboard"
        case .sync: "arrow.triangle.2.circlepath"
        case .phone: "iphone.gen3"
        case .settings: "gearshape"
        }
    }

    static let sidebar: [(title: LocalizedStringKey, sections: [MainSection])] = [
        ("Przegląd", [.devices, .groups, .network]),
        ("Pliki i schowek", [.transfers, .clipboard, .sync, .phone]),
        ("Aplikacja", [.settings]),
    ]
}

/// Wybrana sekcja — wspólna dla okna i przycisków w pasku menu (np. „Historia” otwiera „Przesyłanie”).
@Observable
@MainActor
final class MainNavigation {
    static let shared = MainNavigation()

    var section: MainSection? {
        didSet { UserDefaults.standard.set(section?.rawValue, forKey: "mainSection") }
    }

    private init() {
        let saved = UserDefaults.standard.string(forKey: "mainSection").flatMap(MainSection.init(rawValue:)) ?? .devices
        // „Telefon” uruchamia serwer dla telefonu — nie otwieramy go sam z siebie przy starcie.
        section = saved == .phone ? .devices : saved
    }
}

/// Główne okno: Ferry jako zwykła aplikacja (ikona w Docku, gdy okno jest otwarte), obok okienka w pasku menu.
enum MainWindow {
    private static var window: NSWindow?

    @MainActor
    static func show(model: FerryModel, section: MainSection? = nil) {
        if let section { MainNavigation.shared.section = section }
        if window == nil {
            let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1120, height: 720),
                                  styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
                                  backing: .buffered, defer: false)
            window.titlebarAppearsTransparent = true
            window.titleVisibility = .hidden
            window.title = "Ferry"
            window.isReleasedWhenClosed = false
            window.appearance = NSAppearance(named: .darkAqua)
            window.minSize = NSSize(width: 860, height: 540)
            window.center()
            window.setFrameAutosaveName("FerryMain")
            NotificationCenter.default.addObserver(forName: NSWindow.willCloseNotification, object: window, queue: .main) { _ in
                MainActor.assumeIsolated {
                    // Zamknięte okno nic nie liczy w tle (grafika, serwer telefonu); Ferry zostaje w pasku menu.
                    MainWindow.window?.contentViewController = nil
                    // Ikona w Docku znika dopiero, gdy nie ma innych okien (np. podglądu ekranu).
                    let others = NSApp.windows.contains { $0 !== MainWindow.window && $0.isVisible && $0.styleMask.contains(.titled) }
                    if !others { NSApp.setActivationPolicy(.accessory) }
                }
            }
            self.window = window
        }
        // Nowe okno ma od razu pusty widok — sprawdzamy kontroler, nie `contentView` (inaczej pierwsze otwarcie było szare).
        if let window, window.contentViewController == nil {
            let frame = window.frame
            let controller = NSHostingController(rootView: AnyView(MainView().environment(model).preferredColorScheme(.dark)))
            controller.sizingOptions = []
            window.contentViewController = controller
            window.setFrame(frame, display: false)
        }
        NSApp.setActivationPolicy(.regular)
        NSApp.activate(ignoringOtherApps: true)
        window?.makeKeyAndOrderFront(nil)
    }
}

struct MainView: View {
    @Environment(FerryModel.self) private var model
    @Bindable private var navigation = MainNavigation.shared

    var body: some View {
        NavigationSplitView {
            sidebar
                .navigationSplitViewColumnWidth(min: 200, ideal: 220, max: 270)
        } detail: {
            Group {
                if model.welcomeDone { detail(navigation.section ?? .devices) } else { WelcomePage() }
            }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(AuroraBackground(radius: 620))
                .safeAreaInset(edge: .top) {
                    // Prośby („X chce wysłać pliki”) widać w każdej sekcji.
                    if !model.approvals.isEmpty {
                        VStack(spacing: Theme.Spacing.s) { ApprovalBanner() }
                            .frame(maxWidth: 720)
                            .padding(.horizontal, Theme.Spacing.xl)
                            .padding(.top, 34)
                    }
                }
        }
        .tint(Theme.Colors.accent)
        .buttonStyle(.subtle)
        .onAppear { model.refreshNow() }
        // Wybór sekcji w pasku bocznym przy ekranie powitalnym = przejście do Ferry (inaczej klik nic nie zmieniał).
        .onChange(of: navigation.section) { _, _ in
            if !model.welcomeDone { model.welcomeDone = true }
        }
    }

    private var sidebar: some View {
        List(selection: $navigation.section) {
            ForEach(Array(MainSection.sidebar.enumerated()), id: \.offset) { _, group in
                Section {
                    ForEach(group.sections) { section in
                        Label {
                            HStack {
                                Text(section.title).foregroundStyle(Theme.Colors.textPrimary)
                                Spacer()
                                badge(section)
                            }
                        } icon: {
                            Image(systemName: section.symbol).foregroundStyle(Theme.accentGradient)
                        }
                        .tag(section)
                    }
                } header: {
                    Text(group.title).foregroundStyle(Theme.Colors.textSecondary)
                }
            }
        }
        .listStyle(.sidebar)
        .scrollContentBackground(.hidden)
        .background(Theme.Colors.surface.opacity(0.6))
        .safeAreaInset(edge: .top) {
            HStack(spacing: 10) {
                Image(nsImage: NSApp.applicationIconImage)
                    .resizable()
                    .interpolation(.high)
                    .frame(width: 30, height: 30)
                    .shadow(color: Theme.Colors.accent.opacity(0.35), radius: 8)
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 0) {
                    Text("Ferry").font(.title3.weight(.bold)).foregroundStyle(Theme.Colors.textPrimary)
                    Text(verbatim: model.deviceName).font(.caption).foregroundStyle(Theme.Colors.textSecondary).lineLimit(1)
                }
                Spacer()
            }
            .padding(.horizontal, Theme.Spacing.l)
            .padding(.top, Theme.Spacing.xl)
            .padding(.bottom, Theme.Spacing.s)
        }
    }

    /// Liczniki przy sekcjach: komputery w sieci, trwające przesyłanie.
    @ViewBuilder private func badge(_ section: MainSection) -> some View {
        switch section {
        case .devices where !model.onlinePaired.isEmpty:
            Text(verbatim: "\(model.onlinePaired.count)").font(.caption2.weight(.semibold)).foregroundStyle(Theme.Colors.textSecondary)
        case .transfers where model.transfers.contains { $0.state == .running }:
            Image(systemName: "arrow.left.arrow.right.circle.fill").font(.caption).foregroundStyle(Theme.Colors.accentLight)
        default:
            EmptyView()
        }
    }

    @ViewBuilder private func detail(_ section: MainSection) -> some View {
        switch section {
        case .devices: DevicesPage()
        case .groups: GroupsPage()
        case .network: NetworkView()
        case .transfers: TransfersPage()
        case .clipboard: ClipboardPage()
        case .sync: SyncPage()
        case .phone: PhonePage()
        case .settings: SettingsView()
        }
    }
}

/// Nagłówek strony w oknie (ikona w kafelku, tytuł, opis).
struct PageHeader: View {
    let symbol: String
    let title: LocalizedStringKey
    var subtitle: Text?

    var body: some View {
        HStack(spacing: Theme.Spacing.m) {
            IconTile(symbol: symbol, size: 44)
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .font(.system(size: 26, weight: .bold))
                    .tracking(-0.4)
                    .foregroundStyle(Theme.Colors.textPrimary)
                    .accessibilityAddTraits(.isHeader)
                if let subtitle { subtitle.font(.caption).foregroundStyle(Theme.Colors.textSecondary) }
            }
            Spacer()
        }
    }
}

/// Strona przewijana o wygodnej szerokości.
private struct Page<Content: View>: View {
    @ViewBuilder let content: Content

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: Theme.Spacing.l) { content }
                .frame(maxWidth: 720, alignment: .leading)
                .padding(.horizontal, Theme.Spacing.xl)
                .padding(.top, 34)
                .padding(.bottom, Theme.Spacing.xl)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
    }
}

private struct DevicesPage: View {
    @Environment(FerryModel.self) private var model

    var body: some View {
        Page {
            PageHeader(symbol: "laptopcomputer.and.iphone", title: "Urządzenia",
                       subtitle: Text("Przeciągnij pliki na komputer, żeby je wysłać. Wszystko idzie bezpośrednio w sieci lokalnej, szyfrowane."))
            UpdateBanner(checker: model.updates)
            if let error = model.startError {
                Label(error, systemImage: "exclamationmark.triangle.fill").font(.caption).foregroundStyle(Theme.Colors.warning)
            }
            ActivityBanner()
            if model.guestActive { GuestBanner() }
            DeviceList()
            HStack(spacing: Theme.Spacing.m) {
                Button("Folder Ferry", systemImage: "folder") { model.openDownloads() }
                if !model.guestActive {
                    Button("Przyjmij od gościa (10 min)", systemImage: "person.badge.plus") { model.setGuestMode(true) }
                        .help(Text("Niesparowane komputery w tej sieci mogą przez 10 minut wysłać Ci pliki"))
                }
            }
        }
    }
}

private struct TransfersPage: View {
    @Environment(FerryModel.self) private var model

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            if !model.transfers.isEmpty {
                TransferList()
                    .frame(maxWidth: 720, alignment: .leading)
                    .padding(.horizontal, Theme.Spacing.xl)
                    .padding(.top, 34)
            }
            HistoryView()
                .frame(maxWidth: 720 + 2 * Theme.Spacing.xl, alignment: .leading)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }
}

private struct ClipboardPage: View {
    @Environment(FerryModel.self) private var model

    var body: some View {
        @Bindable var model = model
        Page {
            PageHeader(symbol: "doc.on.clipboard", title: "Schowek",
                       subtitle: Text("Skopiowany tekst trafia na drugi komputer; ⌃⌥V wkleja jego schowek tutaj."))
            VStack(alignment: .leading, spacing: Theme.Spacing.m) {
                Toggle(isOn: $model.clipboardSync) {
                    VStack(alignment: .leading, spacing: 0) {
                        Text("Wspólny schowek")
                        if let last = model.lastClipboard {
                            Text("Ostatnio z: \(last.from), \(last.date.formatted(date: .omitted, time: .shortened))")
                                .font(.caption2).foregroundStyle(Theme.Colors.textSecondary)
                        }
                    }
                }
                Toggle(isOn: $model.allowClipboardPull) {
                    ToggleLabel(title: "Pozwól sparowanym komputerom pobrać schowek tego Maca", detail: "Ich skrót ⌃⌥V / Ctrl+Alt+V")
                }
                Toggle(isOn: $model.clipboardFiles) {
                    ToggleLabel(title: "Pliki skopiowane w Finderze też przez schowek",
                                detail: "Do 100 MB, między Makami z Ferry 2.3 — ⌘V wkleja je na drugim Macu")
                }
                Toggle(isOn: $model.keepClipHistory) {
                    ToggleLabel(title: "Pamiętaj historię schowka po ponownym uruchomieniu", detail: "Tylko tekst, zapisany na tym Macu")
                }
            }
            .toggleStyle(.trailingSwitch)
            .card()
            if model.clipHistory.isEmpty {
                EmptyStateCard(symbol: "doc.on.clipboard", title: "Historia schowka jest pusta.",
                               subtitle: "Tu pojawi się tekst skopiowany na tym i na sparowanych komputerach.")
            } else {
                ClipHistoryList().card()
            }
        }
    }
}

private struct SyncPage: View {
    @Environment(FerryModel.self) private var model

    var body: some View {
        Page {
            PageHeader(symbol: "arrow.triangle.2.circlepath", title: "Ferry Sync",
                       subtitle: Text("Osobny folder dla każdego komputera — taki sam po obu stronach."))
            if !model.syncPeerIDs.isEmpty {
                VStack(alignment: .leading, spacing: Theme.Spacing.s) {
                    ForEach(model.syncPeerIDs, id: \.self) { SyncStatusRow(peerID: $0) }
                }
                .card()
            }
            VStack(alignment: .leading, spacing: Theme.Spacing.s) { SyncSettings() }.card()
            Button("Pokaż w sieci", systemImage: "circle.hexagongrid") { MainNavigation.shared.section = .network }
                .disabled(model.syncPeerIDs.isEmpty)
        }
    }
}

/// Telefon: serwer działa, póki ta strona jest otwarta.
private struct PhonePage: View {
    @Environment(FerryModel.self) private var model
    @State private var session: PhoneSession?

    var body: some View {
        ScrollView {
            if let session { PhoneView(session: session) }
        }
        .onAppear { if session == nil { session = PhoneSession(model: model) } }
        .task {
            // Adres w kodzie QR odświeżany co 5 s (zmiana sieci przy otwartej stronie).
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(5))
                session?.refreshAddresses()
            }
        }
        .onDisappear {
            session?.stop()
            session = nil
        }
    }
}
