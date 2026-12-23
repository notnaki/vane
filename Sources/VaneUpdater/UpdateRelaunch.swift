import Foundation

enum UpdateRelaunch {
    static func script(parentPID: Int32, target: URL, isolatedDirectory: String?,
                       opener: URL = URL(fileURLWithPath: "/usr/bin/open"),
                       verifier: URL = URL(fileURLWithPath: "/usr/bin/codesign"),
                       recoveryTool: URL? = nil) -> String {
        func quoted(_ s: String) -> String {
            "'" + s.replacingOccurrences(of: "'", with: "'\\''") + "'"
        }
        let environment = isolatedDirectory.map { "--env " + quoted("VANE_DATA_DIR=" + $0) + " " } ?? ""
        // The fallback relaunches a rolled-back bundle. Rollback only restores a team-signed
        // Vane (UpdateInstallation.recoverablePrevious), so demand that same team here.
        // `--strict=symlinks`, not plain `--strict`: its sideband check rejects the Finder
        // icon Vane stamps on its own bundle at every launch (AppIcon.restoreAtLaunch), so a
        // restored bundle that had ever run never reopened.
        let check = quoted(verifier.path) + " --verify --deep --strict=symlinks --all-architectures -R "
            + quoted("=" + UpdateInstaller.requirement(identifier: "io.github.notnaki.vane"))
            + " " + quoted(target.path)
        let wait = "while kill -0 \(parentPID) 2>/dev/null; do sleep 0.1; done; "
        if let recoveryTool {
            // The existing signed helper gets LaunchServices' exact application object,
            // so it can distinguish a live slow bootstrap from a failed launch.
            let isolated = isolatedDirectory.map { "VANE_DATA_DIR=" + quoted($0) + " " } ?? ""
            let helper = quoted(verifier.path) + " --verify --strict -R "
                + quoted("=" + UpdateInstaller.requirement(identifier: UpdateInstaller.serviceName))
                + " " + quoted(recoveryTool.path)
            return wait + check + " && " + helper + " || exit 1; "
                + isolated + quoted(recoveryTool.path) + " --relaunch " + quoted(target.path)
        }
        return wait + check + " || exit 1; "
            + "for i in 1 2 3; do \(quoted(opener.path)) -n \(environment)\(quoted(target.path)) && exit 0; sleep 1; done; exit 1"
    }
}
