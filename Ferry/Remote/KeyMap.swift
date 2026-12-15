import Carbon.HIToolbox

/// Kody klawiszy W3C (`KeyboardEvent.code`) ↔ kody wirtualne macOS (kVK). Lista kodów: testvectors/v1.json → keyCodes.
enum KeyMap {
    static let macByCode: [String: Int] = [
        "KeyA": kVK_ANSI_A, "KeyB": kVK_ANSI_B, "KeyC": kVK_ANSI_C, "KeyD": kVK_ANSI_D, "KeyE": kVK_ANSI_E, "KeyF": kVK_ANSI_F,
        "KeyG": kVK_ANSI_G, "KeyH": kVK_ANSI_H, "KeyI": kVK_ANSI_I, "KeyJ": kVK_ANSI_J, "KeyK": kVK_ANSI_K, "KeyL": kVK_ANSI_L,
        "KeyM": kVK_ANSI_M, "KeyN": kVK_ANSI_N, "KeyO": kVK_ANSI_O, "KeyP": kVK_ANSI_P, "KeyQ": kVK_ANSI_Q, "KeyR": kVK_ANSI_R,
        "KeyS": kVK_ANSI_S, "KeyT": kVK_ANSI_T, "KeyU": kVK_ANSI_U, "KeyV": kVK_ANSI_V, "KeyW": kVK_ANSI_W, "KeyX": kVK_ANSI_X,
        "KeyY": kVK_ANSI_Y, "KeyZ": kVK_ANSI_Z,
        "Digit0": kVK_ANSI_0, "Digit1": kVK_ANSI_1, "Digit2": kVK_ANSI_2, "Digit3": kVK_ANSI_3, "Digit4": kVK_ANSI_4,
        "Digit5": kVK_ANSI_5, "Digit6": kVK_ANSI_6, "Digit7": kVK_ANSI_7, "Digit8": kVK_ANSI_8, "Digit9": kVK_ANSI_9,
        "F1": kVK_F1, "F2": kVK_F2, "F3": kVK_F3, "F4": kVK_F4, "F5": kVK_F5, "F6": kVK_F6,
        "F7": kVK_F7, "F8": kVK_F8, "F9": kVK_F9, "F10": kVK_F10, "F11": kVK_F11, "F12": kVK_F12,
        "Enter": kVK_Return, "Escape": kVK_Escape, "Backspace": kVK_Delete, "Tab": kVK_Tab, "Space": kVK_Space,
        "Minus": kVK_ANSI_Minus, "Equal": kVK_ANSI_Equal, "BracketLeft": kVK_ANSI_LeftBracket, "BracketRight": kVK_ANSI_RightBracket,
        "Backslash": kVK_ANSI_Backslash, "Semicolon": kVK_ANSI_Semicolon, "Quote": kVK_ANSI_Quote, "Backquote": kVK_ANSI_Grave,
        "Comma": kVK_ANSI_Comma, "Period": kVK_ANSI_Period, "Slash": kVK_ANSI_Slash, "CapsLock": kVK_CapsLock,
        "ShiftLeft": kVK_Shift, "ShiftRight": kVK_RightShift, "ControlLeft": kVK_Control, "ControlRight": kVK_RightControl,
        "AltLeft": kVK_Option, "AltRight": kVK_RightOption, "MetaLeft": kVK_Command, "MetaRight": kVK_RightCommand,
        "ArrowUp": kVK_UpArrow, "ArrowDown": kVK_DownArrow, "ArrowLeft": kVK_LeftArrow, "ArrowRight": kVK_RightArrow,
        "Home": kVK_Home, "End": kVK_End, "PageUp": kVK_PageUp, "PageDown": kVK_PageDown, "Delete": kVK_ForwardDelete,
        "IntlBackslash": kVK_ISO_Section,
        "Numpad0": kVK_ANSI_Keypad0, "Numpad1": kVK_ANSI_Keypad1, "Numpad2": kVK_ANSI_Keypad2, "Numpad3": kVK_ANSI_Keypad3,
        "Numpad4": kVK_ANSI_Keypad4, "Numpad5": kVK_ANSI_Keypad5, "Numpad6": kVK_ANSI_Keypad6, "Numpad7": kVK_ANSI_Keypad7,
        "Numpad8": kVK_ANSI_Keypad8, "Numpad9": kVK_ANSI_Keypad9, "NumpadDecimal": kVK_ANSI_KeypadDecimal,
        "NumpadEnter": kVK_ANSI_KeypadEnter, "NumpadAdd": kVK_ANSI_KeypadPlus, "NumpadSubtract": kVK_ANSI_KeypadMinus,
        "NumpadMultiply": kVK_ANSI_KeypadMultiply, "NumpadDivide": kVK_ANSI_KeypadDivide,
        // Od 2.3 (poza wspólną listą testvectors — Windows 2.0 ich nie zna i po prostu pomija).
        "F13": kVK_F13, "F14": kVK_F14, "F15": kVK_F15, "F16": kVK_F16, "F17": kVK_F17, "F18": kVK_F18, "F19": kVK_F19, "F20": kVK_F20,
        "Insert": kVK_Help, "NumLock": kVK_ANSI_KeypadClear, "NumpadEqual": kVK_ANSI_KeypadEquals, "ContextMenu": kVK_ContextualMenu,
        "IntlYen": kVK_JIS_Yen, "IntlRo": kVK_JIS_Underscore, "Lang1": kVK_JIS_Kana, "Lang2": kVK_JIS_Eisu,
    ]

    /// Klawisze z drugiego komputera bez odpowiednika na Macu — tam, gdzie leżą na klawiaturach Apple z blokiem
    /// rozszerzonym (Print Screen = F13, Scroll Lock = F14, Pause = F15). Tylko w tę stronę (F13 z Maca to nadal F13).
    static let incomingOnly: [String: Int] = ["PrintScreen": kVK_F13, "ScrollLock": kVK_F14, "Pause": kVK_F15]

    /// Kod wirtualny macOS dla klawisza od drugiego komputera.
    static func macKey(for code: String) -> Int? { macByCode[code] ?? incomingOnly[code] }

    /// Klawisze multimedialne (W3C) ↔ NX_KEYTYPE_* — macOS wysyła je jako zdarzenia systemowe (NX_SYSDEFINED), nie klawisze.
    static let mediaByCode: [String: Int] = ["AudioVolumeUp": 0, "AudioVolumeDown": 1, "AudioVolumeMute": 7, "MediaPlayPause": 16,
                                             "MediaTrackNext": 17, "MediaTrackPrevious": 18]
    static let codeByMedia: [Int: String] = Dictionary(uniqueKeysWithValues: mediaByCode.map { ($0.value, $0.key) })

    static let codeByMac: [Int: String] = Dictionary(macByCode.map { ($0.value, $0.key) }, uniquingKeysWith: { a, _ in a })

    static let modifierCodes: Set<String> = ["ShiftLeft", "ShiftRight", "ControlLeft", "ControlRight", "AltLeft", "AltRight",
                                             "MetaLeft", "MetaRight", "CapsLock"]

    /// Ctrl ↔ ⌘ (z Windowsa Ctrl+C ma na Macu działać jak ⌘C i odwrotnie).
    static func swapped(_ code: String) -> String {
        switch code {
        case "ControlLeft": "MetaLeft"
        case "ControlRight": "MetaRight"
        case "MetaLeft": "ControlLeft"
        case "MetaRight": "ControlRight"
        default: code
        }
    }
}
