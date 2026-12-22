/// "1 tab", "3 tabs": a count and its noun, for text the user reads or hears.
package func counted(_ count: Int, _ one: String, _ many: String? = nil) -> String {
    "\(count) \(count == 1 ? one : many ?? one + "s")"
}
