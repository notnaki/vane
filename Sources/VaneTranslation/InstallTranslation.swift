import Translation
import vane

extension TranslationHooks {
    @MainActor package static func install() {
        toggle = { PageTranslation.toggleTranslation($0, in: $1, automatic: $2) }
        offer = { PageTranslation.offerTranslation($0) }
        answer = { PageTranslation.answerOffer($0, $1, tab: $2, in: $3) }
        run = { await PageTranslation.runSession($0, window: $1) }
    }
}
