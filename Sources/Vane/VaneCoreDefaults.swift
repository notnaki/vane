import Foundation
import VaneCore

// VaneCore is shared with the iOS app, so it can't name the Mac's storage. These supply it:
// the library folder and the private, fsynced file operations in BackupIO.

extension ICloudRemovalJournal {
    package init(directory: URL, writer: (@Sendable (Data, URL) throws -> Void)? = nil) {
        self.init(directory: directory, storage: BackupIO.self, writer: writer)
    }
}

extension ICloudKitTransport {
    package convenience init(removalDirectory: URL = Store.directory) {
        self.init(removalDirectory: removalDirectory, removalStorage: BackupIO.self)
    }
    package convenience init(removalDirectory: URL = Store.directory, provisioning: @escaping () throws -> ICloudProvisioning,
                     backend: @escaping (ICloudProvisioning) -> any ICloudTransportBackend) {
        self.init(removalDirectory: removalDirectory, removalStorage: BackupIO.self,
                  provisioning: provisioning, backend: backend)
    }
    package convenience init(backend: any ICloudTransportBackend, removalDirectory: URL = Store.directory) {
        self.init(backend: backend, removalDirectory: removalDirectory, removalStorage: BackupIO.self)
    }
}
