import SwiftUI

struct PasswordGeneration: Equatable {
    let origin: PasswordOrigin
    let target: String
    let anchor: CGRect
    /// The new-password fields' `maxlength`, when they set one (never below 12).
    var maxLength: Int? = nil
}

/// A submitted password, while the main-frame navigations it set off run. A sign-in often ends
/// at another origin (login → app): by a redirect, by the page's own script, or through a page
/// whose form sends itself on (SAML). A save offer otherwise ends at the first load from another
/// origin; this one follows to wherever the sign-in lands. Only a navigation the page starts can
/// be its own: a load Vane starts (address bar, reload, history) ends the following before it
/// begins (`Tab.prepareNavigation`). Any other navigation ends it too, and the ordinary rules
/// apply again.
package struct FollowedSubmission {
    /// `Tab.passwordSubmission`'s request, and the offer it became once the Keychain answered.
    private(set) var request: UUID
    var offer: UUID?
    /// Where the password was typed, and when. The page may wait for a code there, then go on.
    let origin: PasswordOrigin
    private let submitted: Date
    private(set) var bound = false
    private weak var navigation: AnyObject?
    /// When its last navigation committed. The page it landed on may move on by itself.
    private(set) var landed: Date?

    package init(request: UUID, offer: UUID? = nil, origin: PasswordOrigin, now: Date = .now) {
        self.request = request; self.offer = offer; self.origin = origin; submitted = now
    }

    /// The same navigations, for a password only now sent: it was held since its button was pressed.
    func following(_ request: UUID) -> FollowedSubmission {
        var next = self
        next.request = request; next.offer = nil
        return next
    }

    /// Its navigation committed at `url`. Still on the site the password was typed on, the
    /// next one is as good as the first.
    package mutating func land(at url: URL?, now: Date = .now) {
        if url.flatMap(PasswordOrigin.init(url:)) == origin { bound = false; navigation = nil } else { landed = now }
    }

    /// A main-frame navigation the page started. The first after the submission is its own, and
    /// so is one from the page it landed on (`mayBeOwn` ended the rest); false for any other,
    /// which ends following.
    package mutating func started(_ navigation: AnyObject) -> Bool {
        if bound, landed == nil { return self.navigation === navigation }
        bound = true; landed = nil; self.navigation = navigation
        return true
    }
    /// Whether `navigation` is the submission's own.
    package func owns(_ navigation: AnyObject?) -> Bool { bound && navigation != nil && self.navigation === navigation }
    /// A main-frame load is allowed while `active` runs. Before the submission's navigation
    /// starts (the form's own load) or while it runs (a redirect), the load may be its own:
    /// `started` settles which, before anything commits. A clicked link never is. After it
    /// landed on another site, only what the page does by itself, soon.
    package func mayBeOwn(active: AnyObject?, finished: Bool, byUser: Bool, link: Bool = false, now: Date = .now) -> Bool {
        if let landed { return !byUser && now.timeIntervalSince(landed) < 10 }
        if bound { return !finished && owns(active) }
        return !link && now.timeIntervalSince(submitted) < 120
    }
}

/// Appears only beside a focused new-password field. No secret is retained in the card.
struct PasswordGenerationCard: View {
    let website: String
    var problem: String? = nil
    var maxLength: Int? = nil
    let use: (PasswordGenerator.Options) -> Void
    let dismiss: () -> Void
    @State private var options = PasswordGenerator.Options()

    var body: some View {
        VStack(alignment: .leading, spacing: Look.inset) {
            HStack {
                Label("Generate password", systemImage: "sparkles").font(Look.text.weight(.medium))
                Spacer()
                Button(action: dismiss) { Image(systemName: "xmark") }
                    .buttonStyle(.plain).accessibilityLabel("Dismiss password generator")
            }
            Text(website).font(Look.caption).foregroundStyle(Look.inkSecondary).lineLimit(1)
            PasswordGeneratorOptions(options: $options, maxLength: maxLength)
            if let problem { Text(problem).font(Look.caption).foregroundStyle(Look.warning) }
            Button("Use generated password") { use(options) }
                .buttonStyle(.borderedProminent).disabled(!options.hasCharacters)
                .help("Fill the new password and its confirmation. The form will not be submitted.")
        }
        .padding(Look.cardInset).frame(maxWidth: .infinity, alignment: .leading)
        .panelGround(radius: Look.pillRadius)
        .hairline(radius: Look.pillRadius)
        .shadow(color: Look.floatShadow, radius: Look.floatShadowRadius, y: Look.floatShadowY)
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Password generator for \(website)")
        .onAppear { if let maxLength { options.length = min(options.length, maxLength) } }
    }
}

struct PasswordGeneratorOptions: View {
    @Binding var options: PasswordGenerator.Options
    /// The longest password the field takes.
    var maxLength: Int? = nil
    var body: some View {
        VStack(alignment: .leading, spacing: Look.inset) {
            Stepper("\(options.length) characters", value: $options.length, in: 12...max(12, min(64, maxLength ?? 64)))
                .accessibilityLabel("Password length").accessibilityValue("\(options.length) characters")
            HStack {
                VStack(alignment: .leading) {
                    Toggle("Lowercase", isOn: $options.lowercase)
                    Toggle("Uppercase", isOn: $options.uppercase)
                }
                Spacer(minLength: Look.inset)
                VStack(alignment: .leading) {
                    Toggle("Numbers", isOn: $options.digits)
                    Toggle("Symbols", isOn: $options.symbols)
                }
            }.toggleStyle(.checkbox)
        }.font(Look.caption)
    }
}
