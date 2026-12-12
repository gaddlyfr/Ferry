import SwiftUI

/// Ostatnie 200 wysłanych i odebranych paczek: prędkość, „Pokaż w Finderze”, „Wyślij ponownie”.
struct HistoryView: View {
    @Environment(FerryModel.self) private var model
    @State private var message: String?

    var body: some View {
        let _ = model.historyVersion
        let entries = model.history.all
        VStack(alignment: .leading, spacing: Theme.Spacing.l) {
            HStack(spacing: Theme.Spacing.m) {
                IconTile(symbol: "clock.arrow.circlepath", size: 44)
                VStack(alignment: .leading, spacing: 2) {
                    Text("Historia przesyłania").font(.title2.weight(.semibold)).foregroundStyle(Theme.Colors.textPrimary)
                    Text(summary(entries)).font(.caption).foregroundStyle(Theme.Colors.textSecondary)
                }
                Spacer()
                if !entries.isEmpty {
                    Button("Wyczyść") { model.clearHistoryLog() }.buttonStyle(.accentLink).font(.caption)
                }
            }
            if entries.isEmpty {
                EmptyStateCard(symbol: "tray", title: "Jeszcze nic nie przesłano", subtitle: "Tu pojawią się wysłane i odebrane pliki.")
                Spacer()
            } else {
                ScrollView {
                    LazyVStack(spacing: 0) {
                        ForEach(entries) { entry in
                            row(entry)
                            if entry.id != entries.last?.id {
                                Divider().overlay(Theme.Colors.border).padding(.leading, 34 + 2 * Theme.Spacing.m)
                            }
                        }
                    }
                    .background(RoundedRectangle(cornerRadius: Theme.cardRadius, style: .continuous).fill(Theme.Colors.surface))
                    .overlay(RoundedRectangle(cornerRadius: Theme.cardRadius, style: .continuous).strokeBorder(Theme.Colors.border))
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
            IconTile(symbol: entry.ok ? (entry.incoming ? "arrow.down" : "arrow.up") : "exclamationmark", active: entry.ok)
            VStack(alignment: .leading, spacing: 2) {
                let files = String(localized: "\(entry.files) plików")
                Text(entry.incoming ? String(localized: "Od: \(entry.peerName) · \(files)") : String(localized: "Do: \(entry.peerName) · \(files)"))
                    .font(.callout.weight(.medium)).foregroundStyle(Theme.Colors.textPrimary).lineLimit(1)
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
        .contentShape(Rectangle())
    }
}
