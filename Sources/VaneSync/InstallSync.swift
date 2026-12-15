import SwiftUI
import vane

extension SyncHooks {
    @MainActor package static func install() {
        clearHistory = { try await BackupController.shared.clearHistory($0, since: $1) }
        forgetRecoveryPoints = { await BackupController.shared.forgetRecoveryPoints() }
        setICloudHalted = { ICloudController.halted = $0 }
        quiesceICloud = { ICloudController.quiesceIfRunning() }
        suspendICloud = { await ICloudController.suspendIfRunning() }
        finishICloud = { await ICloudController.finishIfRunning() }
        requestSync = { ICloudController.requestSyncIfRunning() }
        resumeICloud = { ICloudController.resumeIfRunning() }
        iCloudPane = { AnyView(ICloudSettings(controller: .shared)) }
        backupPane = { AnyView(BackupSettings(controller: .shared)) }
        ensureICloudProfile = { try $0.ensureICloudProfileNow($1) }
    }
}
