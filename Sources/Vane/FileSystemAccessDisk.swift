import Foundation

/// Everything the File System Access API does to the disk. Nothing here knows about pages,
/// origins or grants (see FileSystemAccess.swift); it is handed a root the user picked and
/// names the page supplied, and it never touches anything outside that root.
///
/// A root is the real path (`realpath(3)`) of what was picked, taken when it was picked.
/// Every operation resolves its entry again and checks the result is still inside, so a
/// symlink that leads out is refused at the moment it is used, whatever it pointed at
/// earlier. Names are single components: no `/`, no NUL, never `.` or `..`.
/// The operations themselves are in Sources/VaneDevices/FileAccessDisk.swift; what stays
/// here are the pick rules Downloads also checks.
package enum FileAccessDisk {
    package nonisolated static func real(_ path: String) -> String? {
        guard let resolved = realpath(path, nil) else { return nil }
        defer { free(resolved) }
        return String(cString: resolved)
    }

    package nonisolated static func contains(_ root: String, _ path: String) -> Bool {
        path == root || path.hasPrefix(root.hasSuffix("/") ? root : root + "/")
    }

    // MARK: - What may be picked

    /// Chromium's blocklist (chrome_file_system_access_permission_context.cc), in real paths.
    /// As in Chromium's ShouldBlockAccessToPath, a path that is a rule's path or contains one
    /// is blocked (the home folder itself, or a folder holding this app or its data); otherwise
    /// the deepest rule above it decides, and `children` says whether things inside may still
    /// be picked: a project folder in the home folder can be.
    package struct Rule: Equatable, Sendable {
        package let path: String
        package let children: Bool
        package init(path: String, children: Bool) { self.path = path; self.children = children }
    }

    nonisolated static func rules(home: String, extra: [String] = []) -> [Rule] {
        let open = ["/", "/Users", "/Volumes", "/private/tmp", "/private/var/folders",
                    home, home + "/Desktop", home + "/Documents", home + "/Downloads",
                    // Cloud drives and other apps' sandboxed documents, as Chrome allows.
                    home + "/Library/CloudStorage", home + "/Library/Containers",
                    home + "/Library/Mobile Documents", home + "/Library/Mobile Documents/com~apple~CloudDocs"]
        let dotfiles = [".ssh", ".gnupg", ".config", ".cache",
                        ".zshrc", ".zprofile", ".zshenv", ".zlogin", ".bashrc", ".bash_profile", ".bash_login", ".profile",
                        ".vimrc", ".gvimrc", ".exrc", ".vim",
                        ".gitconfig", ".aws", ".kube", ".docker", ".npmrc", ".netrc", ".tmux.conf"]
        let closed = [home + "/Library", home + "/Applications"] + dotfiles.map { home + "/" + $0 }
            + ["/System", "/Library", "/Applications", "/bin", "/sbin", "/usr", "/dev", "/private", "/cores"] + extra
        return open.map { Rule(path: $0, children: true) } + closed.map { Rule(path: $0, children: false) }
    }

    /// Whether the innermost rule around `path` closes it: unlike `isBlocked`, a folder that
    /// merely holds a closed one (home holds `~/Library`) is not.
    package nonisolated static func isClosed(_ path: String, rules: [Rule]) -> Bool {
        let path = path.lowercased()
        let around = rules.filter { contains($0.path.lowercased(), path) }.max { $0.path.count < $1.path.count }
        return around.map { !$0.children } ?? false
    }

    /// The real home folder: inside the sandbox `NSHomeDirectory()` is the container.
    package nonisolated static var home: String {
        let path = getpwuid(getuid()).flatMap { $0.pointee.pw_dir.map { String(cString: $0) } } ?? NSHomeDirectory()
        return real(path) ?? path
    }

    /// This app and its own data are never a site's to read.
    package nonisolated static var defaultRules: [Rule] {
        let home = home
        var extra = [Bundle.main.bundleURL.path]
        if let container = real(NSHomeDirectory()), container != home { extra.append(container) }
        return rules(home: home, extra: extra.compactMap { real($0) })
    }
}
