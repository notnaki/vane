import SwiftUI
import vane

extension VanePagesHooks {
    package static func install() {
        page = { session, store in AnyView(VanePageView(session: session, store: store)) }
    }
}
