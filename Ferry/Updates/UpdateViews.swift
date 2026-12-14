import SwiftUI

/// Baner „Dostępna nowa wersja” — pokazywany tylko, gdy jest aktualizacja.
struct UpdateBanner: View {
    let checker: UpdateChecker

    var body: some View {
        if let version = checker.justUpdatedTo, !checker.updateAvailable {
            HStack(spacing: Theme.Spacing.s) {
                IconTile(symbol: "checkmark.seal.fill", size: 26)
                Text("Zaktualizowano do wersji \(version)")
                    .font(.callout.weight(.medium))
                    .foregroundStyle(Theme.Colors.textPrimary)
                Spacer()
                Button {
                    checker.dismissJustUpdated()
                } label: { Image(systemName: "xmark") }
                    .buttonStyle(.circleIcon)
                    .accessibilityLabel(Text("Zamknij"))
            }
            .modifier(BannerBackground())
        } else if checker.updateAvailable {
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: Theme.Spacing.s) {
                    IconTile(symbol: "arrow.down", size: 26)
                    Text("Dostępna wersja \(checker.latestVersionText)")
                        .font(.callout.weight(.medium))
                        .foregroundStyle(Theme.Colors.textPrimary)
                    Spacer()
                    InstallButton(checker: checker)
                }
                if case let .failed(message) = checker.installState {
                    Text(message).font(.caption).foregroundStyle(Theme.Colors.error)
                }
            }
            .modifier(BannerBackground())
        }
    }
}

/// Tło banerów: fioletowa poświata z jasną krawędzią.
private struct BannerBackground: ViewModifier {
    func body(content: Content) -> some View {
        let shape = RoundedRectangle(cornerRadius: 14, style: .continuous)
        content
            .padding(.vertical, 10)
            .padding(.horizontal, 12)
            .background(shape.fill(LinearGradient(colors: [Theme.Colors.accent.opacity(0.24), Theme.Colors.accent.opacity(0.10)],
                                                  startPoint: .topLeading, endPoint: .bottomTrailing)))
            .overlay(shape.strokeBorder(Theme.Colors.accentLight.opacity(0.30), lineWidth: 1))
    }
}

/// Sekcja ustawień: automatyczne sprawdzanie i przycisk „Sprawdź teraz”.
struct UpdateSettingsSection: View {
    @Bindable var checker: UpdateChecker

    var body: some View {
        VStack(alignment: .leading, spacing: Theme.Spacing.m) {
            ToggleRow("Sprawdzaj aktualizacje automatycznie", isOn: $checker.automaticChecks)
            ToggleRow("Instaluj aktualizacje samodzielnie", isOn: $checker.automaticInstall)
                .disabled(!checker.automaticChecks)
            Hairline()
            HStack {
                Text(status)
                    .font(.caption)
                    .foregroundStyle(Theme.Colors.textSecondary)
                Spacer()
                if checker.isChecking {
                    ProgressView().controlSize(.small)
                }
                if checker.updateAvailable {
                    InstallButton(checker: checker, compact: false)
                }
                Button("Sprawdź teraz") { Task { await checker.checkNow() } }
                    .buttonStyle(.subtle)
                    .disabled(checker.isChecking)
            }
            if case let .failed(message) = checker.installState {
                Text(message).font(.caption).foregroundStyle(Theme.Colors.error)
            }
            Text(checker.automaticInstall
                 ? "Nowa wersja pobiera się w tle, a aplikacja uruchamia się ponownie na sekundę — nic nie musisz klikać. Sprawdzanie łączy się tylko z publicznym API GitHuba; stara wersja trafia do Kosza."
                 : "Sprawdzanie łączy się tylko z publicznym API GitHuba. Aktualizacja instaluje się po kliknięciu „Zainstaluj” — stara wersja trafia do Kosza.")
                .font(.caption2)
                .foregroundStyle(Theme.Colors.textSecondary)
        }
    }

    private var status: String {
        if let error = checker.lastError { return error }
        if checker.updateAvailable { return String(localized: "Dostępna nowa wersja: \(checker.latestVersionText) (masz \(checker.currentVersion)).") }
        if checker.latest != nil { return String(localized: "Masz najnowszą wersję (\(checker.currentVersion)).") }
        return String(localized: "Wersja \(checker.currentVersion)")
    }
}

/// „Zainstaluj” (pobranie i podmiana jednym kliknięciem) albo „Pobierz” (strona wydania), gdy wydanie nie ma paczki.
struct InstallButton: View {
    let checker: UpdateChecker
    var compact = true

    var body: some View {
        if !checker.installState.isIdleOrFailed {
            HStack(spacing: 6) {
                ProgressView().controlSize(.small)
                Text(checker.installState.title).font(.caption)
            }
        } else if checker.canInstall {
            Button(compact ? "Zainstaluj" : "Zainstaluj \(checker.latestVersionText)") { Task { await checker.installUpdate() } }
                .buttonStyle(.glow)
                .controlSize(compact ? .small : .regular)
                .help(Text("Pobierze nową wersję, podmieni aplikację i uruchomi ją ponownie"))
        } else {
            Button(compact ? "Pobierz" : "Pobierz \(checker.latestVersionText)") { checker.openReleasePage() }
                .buttonStyle(.glow)
                .controlSize(compact ? .small : .regular)
        }
    }
}
