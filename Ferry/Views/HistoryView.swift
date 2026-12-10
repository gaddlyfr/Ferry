import SwiftUI

/// Okno „Historia przesyłania”.
enum HistoryWindow {
    private static var window: NSWindow?

    @MainActor
    static func show(model: FerryModel) {
        if window == nil {
            let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 540, height: 600),
                                  styleMask: [.titled, .closable, .resizable, .fullSizeContentView], backing: .buffered, defer: false)
            window.titlebarAppearsTransparent = true
            window.title = String(localized: "Historia przesyłania")
            window.isReleasedWhenClosed = false
            window.appearance = NSAppearance(named: .darkAqua)
            window.minSize = NSSize(width: 420, height: 320)
            window.contentView = NSHostingView(rootView: HistoryView().environment(model))
            window.center()
            self.window = window
        }
        NSApp.activate(ignoringOtherApps: true)
        window?.makeKeyAndOrderFront(nil)
    }
}

/// Ostatnie 200 wysłanych i odebranych paczek: prędkość, „Pokaż w Finderze”, „Wyślij ponownie”.
struct HistoryView: View {
    @Environment(FerryModel.self) private var model
    @State private var message: String?

    var body: some View {
        let _ = model.historyVersion
        let entries = model.history.all
        VStack(alignment: .leading, spacing: Theme.Spacing.l) {
            HStack(spacing: Theme.Spacing.m) {
                Image(systemName: "clock.arrow.circlepath")
                    .font(.title2)
                    .foregroundStyle(Theme.accentGradient)
                    .frame(width: 44, height: 44)
                    .background(RoundedRectangle(cornerRadius: 12).fill(Theme.Colors.accent.opacity(0.14)))
                VStack(alignment: .leading, spacing: 2) {
                    Text("Historia przesyłania").font(.title2.weight(.semibold)).foregroundStyle(Theme.Colors.textPrimary)
                    Text(summary(entries)).font(.caption).foregroundStyle(Theme.Colors.textSecondary)
                }
                Spacer()
                if !entries.isEmpty {
                    Button("Wyczyść") { model.clearHistoryLog() }.buttonStyle(.link).font(.caption)
                }
            }
            if entries.isEmpty {
                VStack(spacing: 6) {
                    Image(systemName: "tray").font(.title).foregroundStyle(Theme.accentGradient)
                    Text("Jeszcze nic nie przesłano").font(.callout.weight(.semibold)).foregroundStyle(Theme.Colors.textPrimary)
                    Text("Tu pojawią się wysłane i odebrane pliki.").font(.caption).foregroundStyle(Theme.Colors.textSecondary)
                }
                .frame(maxWidth: .infinity)
                .card()
                Spacer()
            } else {
                ScrollView {
                    LazyVStack(spacing: Theme.Spacing.s) {
                        ForEach(entries) { entry in row(entry) }
                    }
                }
            }
            if let message {
                Text(message).font(.caption).foregroundStyle(Theme.Colors.error)
            }
        }
        .padding(.horizontal, Theme.Spacing.xl)
        .padding(.top, 34)
        .padding(.bottom, Theme.Spacing.l)
        .frame(minWidth: 420, minHeight: 320)
        .background(Theme.Colors.background)
        .tint(Theme.Colors.accent)
    }

    private func summary(_ entries: [HistoryEntry]) -> String {
        guard !entries.isEmpty else { return String(localized: "Wysłane i odebrane pliki") }
        let sent = entries.filter { !$0.incoming && $0.ok }.reduce(Int64(0)) { $0 + $1.bytes }
        let received = entries.filter { $0.incoming && $0.ok }.reduce(Int64(0)) { $0 + $1.bytes }
        return String(localized: "Wysłano \(ByteCountFormatter.string(fromByteCount: sent, countStyle: .file)) · odebrano \(ByteCountFormatter.string(fromByteCount: received, countStyle: .file))")
    }

    private func row(_ entry: HistoryEntry) -> some View {
        HStack(alignment: .top, spacing: Theme.Spacing.m) {
            Image(systemName: entry.incoming ? "arrow.down" : "arrow.up")
                .font(.callout.weight(.semibold))
                .foregroundStyle(Theme.Colors.accentLight)
                .frame(width: 34, height: 34)
                .background(RoundedRectangle(cornerRadius: 9).fill(Theme.Colors.accent.opacity(0.14)))
            VStack(alignment: .leading, spacing: 2) {
                let files = String(localized: "\(entry.files) plików")
                Text(entry.incoming ? String(localized: "Od: \(entry.peerName) · \(files)") : String(localized: "Do: \(entry.peerName) · \(files)"))
                    .font(.callout.weight(.semibold)).foregroundStyle(Theme.Colors.textPrimary).lineLimit(1)
                Text(entry.names).font(.caption).foregroundStyle(Theme.Colors.textPrimary).lineLimit(1).truncationMode(.middle)
                Text(entry.detail).font(.caption2).foregroundStyle(Theme.Colors.textSecondary)
                if let error = entry.error {
                    Text(error).font(.caption2).foregroundStyle(Theme.Colors.error).lineLimit(2)
                }
            }
            Spacer(minLength: 4)
            if model.canResend(entry) {
                Button { message = model.resend(entry) } label: { Image(systemName: "arrow.clockwise") }
                    .help(Text("Wyślij ponownie"))
            }
            Button { model.reveal(entry) } label: { Image(systemName: "magnifyingglass") }
                .help(Text("Pokaż w Finderze"))
        }
        .buttonStyle(.borderless)
        .padding(.horizontal, Theme.Spacing.m)
        .padding(.vertical, 10)
        .background(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(Theme.Colors.surface))
        .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(Theme.Colors.border))
    }
}
