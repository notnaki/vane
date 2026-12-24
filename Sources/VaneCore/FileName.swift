import Foundation

/// Names of saved files, for Vane, the iOS app and installed web apps alike.
public enum FileName {
    /// Without the Bidi_Control characters that can disguise a file's extension:
    /// `invoice\u{202E}fdp.exe` reads as a PDF.
    public static func withoutBidiControls(_ name: String) -> String {
        let controls = CharacterSet(charactersIn: "\u{061C}\u{200E}\u{200F}\u{202A}\u{202B}\u{202C}\u{202D}\u{202E}\u{2066}\u{2067}\u{2068}\u{2069}")
        return name.components(separatedBy: controls).joined()
    }

    /// The above, and never a hidden file: a page naming its download `.zshrc` saves `zshrc`.
    /// Scalar by scalar, as the disk reads it.
    public static func safe(_ name: String) -> String {
        String(withoutBidiControls(name).unicodeScalars.drop(while: hides))
    }

    /// A dot, or something unseen that stands before one.
    static func hides(_ scalar: Unicode.Scalar) -> Bool {
        scalar == "." || scalar.properties.isGraphemeExtend || scalar.properties.isDefaultIgnorableCodePoint
    }

    /// `name` in two, so that a number can go between them: "logs" and ".tar.gz". The first is
    /// cut to what a disk takes, with room for " 999".
    public static func parts(_ name: String) -> (stem: String, ext: String) {
        var stem = (name as NSString).deletingPathExtension, ext = (name as NSString).pathExtension
        // "logs 2.tar.gz", not "logs.tar 2.gz", which no longer opens as an archive.
        if stem.lowercased().hasSuffix(".tar"), stem.count > 4 {
            ext = stem.suffix(3) + "." + ext
            stem.removeLast(4)
        }
        // An extension this long is not one: a signed link can end in a dot and a long token.
        if ext.isEmpty || ext.utf16.count > 24 { stem = name; ext = "" } else { ext = "." + ext }
        // A name holds 255 UTF-16 units, counted with accents and Hangul taken apart.
        func units(_ text: String) -> Int { text.decomposedStringWithCanonicalMapping.utf16.count }
        var over = units(stem) + units(ext) - 251
        while over > 0, !stem.isEmpty { over -= units(String(stem.removeLast())) }
        return (stem, ext)
    }
}
