import AppKit
import SwiftUI

// Wspólny wygląd aplikacji (Sift, Lumen, Period, Flurry, Orbit) — plik IDENTYCZNY we wszystkich,
// zmieniać w jednej aplikacji i kopiować (jak Updates/*). Korzysta tylko z Theme.Colors i Theme.accentGradient.

/// Stałe wyglądu wspólne dla wszystkich aplikacji.
enum Kit {
    static let panelRadius: CGFloat = 18
    static let controlRadius: CGFloat = 9
    static let success = Color(red: 0.19, green: 0.82, blue: 0.35)
    /// Krawędź „szkła”: jaśniejsza u góry, gasnąca w dół.
    static let edge = LinearGradient(colors: [.white.opacity(0.14), .white.opacity(0.05)], startPoint: .top, endPoint: .bottom)
    static let hairline = Color.white.opacity(0.07)
    static let press = Animation.easeOut(duration: 0.12)
}

// MARK: - Tło

/// Czarne tło z delikatną fioletową poświatą u góry (jak zorza na stronie aplikacji).
struct AuroraBackground: View {
    /// Zasięg poświaty w punktach — mniejszy w okienkach z paska menu.
    var radius: CGFloat = 460
    var intensity: Double = 1

    var body: some View {
        Theme.Colors.background
            .overlay(RadialGradient(colors: [Theme.Colors.accent.opacity(0.30 * intensity), .clear],
                                    center: UnitPoint(x: 0.18, y: -0.04), startRadius: 0, endRadius: radius))
            .overlay(RadialGradient(colors: [Theme.Colors.accentLight.opacity(0.12 * intensity), .clear],
                                    center: UnitPoint(x: 0.9, y: -0.08), startRadius: 0, endRadius: radius * 0.75))
            .ignoresSafeArea()
            .accessibilityHidden(true)
    }
}

// MARK: - Panel

/// Panel „ze szkła”: półprzezroczysta powierzchnia, połysk u góry i jasna krawędź.
struct PanelModifier: ViewModifier {
    var padding: CGFloat = 16
    var radius: CGFloat = Kit.panelRadius

    func body(content: Content) -> some View {
        let shape = RoundedRectangle(cornerRadius: radius, style: .continuous)
        content
            .padding(padding)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(
                shape.fill(Theme.Colors.surface.opacity(0.84))
                    .overlay(shape.fill(LinearGradient(colors: [.white.opacity(0.045), .clear], startPoint: .top, endPoint: .center)))
            )
            .overlay(shape.strokeBorder(Kit.edge, lineWidth: 1))
    }
}

extension View {
    func panel(padding: CGFloat = 16, radius: CGFloat = Kit.panelRadius) -> some View {
        modifier(PanelModifier(padding: padding, radius: radius))
    }
}

/// Cienka linia oddzielająca wiersze w panelu.
struct Hairline: View {
    var body: some View {
        Rectangle().fill(Kit.hairline).frame(height: 1).accessibilityHidden(true)
    }
}

// MARK: - Nagłówki

/// Nagłówek aplikacji: prawdziwa ikona, nazwa i podpis, po prawej dowolne elementy.
struct AppHeader<Trailing: View>: View {
    enum Size { case large, compact }

    let title: String
    var subtitle: LocalizedStringKey?
    var size: Size = .large
    @ViewBuilder var trailing: Trailing

    init(_ title: String, subtitle: LocalizedStringKey? = nil, size: Size = .large, @ViewBuilder trailing: () -> Trailing) {
        self.title = title
        self.subtitle = subtitle
        self.size = size
        self.trailing = trailing()
    }

    var body: some View {
        HStack(alignment: .center, spacing: size == .large ? 14 : 10) {
            Image(nsImage: NSApp.applicationIconImage)
                .resizable()
                .interpolation(.high)
                .frame(width: size == .large ? 52 : 30, height: size == .large ? 52 : 30)
                .shadow(color: Theme.Colors.accent.opacity(0.35), radius: size == .large ? 14 : 8)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 1) {
                Text(verbatim: title)
                    .font(.system(size: size == .large ? 26 : 16, weight: .bold))
                    .tracking(size == .large ? -0.4 : -0.1)
                    .foregroundStyle(Theme.Colors.textPrimary)
                    .accessibilityAddTraits(.isHeader)
                if let subtitle {
                    Text(subtitle)
                        .font(size == .large ? .callout : .caption)
                        .foregroundStyle(Theme.Colors.textSecondary)
                        .lineLimit(1)
                }
            }
            Spacer(minLength: 8)
            trailing
        }
    }
}

