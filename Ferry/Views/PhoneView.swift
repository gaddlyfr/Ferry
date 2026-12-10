import CoreImage.CIFilterBuiltins
import Darwin
import SwiftUI
import UniformTypeIdentifiers

/// Okno „Telefon”: serwer działa, póki okno jest otwarte.
enum PhoneWindow {
    private static var window: NSWindow?
    private static var session: PhoneSession?

    @MainActor
    static func show(model: FerryModel) {
        if window == nil {
            let session = PhoneSession(model: model)
            let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 640, height: 560),
                                  styleMask: [.titled, .closable, .fullSizeContentView], backing: .buffered, defer: false)
            window.titlebarAppearsTransparent = true
            window.title = String(localized: "Telefon")
            window.isReleasedWhenClosed = false
            window.appearance = NSAppearance(named: .darkAqua)
            window.contentView = NSHostingView(rootView: PhoneView(session: session).environment(model))
            window.center()
            NotificationCenter.default.addObserver(forName: NSWindow.willCloseNotification, object: window, queue: .main) { _ in
                MainActor.assumeIsolated {
                    PhoneWindow.session?.stop()
                    PhoneWindow.session = nil
                    PhoneWindow.window = nil
                }
            }
            self.session = session
            self.window = window
        }
        NSApp.activate(ignoringOtherApps: true)
        window?.makeKeyAndOrderFront(nil)
    }
}

/// Serwer dla telefonu + listy do okna.
@Observable
@MainActor
final class PhoneSession {
    struct Item: Identifiable, Equatable {
        let id: String
        let url: URL
        let name: String
        let size: Int64
    }

    private let server: PhoneServer
    private(set) var shared: [Item] = []
    private(set) var received: [Item] = []
    let addresses: [String]
    var address: String?
    private(set) var error: String?

    init(model: FerryModel) {
        server = PhoneServer(downloads: model.downloads, deviceName: model.deviceName)
        addresses = Self.addresses()
        address = addresses.first
        do {
            try server.start()
        } catch {
            self.error = error.localizedDescription
        }
        server.onReceived = { [weak self, weak model] url, size in
            Task { @MainActor in
                self?.received.insert(Item(id: UUID().uuidString, url: url, name: url.lastPathComponent, size: size), at: 0)
                model?.phoneReceived(url, size: size)
            }
        }
    }

    var url: String? { address.map { server.url(for: $0) } }

    func stop() { server.stop() }

    func share(_ urls: [URL]) {
        // Foldery: ich pliki (bez podfolderów), jak w wersji Windows.
        let files = urls.flatMap { url -> [URL] in
            var isDirectory: ObjCBool = false
            guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory) else { return [] }
            guard isDirectory.boolValue else { return [url] }
            return ((try? FileManager.default.contentsOfDirectory(at: url, includingPropertiesForKeys: nil, options: .skipsHiddenFiles)) ?? [])
        }
        server.share(files)
        shared = server.sharedFiles.map { Item(id: $0.id, url: $0.url, name: $0.name, size: $0.size) }
    }

    func unshare(_ item: Item) {
        server.unshare(item.id)
        shared.removeAll { $0.id == item.id }
    }

    /// Adresy IPv4 do kodu: najpierw Wi-Fi/Ethernet (en*), potem inne, na końcu Tailscale (100.64/10); bez wirtualnych mostków.
    static func addresses() -> [String] {
        var found: [(String, Int)] = []
        var list: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&list) == 0, let first = list else { return [] }
        defer { freeifaddrs(list) }
        var pointer: UnsafeMutablePointer<ifaddrs>? = first
        while let entry = pointer?.pointee {
            defer { pointer = entry.ifa_next }
            let flags = Int32(entry.ifa_flags)
            guard flags & IFF_UP != 0, flags & IFF_LOOPBACK == 0, let address = entry.ifa_addr,
                  address.pointee.sa_family == sa_family_t(AF_INET) else { continue }
            let name = String(cString: entry.ifa_name)
            if name.hasPrefix("bridge") || name.hasPrefix("vmnet") || name.hasPrefix("awdl") || name.hasPrefix("llw") { continue }
            var host = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN))
            address.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { pointer in
                var addr = pointer.pointee.sin_addr
                inet_ntop(AF_INET, &addr, &host, socklen_t(INET_ADDRSTRLEN))
            }
            let text = String(cString: host)
            guard PhoneServer.isPrivate(text), !text.hasPrefix("169.254."), !text.hasPrefix("127.") else { continue }
            let octets = text.split(separator: ".").compactMap { Int($0) }
            let tailscale = octets.count == 4 && octets[0] == 100 && (64...127).contains(octets[1])
            found.append((text, tailscale ? 2 : name.hasPrefix("en") ? 0 : 1))
        }
        var seen = Set<String>()
        return found.sorted { $0.1 < $1.1 }.map(\.0).filter { seen.insert($0).inserted }
    }

    /// Kod QR (CoreImage) jako obrazek do powiększenia bez wygładzania.
    static func qr(_ text: String) -> NSImage? {
        let filter = CIFilter.qrCodeGenerator()
        filter.message = Data(text.utf8)
        filter.correctionLevel = "M"
        guard let output = filter.outputImage?.transformed(by: CGAffineTransform(scaleX: 8, y: 8)),
              let cg = CIContext().createCGImage(output, from: output.extent) else { return nil }
        return NSImage(cgImage: cg, size: NSSize(width: output.extent.width, height: output.extent.height))
    }
}

