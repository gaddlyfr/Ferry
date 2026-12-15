import SwiftUI
import GaddlyUI

/// Paleta i odstępy interfejsu (czarny motyw, akcent fioletowy).
enum Theme {
    enum Colors {
        static var palette: AppAccent { AccentStore.shared.accent(for: "com.local.ferry") }
        static var onAccent: Color { palette.ink }
        static let background = Color(hex: 0x000000)
        static let surface = Color(hex: 0x0E0E10)
        static let elevated = Color(hex: 0x16161A)
        static let border = Color(hex: 0x232328)
        static let textPrimary = Color(hex: 0xF5F5F7)
        static let textSecondary = Color(hex: 0x8E8E93)
        static var accentLight: Color { palette.light }
        static var accent: Color { palette.base }
        static var accentDeep: Color { palette.deep }
        static let warning = Color(hex: 0xFFD60A)
        static let error = Color(hex: 0xFF453A)
    }

    static var accentGradient: LinearGradient {
        LinearGradient(
            colors: [Colors.palette.gradientStart, Colors.accentDeep],
            startPoint: .topLeading,
            endPoint: .bottomTrailing
        )
    }

    enum Spacing {
        static let xs: CGFloat = 4
        static let s: CGFloat = 8
        static let m: CGFloat = 12
        static let l: CGFloat = 16
        static let xl: CGFloat = 24
    }

    static let cardRadius: CGFloat = 16
    static let spring = Animation.spring(response: 0.4, dampingFraction: 0.82)
}

extension Color {
    init(hex: UInt32, opacity: Double = 1) {
        self.init(
            .sRGB,
            red: Double((hex >> 16) & 0xFF) / 255,
            green: Double((hex >> 8) & 0xFF) / 255,
            blue: Double(hex & 0xFF) / 255,
            opacity: opacity
        )
    }
}

/// Karta = panel „ze szkła” z DesignKit (wspólny wygląd aplikacji).
struct CardModifier: ViewModifier {
    func body(content: Content) -> some View {
        content.panel(padding: Theme.Spacing.l)
    }
}

extension View {
    func card() -> some View { modifier(CardModifier()) }
}

/// Przełącznik jak w Ustawieniach systemowych: opis po lewej, przełącznik równo przy prawej krawędzi (systemowy `.switch`
/// stawiał go tuż za tekstem — w każdym wierszu w innym miejscu).
struct TrailingSwitchToggleStyle: ToggleStyle {
    func makeBody(configuration: Configuration) -> some View {
        HStack(alignment: .center, spacing: Theme.Spacing.m) {
            configuration.label
                .frame(maxWidth: .infinity, alignment: .leading)
                .fixedSize(horizontal: false, vertical: true)
            Toggle(isOn: configuration.$isOn) { configuration.label }
                .toggleStyle(.switch)
                .controlSize(.small)
                .labelsHidden()
        }
    }
}

extension ToggleStyle where Self == TrailingSwitchToggleStyle {
    static var trailingSwitch: TrailingSwitchToggleStyle { TrailingSwitchToggleStyle() }
}

/// Przycisk-odnośnik w kolorze Ferry (systemowy `.link` jest zawsze niebieski i odstawał od fioletu reszty okna).
struct AccentLinkButtonStyle: ButtonStyle {
    @State private var hovering = false

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .foregroundStyle(configuration.isPressed ? Theme.Colors.accentDeep : hovering ? Theme.Colors.accentLight : Theme.Colors.accent)
            .underline(hovering)
            .contentShape(Rectangle())
            .onHover { hovering = $0 }
    }
}

extension ButtonStyle where Self == AccentLinkButtonStyle {
    static var accentLink: AccentLinkButtonStyle { AccentLinkButtonStyle() }
}

/// Pusty stan strony: ikona, tytuł i jedno zdanie wyjaśnienia, wyśrodkowane w karcie.
struct EmptyStateCard: View {
    let symbol: String
    let title: LocalizedStringKey
    let subtitle: LocalizedStringKey

    var body: some View {
        VStack(spacing: Theme.Spacing.s) {
            IconTile(symbol: symbol, size: 44)
            Text(title).font(.callout.weight(.semibold)).foregroundStyle(Theme.Colors.textPrimary)
            Text(subtitle).font(.caption).foregroundStyle(Theme.Colors.textSecondary).multilineTextAlignment(.center)
        }
        .padding(.vertical, Theme.Spacing.l)
        .frame(maxWidth: .infinity)
        .card()
    }
}

/// Opis przełącznika: tytuł i drobny dopisek pod spodem (zamiast długich nawiasów w jednej linii).
struct ToggleLabel: View {
    let title: LocalizedStringKey
    let detail: LocalizedStringKey

    var body: some View {
        VStack(alignment: .leading, spacing: 1) {
            Text(title)
            Text(detail).font(.caption).foregroundStyle(Theme.Colors.textSecondary)
        }
    }
}