extension AppHeader where Trailing == EmptyView {
    init(_ title: String, subtitle: LocalizedStringKey? = nil, size: Size = .large) {
        self.init(title, subtitle: subtitle, size: size) { EmptyView() }
    }
}

/// Nagłówek panelu: kafelek z ikoną, tytuł, opcjonalny podpis i elementy po prawej.
struct PanelHeader<Trailing: View>: View {
    let title: LocalizedStringKey
    let symbol: String
    var subtitle: LocalizedStringKey?
    @ViewBuilder var trailing: Trailing

    init(_ title: LocalizedStringKey, symbol: String, subtitle: LocalizedStringKey? = nil, @ViewBuilder trailing: () -> Trailing) {
        self.title = title
        self.symbol = symbol
        self.subtitle = subtitle
        self.trailing = trailing()
    }

    var body: some View {
        HStack(spacing: 10) {
            IconTile(symbol: symbol, size: 28)
            VStack(alignment: .leading, spacing: 1) {
                Text(title)
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(Theme.Colors.textPrimary)
                    .accessibilityAddTraits(.isHeader)
                if let subtitle {
                    Text(subtitle).font(.caption).foregroundStyle(Theme.Colors.textSecondary)
                }
            }
            Spacer(minLength: 8)
            trailing
        }
    }
}

extension PanelHeader where Trailing == EmptyView {
    init(_ title: LocalizedStringKey, symbol: String, subtitle: LocalizedStringKey? = nil) {
        self.init(title, symbol: symbol, subtitle: subtitle) { EmptyView() }
    }
}

/// Kafelek z symbolem w gradiencie akcentu (wyłączony — szary).
struct IconTile: View {
    let symbol: String
    var size: CGFloat = 30
    var isActive = true

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: size * 0.28, style: .continuous)
        Image(systemName: symbol)
            .font(.system(size: size * 0.46, weight: .semibold))
            .foregroundStyle(isActive ? AnyShapeStyle(Theme.accentGradient) : AnyShapeStyle(Theme.Colors.textSecondary))
            .frame(width: size, height: size)
            .background(shape.fill(isActive ? Theme.Colors.accent.opacity(0.15) : Theme.Colors.elevated))
            .overlay(shape.strokeBorder(isActive ? Theme.Colors.accentLight.opacity(0.18) : Kit.hairline, lineWidth: 1))
            .accessibilityHidden(true)
    }
}

// MARK: - Wiersze ustawień

/// Ustawienie jako wiersz: tytuł, krótki podpis pod spodem, przełącznik równo przy prawej krawędzi.
struct ToggleRow: View {
    let title: LocalizedStringKey
    var subtitle: LocalizedStringKey?
    @Binding var isOn: Bool

    init(_ title: LocalizedStringKey, subtitle: LocalizedStringKey? = nil, isOn: Binding<Bool>) {
        self.title = title
        self.subtitle = subtitle
        _isOn = isOn
    }

