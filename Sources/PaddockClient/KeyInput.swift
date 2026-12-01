/// One key press for a VM's virtual keyboard: a hardware key code on a US ANSI keyboard, with the
/// modifier keys held while it is pressed. The guest turns key codes into characters with its own
/// keyboard layout, so text comes out as typed only when the guest uses a US layout. Key codes are
/// macOS's virtual key codes, Carbon's kVK_ constants, written as numbers so this builds off the
/// Mac; KeyInputTests checks them against Carbon's.
public struct KeyStroke: Equatable, Sendable {
    public enum Modifier: String, CaseIterable, Sendable {
        case shift, control, option, command
    }

    public var keyCode: UInt16
    public var modifiers: Set<Modifier>

    public init(_ keyCode: Int, _ modifiers: Set<Modifier> = []) {
        self.keyCode = UInt16(keyCode)
        self.modifiers = modifiers
    }
}

public enum KeyInput {
    /// The key strokes that type `text`. Throws for a character a US keyboard can't type, such as
    /// "é" or an emoji.
    public static func strokes(typing text: String) throws -> [KeyStroke] {
        try text.map { character in
            guard let stroke = characters[character] else {
                throw PaddockError("can't type \(character.debugDescription): only characters on a US keyboard can be typed")
            }
            return stroke
        }
    }

    /// The key stroke a combination names: modifiers and one key joined by "+", such as "cmd+s",
    /// "cmd+shift+z" or "return". Modifiers are cmd, ctrl, opt and shift (or command, control,
    /// option and alt); the key is a character a US keyboard types, `plus` for "+", which separates
    /// the parts, or a name from `namedKeys`.
    public static func stroke(_ combination: String) throws -> KeyStroke {
        let parts = combination.lowercased().split(separator: "+", omittingEmptySubsequences: false).map(String.init)
        guard let keyName = parts.last, !keyName.isEmpty, parts.dropLast().allSatisfy({ !$0.isEmpty }) else {
            throw PaddockError("\(combination.debugDescription) isn't a key combination, such as cmd+s or return")
        }
        var modifiers: Set<KeyStroke.Modifier> = []
        for name in parts.dropLast() {
            guard let modifier = modifierNames[name] else {
                throw PaddockError("\(name.debugDescription) in \(combination.debugDescription) isn't a modifier: use cmd, ctrl, opt or shift")
            }
            modifiers.insert(modifier)
        }
        if let code = namedKeys[keyName] {
            return KeyStroke(code, modifiers)
        }
        let character = keyName == "plus" ? "+" : keyName
        guard character.count == 1, let typed = characters[Character(character)] else {
            throw PaddockError("\(keyName.debugDescription) in \(combination.debugDescription) isn't a key")
        }
        return KeyStroke(Int(typed.keyCode), modifiers.union(typed.modifiers))
    }

    static let modifierNames: [String: KeyStroke.Modifier] = [
        "cmd": .command, "command": .command, "ctrl": .control, "control": .control,
        "opt": .option, "option": .option, "alt": .option, "shift": .shift,
    ]

    /// The modifier a Mac's modifier key holds, left or right: what a view's key events say
    /// when a modifier goes down or up. Nil for any other key.
    public static func modifier(forKeyCode code: Int) -> KeyStroke.Modifier? {
        switch code {
        case 0x38, 0x3C: .shift  // left and right
        case 0x3B, 0x3E: .control
        case 0x3A, 0x3D: .option
        case 0x37, 0x36: .command
        default: nil
        }
    }

    /// Keys that type no character, by name.
    public static let namedKeys: [String: Int] = [
        "return": 0x24, "enter": 0x24, "tab": 0x30, "space": 0x31,
        "delete": 0x33, "backspace": 0x33, "forwarddelete": 0x75,
        "escape": 0x35, "esc": 0x35,
        "left": 0x7B, "right": 0x7C, "up": 0x7E, "down": 0x7D,
        "home": 0x73, "end": 0x77, "pageup": 0x74, "pagedown": 0x79,
        "f1": 0x7A, "f2": 0x78, "f3": 0x63, "f4": 0x76, "f5": 0x60, "f6": 0x61,
        "f7": 0x62, "f8": 0x64, "f9": 0x65, "f10": 0x6D, "f11": 0x67, "f12": 0x6F,
    ]

    /// Every character a US ANSI keyboard types, with the key and whether Shift is held.
    static let characters: [Character: KeyStroke] = {
        var table: [Character: KeyStroke] = [:]
        let letters: [(Character, Int)] = [
            ("a", 0x00), ("b", 0x0B), ("c", 0x08), ("d", 0x02), ("e", 0x0E),
            ("f", 0x03), ("g", 0x05), ("h", 0x04), ("i", 0x22), ("j", 0x26),
            ("k", 0x28), ("l", 0x25), ("m", 0x2E), ("n", 0x2D), ("o", 0x1F),
            ("p", 0x23), ("q", 0x0C), ("r", 0x0F), ("s", 0x01), ("t", 0x11),
            ("u", 0x20), ("v", 0x09), ("w", 0x0D), ("x", 0x07), ("y", 0x10),
            ("z", 0x06),
        ]
        for (letter, code) in letters {
            table[letter] = KeyStroke(code)
            table[Character(letter.uppercased())] = KeyStroke(code, [.shift])
        }
        // Each key with its character, then the character Shift gives it.
        let keys: [(Int, Character, Character)] = [
            (0x12, "1", "!"), (0x13, "2", "@"), (0x14, "3", "#"), (0x15, "4", "$"),
            (0x17, "5", "%"), (0x16, "6", "^"), (0x1A, "7", "&"), (0x1C, "8", "*"),
            (0x19, "9", "("), (0x1D, "0", ")"), (0x1B, "-", "_"), (0x18, "=", "+"),
            (0x21, "[", "{"), (0x1E, "]", "}"), (0x2A, "\\", "|"),
            (0x29, ";", ":"), (0x27, "'", "\""), (0x2B, ",", "<"),
            (0x2F, ".", ">"), (0x2C, "/", "?"), (0x32, "`", "~"),
        ]
        for (code, plain, shifted) in keys {
            table[plain] = KeyStroke(code)
            table[shifted] = KeyStroke(code, [.shift])
        }
        table[" "] = KeyStroke(0x31)
        table["\t"] = KeyStroke(0x30)
        table["\n"] = KeyStroke(0x24)
        return table
    }()
}
