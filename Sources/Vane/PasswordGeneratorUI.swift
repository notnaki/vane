import SwiftUI
import CryptoKit

struct PasswordGeneration: Equatable {
    let origin: PasswordOrigin
    let target: String
    let anchor: CGRect
    /// The new-password fields' `maxlength`, when they set one (never below 12).
    var maxLength: Int? = nil
}

/// The password a tab last generated and filled, kept only as a digest with the site it was
/// for, so a submission of exactly that password can be told apart from a typed one.
package struct GeneratedPasswordMemory {
    let origin: PasswordOrigin
    private let digest: Data
    let expires: Date
    package init(origin: PasswordOrigin, password: String, now: Date = .now) {
        self.origin = origin
        digest = Data(SHA256.hash(data: Data(password.utf8)))
        expires = now.addingTimeInterval(15 * 60)
    }
    package func matches(origin: PasswordOrigin, password: String, now: Date = .now) -> Bool {
        origin == self.origin && now < expires && Data(SHA256.hash(data: Data(password.utf8))) == digest
    }
}

/// A submission of a password the tab generated, while the main-frame navigation it started
/// runs. A signup often ends in a redirect to another origin (accounts → app). An ordinary
/// save offer ends at the first cross-origin load; this one follows its own navigation to the
/// page it lands on, because losing it loses the only copy of the password. Only a navigation
/// the page starts can be its own: a load Vane starts (address bar, reload, history) ends the
/// following before it begins (`Tab.prepareNavigation`). Any other navigation ends it too, and
/// the ordinary rules apply again.
package struct GeneratedSubmission {
    /// `Tab.passwordSubmission`'s request, and the offer it became once the Keychain answered.
    let request: UUID
    var offer: UUID?
    private(set) var bound = false
    private weak var navigation: AnyObject?

    package init(request: UUID) { self.request = request }

    /// A main-frame navigation the page started. The first after the submission is its own;
    /// false for any other, which ends following.
    package mutating func started(_ navigation: AnyObject) -> Bool {
        guard bound else { bound = true; self.navigation = navigation; return true }
        return self.navigation === navigation
    }
    /// Whether `navigation` is the submission's own.
    package func owns(_ navigation: AnyObject?) -> Bool { bound && navigation != nil && self.navigation === navigation }
    /// A main-frame load is allowed while `active` runs. Before the submission's navigation
    /// starts (the form's own load) or while it runs (a redirect), the load may be its own:
    /// `started` settles which, before anything commits.
    package func mayBeOwn(active: AnyObject?, finished: Bool) -> Bool { !bound || (!finished && owns(active)) }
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
