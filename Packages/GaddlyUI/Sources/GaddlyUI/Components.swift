import SwiftUI

/// Stałe wyglądu wspólne dla wszystkich aplikacji.
public enum Kit {
    public static let panelRadius: CGFloat = 18
    public static let controlRadius: CGFloat = 9
    public static let success = Color(red: 0.19, green: 0.82, blue: 0.35)
    /// Krawędź „szkła”: jaśniejsza u góry, gasnąca w dół.
    public static let edge = LinearGradient(colors: [.white.opacity(0.14), .white.opacity(0.05)], startPoint: .top, endPoint: .bottom)
    public static let hairline = Color.white.opacity(0.07)
    public static let press = Animation.easeOut(duration: 0.12)
}

public struct Hairline: View {
    public init() {}
    public var body: some View {
        Rectangle().fill(Kit.hairline).frame(height: 1).accessibilityHidden(true)
    }
}

/// Jeden element dla VoiceOver i klawiatury, z zachowaniem całej etykiety.
public struct SettingSwitch: View {
    private let title: LocalizedStringKey
    private let subtitle: LocalizedStringKey?
    private let primary: Color
    private let secondary: Color
    @Binding private var isOn: Bool

    public init(_ title: LocalizedStringKey, subtitle: LocalizedStringKey?,
                isOn: Binding<Bool>, primary: Color, secondary: Color) {
        self.title = title
        self.subtitle = subtitle
        self._isOn = isOn
        self.primary = primary
        self.secondary = secondary
    }

    public var body: some View {
        Toggle(isOn: $isOn) {
            VStack(alignment: .leading, spacing: 2) {
                Text(title).foregroundStyle(primary)
                if let subtitle {
                    Text(subtitle).font(.caption).foregroundStyle(secondary)
                }
            }
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .toggleStyle(.switch)
        .accessibilityLabel(Text(title))
        .accessibilityHint(subtitle.map { Text($0) } ?? Text(verbatim: ""))
    }
}
