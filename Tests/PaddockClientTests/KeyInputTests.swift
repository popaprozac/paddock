#if canImport(Carbon)
import Carbon.HIToolbox
import Testing
@testable import PaddockClient

/// On a Mac only: the tests name key codes as Carbon does, which KeyInput writes as numbers.
@Suite struct KeyInputTests {
    @Test func typesLettersDigitsAndSymbolsWithShiftWhereNeeded() throws {
        let strokes = try KeyInput.strokes(typing: "Hi, 2!\n")
        #expect(strokes == [
            KeyStroke(kVK_ANSI_H, [.shift]), KeyStroke(kVK_ANSI_I), KeyStroke(kVK_ANSI_Comma), KeyStroke(kVK_Space),
            KeyStroke(kVK_ANSI_2), KeyStroke(kVK_ANSI_1, [.shift]), KeyStroke(kVK_Return),
        ])
    }

    @Test func coversEveryPrintableASCIICharacter() throws {
        let printable = String((32...126).map { Character(UnicodeScalar(UInt8($0))) })
        #expect(try KeyInput.strokes(typing: printable).count == printable.count)
    }

    @Test func refusesCharactersAUSKeyboardCantType() {
        for text in ["é", "日本", "👋"] {
            #expect(throws: PaddockError.self) { try KeyInput.strokes(typing: text) }
        }
    }

    @Test func readsCombinations() throws {
        #expect(try KeyInput.stroke("cmd+s") == KeyStroke(kVK_ANSI_S, [.command]))
        #expect(try KeyInput.stroke("Cmd+Shift+Z") == KeyStroke(kVK_ANSI_Z, [.command, .shift]))
        #expect(try KeyInput.stroke("ctrl+opt+delete") == KeyStroke(kVK_Delete, [.control, .option]))
        #expect(try KeyInput.stroke("return") == KeyStroke(kVK_Return))
        #expect(try KeyInput.stroke("cmd+?") == KeyStroke(kVK_ANSI_Slash, [.command, .shift]))
        #expect(try KeyInput.stroke("cmd+plus") == KeyStroke(kVK_ANSI_Equal, [.command, .shift]))
    }

    @Test func refusesWhatIsNotACombination() {
        for combination in ["", "cmd+", "+s", "hyper+s", "cmd+notakey", "cmd++s"] {
            #expect(throws: PaddockError.self) { try KeyInput.stroke(combination) }
        }
    }

    @Test func modifierKeysOnEitherSideHoldTheirModifier() {
        #expect(KeyInput.modifier(forKeyCode: kVK_Command) == .command && KeyInput.modifier(forKeyCode: kVK_RightCommand) == .command)
        #expect(KeyInput.modifier(forKeyCode: kVK_RightShift) == .shift && KeyInput.modifier(forKeyCode: kVK_Option) == .option)
        #expect(KeyInput.modifier(forKeyCode: kVK_RightControl) == .control)
        #expect(KeyInput.modifier(forKeyCode: kVK_ANSI_A) == nil)
    }

    /// Every key code KeyInput has, as Carbon names it.
    @Test func keyCodesAreCarbons() {
        #expect(KeyInput.namedKeys == [
            "return": kVK_Return, "enter": kVK_Return, "tab": kVK_Tab, "space": kVK_Space,
            "delete": kVK_Delete, "backspace": kVK_Delete, "forwarddelete": kVK_ForwardDelete,
            "escape": kVK_Escape, "esc": kVK_Escape,
            "left": kVK_LeftArrow, "right": kVK_RightArrow, "up": kVK_UpArrow, "down": kVK_DownArrow,
            "home": kVK_Home, "end": kVK_End, "pageup": kVK_PageUp, "pagedown": kVK_PageDown,
            "f1": kVK_F1, "f2": kVK_F2, "f3": kVK_F3, "f4": kVK_F4, "f5": kVK_F5, "f6": kVK_F6,
            "f7": kVK_F7, "f8": kVK_F8, "f9": kVK_F9, "f10": kVK_F10, "f11": kVK_F11, "f12": kVK_F12,
        ])
        var characters: [Character: KeyStroke] = [:]
        let letters: [(Character, Int)] = [
            ("a", kVK_ANSI_A), ("b", kVK_ANSI_B), ("c", kVK_ANSI_C), ("d", kVK_ANSI_D), ("e", kVK_ANSI_E),
            ("f", kVK_ANSI_F), ("g", kVK_ANSI_G), ("h", kVK_ANSI_H), ("i", kVK_ANSI_I), ("j", kVK_ANSI_J),
            ("k", kVK_ANSI_K), ("l", kVK_ANSI_L), ("m", kVK_ANSI_M), ("n", kVK_ANSI_N), ("o", kVK_ANSI_O),
            ("p", kVK_ANSI_P), ("q", kVK_ANSI_Q), ("r", kVK_ANSI_R), ("s", kVK_ANSI_S), ("t", kVK_ANSI_T),
            ("u", kVK_ANSI_U), ("v", kVK_ANSI_V), ("w", kVK_ANSI_W), ("x", kVK_ANSI_X), ("y", kVK_ANSI_Y),
            ("z", kVK_ANSI_Z),
        ]
        for (letter, code) in letters {
            characters[letter] = KeyStroke(code)
            characters[Character(letter.uppercased())] = KeyStroke(code, [.shift])
        }
        let keys: [(Int, Character, Character)] = [
            (kVK_ANSI_1, "1", "!"), (kVK_ANSI_2, "2", "@"), (kVK_ANSI_3, "3", "#"), (kVK_ANSI_4, "4", "$"),
            (kVK_ANSI_5, "5", "%"), (kVK_ANSI_6, "6", "^"), (kVK_ANSI_7, "7", "&"), (kVK_ANSI_8, "8", "*"),
            (kVK_ANSI_9, "9", "("), (kVK_ANSI_0, "0", ")"), (kVK_ANSI_Minus, "-", "_"), (kVK_ANSI_Equal, "=", "+"),
            (kVK_ANSI_LeftBracket, "[", "{"), (kVK_ANSI_RightBracket, "]", "}"), (kVK_ANSI_Backslash, "\\", "|"),
            (kVK_ANSI_Semicolon, ";", ":"), (kVK_ANSI_Quote, "'", "\""), (kVK_ANSI_Comma, ",", "<"),
            (kVK_ANSI_Period, ".", ">"), (kVK_ANSI_Slash, "/", "?"), (kVK_ANSI_Grave, "`", "~"),
        ]
        for (code, plain, shifted) in keys {
            characters[plain] = KeyStroke(code)
            characters[shifted] = KeyStroke(code, [.shift])
        }
        characters[" "] = KeyStroke(kVK_Space)
        characters["\t"] = KeyStroke(kVK_Tab)
        characters["\n"] = KeyStroke(kVK_Return)
        #expect(KeyInput.characters == characters)
        let modifiers: [(Int, KeyStroke.Modifier)] = [
            (kVK_Shift, .shift), (kVK_RightShift, .shift), (kVK_Control, .control), (kVK_RightControl, .control),
            (kVK_Option, .option), (kVK_RightOption, .option), (kVK_Command, .command), (kVK_RightCommand, .command),
        ]
        for (code, modifier) in modifiers {
            #expect(KeyInput.modifier(forKeyCode: code) == modifier)
        }
    }
}
#endif
