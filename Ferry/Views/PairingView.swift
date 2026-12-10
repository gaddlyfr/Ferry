import AppKit
import SwiftUI

/// Okno z kodem parowania — osobne okno, żeby było widać prośbę także przy zamkniętym menu.
@MainActor
enum PairingWindow {
    private static var window: NSWindow?

    static func show(model: FerryModel) {
        if window == nil {
            let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 380, height: 300),
                                  styleMask: [.titled, .closable, .fullSizeContentView], backing: .buffered, defer: false)
            window.titleVisibility = .hidden
            window.titlebarAppearsTransparent = true
            window.isReleasedWhenClosed = false
            window.level = .floating
            window.appearance = NSAppearance(named: .darkAqua)
            window.contentView = NSHostingView(rootView: PairingView().environment(model))
            window.center()
            self.window = window
        }
        NSApp.activate(ignoringOtherApps: true)
        window?.makeKeyAndOrderFront(nil)
    }

    static func close() {
        window?.orderOut(nil)
    }
}

struct PairingView: View {
    @Environment(FerryModel.self) private var model

    var body: some View {
        VStack(spacing: Theme.Spacing.l) {
            if let prompt = model.pairingPrompt {
                Image(systemName: prompt.platform == "windows" ? "desktopcomputer" : "laptopcomputer")
                    .font(.system(size: 34))
                    .foregroundStyle(Theme.accentGradient)
                Text(prompt.incoming ? "\(prompt.name) chce się połączyć" : "Parowanie z: \(prompt.name)")
                    .font(.headline)
                    .foregroundStyle(Theme.Colors.textPrimary)
                    .multilineTextAlignment(.center)
                Text(FerryCrypto.formatCode(prompt.code))
                    .font(.system(size: 40, weight: .bold, design: .monospaced))
                    .foregroundStyle(Theme.accentGradient)
                    .textSelection(.enabled)
                    .accessibilityLabel(Text("Kod \(prompt.code)"))
                Text("Sprawdź, czy na drugim komputerze widać ten sam kod. Inny kod = nie paruj.")
                    .font(.callout)
                    .foregroundStyle(Theme.Colors.textSecondary)
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
                if prompt.waiting {
                    HStack(spacing: Theme.Spacing.s) {
                        ProgressView().controlSize(.small)
                        Text("Czekam na potwierdzenie na drugim komputerze…")
                            .font(.callout)
                            .foregroundStyle(Theme.Colors.textSecondary)
                    }
                } else {
                    HStack(spacing: Theme.Spacing.m) {
                        Button("Odrzuć") { model.answerPairing(false) }
                            .keyboardShortcut(.cancelAction)
                        Button("Kody są takie same — paruj") { model.answerPairing(true) }
                            .keyboardShortcut(.defaultAction)
                            .buttonStyle(.borderedProminent)
                    }
                }
            } else {
                Text("Brak prośby o parowanie.").foregroundStyle(Theme.Colors.textSecondary)
            }
        }
        .padding(Theme.Spacing.xl)
        .frame(width: 380)
        .background(Theme.Colors.background)
        .tint(Theme.Colors.accent)
    }
}
