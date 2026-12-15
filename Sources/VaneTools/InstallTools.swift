import SwiftUI
import vane

extension ToolsHooks {
    /// Called once at launch (and by the test bundle) from `installFeatures()`.
    package static func install() {
        export = { Export.chooseAndExport($0, profileID: $1) }
        eraseEverything = { EraseEverything.ask() }
        clearDataSheet = { AnyView(ClearDataSheet(profileID: $0, profileName: $1)) }
    }
}
