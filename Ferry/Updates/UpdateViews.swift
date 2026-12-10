import SwiftUI

/// Baner „Dostępna nowa wersja” — pokazywany tylko, gdy jest aktualizacja.
struct UpdateBanner: View {
    let checker: UpdateChecker

    var body: some View {
        if let version = checker.justUpdatedTo, !checker.updateAvailable {
            HStack(spacing: Theme.Spacing.s) {
                Image(systemName: "checkmark.seal.fill").foregroundStyle(Theme.accentGradient)
                Text("Zaktualizowano do wersji \(version)")
                    .font(.callout.weight(.medium))
                    .foregroundStyle(Theme.Colors.textPrimary)
                Spacer()
                Button {
                    checker.dismissJustUpdated()
                } label: { Image(systemName: "xmark") }
                    .buttonStyle(.borderless)
                    .accessibilityLabel(Text("Zamknij"))
            }
            .padding(Theme.Spacing.m)
            .background(RoundedRectangle(cornerRadius: 12).fill(Theme.Colors.accent.opacity(0.15)))
        } else if checker.updateAvailable {
            VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: Theme.Spacing.s) {
                Image(systemName: "arrow.down.circle.fill")
                    .foregroundStyle(Theme.accentGradient)
                Text("Dostępna wersja \(checker.latestVersionText)")
                    .font(.callout.weight(.medium))
                    .foregroundStyle(Theme.Colors.textPrimary)
                Spacer()
                InstallButton(checker: checker)
            }
            if case let .failed(message) = checker.installState {
                Text(message).font(.caption).foregroundStyle(.red)
            }
            }
            .padding(Theme.Spacing.m)
            .background(RoundedRectangle(cornerRadius: 12).fill(Theme.Colors.accent.opacity(0.15)))
            .overlay(RoundedRectangle(cornerRadius: 12).strokeBorder(Theme.Colors.accent.opacity(0.4)))
        }
    }
}

/// Sekcja ustawień: automatyczne sprawdzanie i przycisk „Sprawdź teraz”.
struct UpdateSettingsSection: View {
    @Bindable var checker: UpdateChecker

    var body: some View {
        VStack(alignment: .leading, spacing: Theme.Spacing.s) {
            Toggle("Sprawdzaj aktualizacje automatycznie", isOn: $checker.automaticChecks)
            Toggle("Instaluj aktualizacje samodzielnie", isOn: $checker.automaticInstall)
                .disabled(!checker.automaticChecks)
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
                    .disabled(checker.isChecking)
            }
            if case let .failed(message) = checker.installState {
                Text(message).font(.caption).foregroundStyle(.red)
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
                .buttonStyle(.borderedProminent)
                .controlSize(compact ? .small : .regular)
                .help(Text("Pobierze nową wersję, podmieni aplikację i uruchomi ją ponownie"))
        } else {
            Button(compact ? "Pobierz" : "Pobierz \(checker.latestVersionText)") { checker.openReleasePage() }
                .buttonStyle(.borderedProminent)
                .controlSize(compact ? .small : .regular)
        }
    }
}