    var body: some View {
        HStack(alignment: .center, spacing: 12) {
            VStack(alignment: .leading, spacing: 2) {
                Text(title).foregroundStyle(Theme.Colors.textPrimary)
                if let subtitle {
                    Text(subtitle)
                        .font(.caption)
                        .foregroundStyle(Theme.Colors.textSecondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            Spacer(minLength: 12)
            Toggle(isOn: $isOn) { Text(title) }
                .labelsHidden()
                .toggleStyle(.switch)
                .controlSize(.small)
        }
        .contentShape(Rectangle())
    }
}

/// Wiersz z etykietą po lewej i dowolną kontrolką po prawej.
struct ControlRow<Control: View>: View {
    let title: LocalizedStringKey
    var subtitle: LocalizedStringKey?
    @ViewBuilder var control: Control

    init(_ title: LocalizedStringKey, subtitle: LocalizedStringKey? = nil, @ViewBuilder control: () -> Control) {
        self.title = title
        self.subtitle = subtitle
        self.control = control()
    }

    var body: some View {
        HStack(alignment: .center, spacing: 12) {
            VStack(alignment: .leading, spacing: 2) {
                Text(title).foregroundStyle(Theme.Colors.textPrimary)
                if let subtitle {
                    Text(subtitle)
                        .font(.caption)
                        .foregroundStyle(Theme.Colors.textSecondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            Spacer(minLength: 12)
            control
        }
    }
}

// MARK: - Plakietka stanu

/// Mała plakietka z kropką: „Działa”, „Aktualna”, „Nowa wersja”…
struct StatusPill: View {
    enum Tone { case neutral, accent, success, warning }

    let text: Text
    var tone: Tone = .neutral

    init(_ key: LocalizedStringKey, tone: Tone = .neutral) {
        text = Text(key)
        self.tone = tone
    }

    init(verbatim: String, tone: Tone = .neutral) {
        text = Text(verbatim: verbatim)
        self.tone = tone
    }

    private var color: Color {
        switch tone {
        case .neutral: Theme.Colors.textSecondary
        case .accent: Theme.Colors.accentLight
        case .success: Kit.success
        case .warning: Theme.Colors.warning
        }
    }

    var body: some View {
        HStack(spacing: 5) {
            Circle().fill(color).frame(width: 6, height: 6)
            text.font(.caption.weight(.medium)).monospacedDigit()
        }
        .foregroundStyle(tone == .neutral ? Theme.Colors.textSecondary : color)
        .padding(.horizontal, 8)
        .padding(.vertical, 3)
        .background(Capsule().fill(color.opacity(tone == .neutral ? 0.10 : 0.14)))
        .fixedSize()
    }
}

// MARK: - Przyciski

/// Główny przycisk: gradient akcentu, połysk u góry i lekka poświata.
struct GlowButtonStyle: ButtonStyle {
    var fullWidth = false
    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.controlSize) private var controlSize

    func makeBody(configuration: Configuration) -> some View {
        let shape = RoundedRectangle(cornerRadius: Kit.controlRadius, style: .continuous)
        let small = controlSize == .small || controlSize == .mini
        configuration.label
            .font((small ? Font.caption : .callout).weight(.semibold))
            .foregroundStyle(.white)
            .padding(.horizontal, small ? 10 : 14)
            .padding(.vertical, small ? 4 : 7)
            .frame(maxWidth: fullWidth ? .infinity : nil)
            .background(shape.fill(Theme.accentGradient))
            .overlay(shape.strokeBorder(LinearGradient(colors: [.white.opacity(0.35), .white.opacity(0.04)], startPoint: .top, endPoint: .bottom), lineWidth: 1))
            .shadow(color: Theme.Colors.accent.opacity(isEnabled ? 0.45 : 0), radius: configuration.isPressed ? 4 : 9, y: 2)
            .brightness(configuration.isPressed ? -0.08 : 0)
            .scaleEffect(configuration.isPressed ? 0.98 : 1)
            .opacity(isEnabled ? 1 : 0.4)
            .animation(Kit.press, value: configuration.isPressed)
            .contentShape(shape)
    }
}

/// Drugorzędny przycisk: przydymione szkło z cienką krawędzią.
struct SubtleButtonStyle: ButtonStyle {
    var tint: Color = Theme.Colors.textPrimary
    var fullWidth = false

    func makeBody(configuration: Configuration) -> some View {
        SubtleButton(configuration: configuration, tint: tint, fullWidth: fullWidth)
    }

    private struct SubtleButton: View {
        let configuration: ButtonStyleConfiguration
        let tint: Color
        let fullWidth: Bool
        @Environment(\.isEnabled) private var isEnabled
        @Environment(\.controlSize) private var controlSize
        @State private var hovering = false

        var body: some View {
            let shape = RoundedRectangle(cornerRadius: Kit.controlRadius, style: .continuous)
            let small = controlSize == .small || controlSize == .mini
            configuration.label
                .font((small ? Font.caption : .callout).weight(.medium))
                .foregroundStyle(tint)
                .padding(.horizontal, small ? 10 : 13)
                .padding(.vertical, small ? 4 : 7)
                .frame(maxWidth: fullWidth ? .infinity : nil)
                .background(shape.fill(Color.white.opacity(configuration.isPressed ? 0.12 : hovering ? 0.09 : 0.06)))
                .overlay(shape.strokeBorder(Color.white.opacity(hovering ? 0.14 : 0.08), lineWidth: 1))
                .opacity(isEnabled ? 1 : 0.4)
                .animation(Kit.press, value: hovering)
                .contentShape(shape)
                .onHover { hovering = $0 && isEnabled }
        }
    }
}

/// Okrągły przycisk z samą ikoną (ustawienia, zakończ, odśwież).
struct CircleIconButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        CircleIconButton(configuration: configuration)
    }

    private struct CircleIconButton: View {
        let configuration: ButtonStyleConfiguration
        @Environment(\.isEnabled) private var isEnabled
        @State private var hovering = false

        var body: some View {
            configuration.label
                .font(.system(size: 13, weight: .medium))
                .foregroundStyle(hovering ? Theme.Colors.textPrimary : Theme.Colors.textSecondary)
                .frame(width: 28, height: 28)
                .background(Circle().fill(Color.white.opacity(configuration.isPressed ? 0.14 : hovering ? 0.08 : 0)))
                .opacity(isEnabled ? 1 : 0.4)
                .animation(Kit.press, value: hovering)
                .contentShape(Circle())
                .onHover { hovering = $0 && isEnabled }
        }
    }
}

extension ButtonStyle where Self == GlowButtonStyle {
    static var glow: GlowButtonStyle { GlowButtonStyle() }
    static var glowWide: GlowButtonStyle { GlowButtonStyle(fullWidth: true) }
}

extension ButtonStyle where Self == SubtleButtonStyle {
    static var subtle: SubtleButtonStyle { SubtleButtonStyle() }
    static var subtleWide: SubtleButtonStyle { SubtleButtonStyle(fullWidth: true) }
    static var subtleDestructive: SubtleButtonStyle { SubtleButtonStyle(tint: Theme.Colors.error) }
}

extension ButtonStyle where Self == CircleIconButtonStyle {
    static var circleIcon: CircleIconButtonStyle { CircleIconButtonStyle() }
}

// MARK: - Przełącznik segmentowy

/// Przełącznik segmentowy z przesuwającym się podświetleniem.
struct PillPicker<Value: Hashable>: View {
    @Binding var selection: Value
    let options: [(value: Value, title: Text)]
    var fullWidth = true
    @Namespace private var namespace
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    init(selection: Binding<Value>, options: [(value: Value, title: Text)], fullWidth: Bool = true) {
        _selection = selection
        self.options = options
        self.fullWidth = fullWidth
    }

    var body: some View {
        HStack(spacing: 2) {
            ForEach(Array(options.enumerated()), id: \.offset) { _, option in
                let selected = option.value == selection
                Button {
                    withAnimation(reduceMotion ? nil : Theme.spring) { selection = option.value }
                } label: {
                    option.title
                        .font(.caption.weight(selected ? .semibold : .medium))
                        .foregroundStyle(selected ? Theme.Colors.textPrimary : Theme.Colors.textSecondary)
                        .lineLimit(1)
                        .padding(.horizontal, 10)
                        .padding(.vertical, 5)
                        .frame(maxWidth: fullWidth ? .infinity : nil)
                        .background {
                            if selected {
                                RoundedRectangle(cornerRadius: 7, style: .continuous)
                                    .fill(Theme.Colors.accent.opacity(0.28))
                                    .overlay(RoundedRectangle(cornerRadius: 7, style: .continuous)
                                        .strokeBorder(Theme.Colors.accentLight.opacity(0.35), lineWidth: 1))
                                    .matchedGeometryEffect(id: "selection", in: namespace)
                            }
                        }
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityAddTraits(selected ? .isSelected : [])
            }
        }
        .padding(3)
        .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(Color.white.opacity(0.05)))
        .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).strokeBorder(Kit.hairline, lineWidth: 1))
    }
}

// MARK: - Przełącznik jako wiersz

/// Styl dla zwykłych `Toggle("…", isOn:)`: etykieta po lewej, przełącznik równo przy prawej krawędzi.
/// Ustawiany raz na całym widoku (`.toggleStyle(.switchRow)`) — zamienia pola wyboru na przełączniki.
struct SwitchRowToggleStyle: ToggleStyle {
    func makeBody(configuration: Configuration) -> some View {
        HStack(alignment: .center, spacing: 12) {
            configuration.label
                .foregroundStyle(Theme.Colors.textPrimary)
                .frame(maxWidth: .infinity, alignment: .leading)
            Toggle(isOn: configuration.$isOn) { configuration.label }
                .labelsHidden()
                .toggleStyle(.switch)
                .controlSize(.small)
        }
    }
}

extension ToggleStyle where Self == SwitchRowToggleStyle {
    static var switchRow: SwitchRowToggleStyle { SwitchRowToggleStyle() }
}