/// Telefon bez aplikacji: kod QR z adresem strony, pliki do pobrania i odebrane z telefonu.
struct PhoneView: View {
    @Bindable var session: PhoneSession
    @State private var targeted = false

    var body: some View {
        VStack(alignment: .leading, spacing: Theme.Spacing.l) {
            HStack(spacing: Theme.Spacing.m) {
                Image(systemName: "iphone.gen3")
                    .font(.title2)
                    .foregroundStyle(Theme.accentGradient)
                    .frame(width: 44, height: 44)
                    .background(RoundedRectangle(cornerRadius: 12).fill(Theme.Colors.accent.opacity(0.14)))
                VStack(alignment: .leading, spacing: 2) {
                    Text("Telefon").font(.title2.weight(.semibold)).foregroundStyle(Theme.Colors.textPrimary)
                    Text("Bez aplikacji — zeskanuj kod aparatem. Telefon musi być w tej samej sieci Wi-Fi.")
                        .font(.caption).foregroundStyle(Theme.Colors.textSecondary)
                }
            }
            HStack(alignment: .top, spacing: Theme.Spacing.l) {
                qrCard
                VStack(alignment: .leading, spacing: Theme.Spacing.m) {
                    sharedCard
                    receivedCard
                }
            }
        }
        .padding(.horizontal, Theme.Spacing.xl)
        .padding(.top, 34)
        .padding(.bottom, Theme.Spacing.xl)
        .frame(width: 640)
        .background(Theme.Colors.background)
        .tint(Theme.Colors.accent)
    }

    private var qrCard: some View {
        VStack(spacing: Theme.Spacing.s) {
            if let url = session.url, let image = PhoneSession.qr(url) {
                Image(nsImage: image)
                    .interpolation(.none)
                    .resizable()
                    .frame(width: 200, height: 200)
                    .padding(10)
                    .background(RoundedRectangle(cornerRadius: 12).fill(Color.white))
                Text(url).font(.caption2.monospaced()).foregroundStyle(Theme.Colors.textSecondary).textSelection(.enabled)
                    .multilineTextAlignment(.center).frame(width: 220)
                Button("Kopiuj adres", systemImage: "doc.on.doc") {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(url, forType: .string)
                }
                .controlSize(.small)
                if session.addresses.count > 1 {
                    Picker("Sieć", selection: $session.address) {
                        ForEach(session.addresses, id: \.self) { Text($0).tag(Optional($0)) }
                    }
                    .labelsHidden()
                    .controlSize(.small)
                    .frame(width: 200)
                }
            } else {
                Text(session.error ?? String(localized: "Brak połączenia z siecią — podłącz Maca do Wi-Fi albo kabla."))
                    .font(.caption).foregroundStyle(Theme.Colors.warning).frame(width: 220)
            }
        }
        .padding(Theme.Spacing.l)
        .background(RoundedRectangle(cornerRadius: Theme.cardRadius, style: .continuous).fill(Theme.Colors.surface))
        .overlay(RoundedRectangle(cornerRadius: Theme.cardRadius, style: .continuous).strokeBorder(Theme.Colors.border))
    }

