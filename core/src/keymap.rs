//! Turning a tablet's input into the key codes gliff carries.
//!
//! The protocol has no text message: it sends Linux key codes, and an XKB
//! keymap that says what they mean. So text is typed with a US keymap that
//! has [`SLOTS`] spare keys, and a character the US layout lacks is put on one
//! of them right before it is pressed. Servers that ignore the keymap
//! (gliff-osx, gliff-win) only get what a US keyboard has.

/// XKB codes of the spare keys. Desktops bind shortcuts to what a code means
/// in their own keymap, whatever ours says, so codes for brightness, sound,
/// the touchpad and the like are left alone: those characters would never
/// arrive, and the shortcut would run.
#[rustfmt::skip]
const SLOTS: [u32; 30] = [
    191, 192, 193, 194, 195, 196, 197, 202, 230, 231, 234,
    239, 240, 241, 242, 243, 244, 245, 246, 247, 248, 249, 250, 251, 252, 253,
    183, 184, 219, 222,
];

/// XKB codes are the kernel's plus eight.
const XKB_OFFSET: u32 = 8;

pub const KEY_LEFTSHIFT: u32 = 42;
pub const KEY_RIGHTSHIFT: u32 = 54;
const KEY_ENTER: u32 = 28;
const KEY_TAB: u32 = 15;
const KEY_SPACE: u32 = 57;

/// What to do to type one character.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct Stroke {
    pub keycode: u32,
    pub shift: bool,
}

/// The characters now on the spare keys, least recently typed first.
#[derive(Debug, Default)]
pub struct TextKeys {
    slots: Vec<(char, usize)>,
}

impl TextKeys {
    /// The key for `c`, and whether the keymap changed and has to be sent
    /// first. `None` for a control character with no key.
    pub fn stroke(&mut self, c: char) -> Option<(Stroke, bool)> {
        if let Some(stroke) = us_stroke(c) {
            return Some((stroke, false));
        }
        if c.is_control() {
            return None;
        }
        let known = self.slots.iter().position(|&(held, _)| held == c);
        let slot = match known {
            Some(i) => self.slots.remove(i).1,
            None if self.slots.len() < SLOTS.len() => self.slots.len(),
            None => self.slots.remove(0).1,
        };
        self.slots.push((c, slot));
        let stroke = Stroke {
            keycode: SLOTS[slot] - XKB_OFFSET,
            shift: false,
        };
        Some((stroke, known.is_none()))
    }

    /// The keymap with the spare keys as they are now.
    pub fn xkb(&self) -> String {
        let mut codes = String::new();
        let mut symbols = String::new();
        for &(c, slot) in &self.slots {
            codes += &format!(" <MG{slot:02}> = {};", SLOTS[slot]);
            symbols += &format!(" key <MG{slot:02}> {{ [ U{:04X} ] }};", c as u32);
        }
        format!(
            "xkb_keymap {{\n\
             xkb_keycodes {{ include \"evdev+aliases(qwerty)\"{codes} }};\n\
             xkb_types {{ include \"complete\" }};\n\
             xkb_compat {{ include \"complete\" }};\n\
             xkb_symbols {{ include \"pc+us+inet(evdev)\"{symbols} }};\n\
             }};\n"
        )
    }
}

/// The key a US keyboard types `c` with.
pub fn us_stroke(c: char) -> Option<Stroke> {
    const ROWS: [(u32, &str, &str); 4] = [
        (2, "1234567890-=", "!@#$%^&*()_+"),
        (16, "qwertyuiop[]", "QWERTYUIOP{}"),
        (30, "asdfghjkl;'`", "ASDFGHJKL:\"~"),
        (43, "\\zxcvbnm,./", "|ZXCVBNM<>?"),
    ];
    let plain = |keycode| Stroke {
        keycode,
        shift: false,
    };
    match c {
        '\n' | '\r' => return Some(plain(KEY_ENTER)),
        '\t' => return Some(plain(KEY_TAB)),
        ' ' => return Some(plain(KEY_SPACE)),
        _ => {}
    }
    ROWS.iter().find_map(|&(first, low, high)| {
        [(low, false), (high, true)]
            .iter()
            .find_map(|&(row, shift)| {
                let at = row.chars().position(|r| r == c)? as u32;
                Some(Stroke {
                    keycode: first + at,
                    shift,
                })
            })
    })
}

