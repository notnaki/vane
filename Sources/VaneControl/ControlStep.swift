import Foundation
import vane

/// A request in the pill's words, for the person watching: "Clicking “Place order”". Never
/// what is typed, set or run, which can be a password or a token.
@MainActor enum ControlStep {
    /// The request running in this task, which owns the words `PageDriver.show` puts up.
    @TaskLocal static var request = UUID()

    /// Whether a key can be named: one that types nothing, or a shortcut. Anything else, a
    /// mistaken `press hunter2` included, may belong in a password field.
    private static func isNamed(_ key: String) -> Bool {
        key.wholeMatch(of: /(?i)((shift|control|ctrl|alt|option|meta|cmd|command)\+)*(enter|return|tab|esc|escape|backspace|del|delete|home|end|page(up|down)|(arrow)?(up|down|left|right)|f[0-9]{1,2})/) != nil
            || key.wholeMatch(of: /(?i)((shift|alt|option)\+)*(control|ctrl|meta|cmd|command)\+((shift|alt|option)\+)*./) != nil
    }

    /// Nil for `onElement`: `PageDriver.show` names those once it has found the element.
    static func text(_ r: ControlRequest) -> String? {
        switch r.method {
        case "browse.open", "tabs.open":
            let host = r.string("url").flatMap(Search.address)?.host()
            return "Opening " + (host.map(plain) ?? "a page")
        case "browse.wait":
            return r.string("text").map { "Waiting for " + quoted($0) } ?? "Waiting for the page"
        case "browse.find":
            return r.string("value").map { "Looking for " + quoted($0) }
        case "browse.scroll":
            let ways: [String: Double] = ["down": 1, "bottom": 1, "up": -1, "top": -1]
            let dy = r.number("dy", in: -1e6...1e6) ?? r.string("to").flatMap { ways[$0] } ?? 0
            return dy > 0 ? "Scrolling down" : dy < 0 ? "Scrolling up" : "Scrolling"
        case "browse.press":
            let key = r.string("key") ?? ""
            return isNamed(key) ? "Pressing " + key : "Typing"
        case "commands.run":
            return r.string("name").map { "Running " + quoted($0) }
        default:
            return fixed[r.method]
        }
    }

    static let onElement: Set = ["browse.click", "browse.hover", "browse.fill", "browse.type", "browse.select", "browse.check", "browse.focus", "browse.drag"]

    private static let fixed = [
        "browse.back": "Going back", "browse.forward": "Going forward", "browse.reload": "Reloading the page",
        "browse.snapshot": "Reading the page", "browse.text": "Reading the page", "browse.read": "Reading the page",
        "browse.get": "Reading the page", "browse.url": "Reading the page", "browse.title": "Reading the page",
        "browse.screenshot": "Taking a screenshot", "browse.pdf": "Making a PDF",
        "browse.upload": "Choosing a file",
        "browse.dialog": "Answering the page’s dialog", "browse.eval": "Running a script on the page",
        "browse.cookies": "Reading cookies", "browse.cookies.set": "Setting a cookie", "browse.cookies.clear": "Clearing cookies",
        "browse.storage": "Reading site data", "browse.storage.set": "Changing site data", "browse.storage.clear": "Clearing site data",
        "browse.network": "Reading the page’s requests", "browse.network.start": "Watching the page’s requests",
        "browse.network.stop": "Reading the page’s requests",
        "browse.record.start": "Recording the page", "browse.record.stop": "Saving the recording",
        "tabs.list": "Looking at your tabs", "windows.list": "Looking at your windows", "spaces.list": "Looking at your Spaces",
        "tabs.close": "Closing a tab", "tabs.move": "Moving a tab", "activate": "Switching tabs",
        "folders.new": "Making a folder", "folders.newLive": "Making a live folder", "spaces.new": "Making a Space",
        "folders.rename": "Renaming a folder", "spaces.rename": "Renaming a Space",
        "settings.set": "Changing a setting",
    ]

    /// `verb` and the element's name, or the verb alone when the page gives it none.
    static func text(_ verb: String, _ name: String) -> String {
        plain(name).isEmpty ? verb : verb + " " + quoted(name)
    }

    private static func quoted(_ text: String) -> String { "“" + plain(text) + "”" }

    /// Page and agent text for Vane's own chrome: one short line, with nothing in it that
    /// hides or reorders the words round it.
    static func plain(_ text: String) -> String {
        let shown = String(String.UnicodeScalarView(text.prefix(200).unicodeScalars.map {
            [.control, .format, .lineSeparator, .paragraphSeparator].contains($0.properties.generalCategory) ? " " : $0
        })).split(whereSeparator: \.isWhitespace).joined(separator: " ")
        return shown.count > 32 ? shown.prefix(31).trimmingCharacters(in: .whitespaces) + "…" : shown
    }
}