    private var sharedCard: some View {
        VStack(alignment: .leading, spacing: Theme.Spacing.s) {
            HStack {
                Text("Do pobrania na telefon").font(.callout.weight(.semibold)).foregroundStyle(Theme.Colors.textPrimary)
                Spacer()
                Button("Dodaj…", systemImage: "plus") { addFiles() }.controlSize(.small)
            }
            if session.shared.isEmpty {
                Text("Przeciągnij tu pliki albo kliknij „Dodaj…” — pojawią się na stronie w telefonie.")
                    .font(.caption).foregroundStyle(Theme.Colors.textSecondary).fixedSize(horizontal: false, vertical: true)
            }
            ForEach(session.shared) { item in
                row(item) {
                    Button { session.unshare(item) } label: { Image(systemName: "xmark") }.help(Text("Usuń z listy"))
                }
            }
        }
        .padding(Theme.Spacing.m)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(targeted ? Theme.Colors.accent.opacity(0.18) : Theme.Colors.surface))
        .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous)
            .strokeBorder(targeted ? Theme.Colors.accent : Theme.Colors.border, lineWidth: targeted ? 2 : 1))
        .onDrop(of: [.fileURL], isTargeted: $targeted) { providers in
            Task { @MainActor in
                var urls: [URL] = []
                for provider in providers { if let url = try? await provider.loadFileURL() { urls.append(url) } }
                session.share(urls)
            }
            return true
        }
    }

    private var receivedCard: some View {
        VStack(alignment: .leading, spacing: Theme.Spacing.s) {
            Text("Odebrane z telefonu").font(.callout.weight(.semibold)).foregroundStyle(Theme.Colors.textPrimary)
            if session.received.isEmpty {
                Text("Na stronie w telefonie wybierz „Wyślij pliki” — trafią do Pobrane/Ferry.")
                    .font(.caption).foregroundStyle(Theme.Colors.textSecondary).fixedSize(horizontal: false, vertical: true)
            }
            ScrollView {
                VStack(spacing: 4) {
                    ForEach(session.received) { item in
                        row(item) {
                            Button { NSWorkspace.shared.activateFileViewerSelecting([item.url]) } label: { Image(systemName: "magnifyingglass") }
                                .help(Text("Pokaż w Finderze"))
                        }
                    }
                }
            }
            .frame(maxHeight: 150)
        }
        .padding(Theme.Spacing.m)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(Theme.Colors.surface))
        .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(Theme.Colors.border))
    }

    private func row(_ item: PhoneSession.Item, @ViewBuilder action: () -> some View) -> some View {
        HStack(spacing: Theme.Spacing.s) {
            Image(nsImage: NSWorkspace.shared.icon(forFile: item.url.path)).resizable().frame(width: 20, height: 20)
            VStack(alignment: .leading, spacing: 0) {
                Text(item.name).font(.caption).foregroundStyle(Theme.Colors.textPrimary).lineLimit(1).truncationMode(.middle)
                Text(ByteCountFormatter.string(fromByteCount: item.size, countStyle: .file)).font(.caption2).foregroundStyle(Theme.Colors.textSecondary)
            }
            Spacer(minLength: 4)
            action().buttonStyle(.borderless)
        }
    }

    private func addFiles() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = true
        panel.prompt = String(localized: "Udostępnij")
        panel.message = String(localized: "Pliki do pobrania na telefon")
        if panel.runModal() == .OK { session.share(panel.urls) }
    }
}