/// The Linux key code of a USB HID keyboard usage, which is what iPadOS
/// reports for a hardware key.
pub fn hid_to_evdev(usage: u32) -> Option<u32> {
    #[rustfmt::skip]
    const FROM_A: [u8; 98] = [
        // a-z
        30, 48, 46, 32, 18, 33, 34, 35, 23, 36, 37, 38, 50, 49, 24, 25, 16, 19, 31, 20, 22, 47, 17, 45, 21, 44,
        // 1-0
        2, 3, 4, 5, 6, 7, 8, 9, 10, 11,
        // enter esc backspace tab space - = [ ] \ # ; ' ` , . /
        28, 1, 14, 15, 57, 12, 13, 26, 27, 43, 43, 39, 40, 41, 51, 52, 53,
        // caps lock, F1-F12
        58, 59, 60, 61, 62, 63, 64, 65, 66, 67, 68, 87, 88,
        // print scroll pause insert home pageup delete end pagedown
        99, 70, 119, 110, 102, 104, 111, 107, 109,
        // right left down up
        106, 105, 108, 103,
        // num lock / * - + enter 1-9 0 .
        69, 98, 55, 74, 78, 96, 79, 80, 81, 75, 76, 77, 71, 72, 73, 82, 83,
        // non-US backslash, menu
        86, 127,
    ];
    // Ctrl, Shift, Alt, Super: left, then right.
    const MODIFIERS: [u32; 8] = [29, 42, 56, 125, 97, 54, 100, 126];
    match usage {
        0x04..=0x65 => Some(FROM_A[(usage - 0x04) as usize].into()),
        0x68..=0x73 => Some(183 + usage - 0x68),
        0xe0..=0xe7 => Some(MODIFIERS[(usage - 0xe0) as usize]),
        _ => None,
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn us_characters_use_the_us_keys() {
        let key = |c| us_stroke(c).map(|s| (s.keycode, s.shift));
        assert_eq!(key('a'), Some((30, false)));
        assert_eq!(key('A'), Some((30, true)));
        assert_eq!(key('0'), Some((11, false)));
        assert_eq!(key('+'), Some((13, true)));
        assert_eq!(key('`'), Some((41, false)));
        assert_eq!(key('\\'), Some((43, false)));
        assert_eq!(key('z'), Some((44, false)));
        assert_eq!(key('?'), Some((53, true)));
        assert_eq!(key('ñ'), None);
        // Every printable ASCII character has one.
        assert!((' '..='~').all(|c| us_stroke(c).is_some()));
    }

    #[test]
    fn hid_usages_match_the_kernel_table() {
        let expect = [
            (0x04, 30),  // a
            (0x1d, 44),  // z
            (0x27, 11),  // 0
            (0x28, 28),  // enter
            (0x33, 39),  // ;
            (0x38, 53),  // /
            (0x39, 58),  // caps lock
            (0x45, 88),  // F12
            (0x4c, 111), // delete
            (0x52, 103), // up
            (0x63, 83),  // keypad .
            (0x64, 86),  // non-US backslash
            (0x65, 127), // menu
            (0xe3, 125), // left super
            (0xe6, 100), // right alt
        ];
        for (usage, code) in expect {
            assert_eq!(hid_to_evdev(usage), Some(code), "{usage:#x}");
        }
        assert_eq!(hid_to_evdev(0), None);
        assert_eq!(hid_to_evdev(0xe8), None);
    }

    #[test]
    fn other_characters_get_a_spare_key_once() {
        let mut keys = TextKeys::default();
        let (n, changed) = keys.stroke('ñ').unwrap();
        assert!(changed && !n.shift);
        assert!(keys.xkb().contains("key <MG00> { [ U00F1 ] };"));
        assert_eq!(keys.stroke('ñ'), Some((n, false)));
        assert!(keys.stroke('😀').unwrap().1);
        assert!(keys.xkb().contains("U1F600"));
        assert_eq!(keys.stroke('\u{7}'), None);
    }

    #[test]
    fn the_least_recent_character_gives_up_its_key() {
        let mut keys = TextKeys::default();
        let many: Vec<char> = ('\u{4e00}'..).take(SLOTS.len()).collect();
        let first = keys.stroke(many[0]).unwrap().0;
        let rest: Vec<Stroke> = many[1..]
            .iter()
            .map(|&c| keys.stroke(c).unwrap().0)
            .collect();
        // Typing the first again keeps it, so the second is the one to go.
        assert_eq!(keys.stroke(many[0]), Some((first, false)));
        assert_eq!(keys.stroke('ñ'), Some((rest[0], true)));
        assert_eq!(keys.stroke(many[0]), Some((first, false)));
    }
}
