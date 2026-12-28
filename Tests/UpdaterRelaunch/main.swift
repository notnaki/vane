import Foundation
import Darwin
let fm = FileManager.default
let root = fm.temporaryDirectory.appendingPathComponent("vane-relaunch-check-\(UUID().uuidString)")
try fm.createDirectory(at: root, withIntermediateDirectories: true)
defer { try? fm.removeItem(at: root) }
let receipt = root.appendingPathComponent("receipt")
let opener = root.appendingPathComponent("fake open")
// The controlled opener records literal arguments and can simulate LaunchServices failure.
try Data("#!/bin/sh\nprintf '%s\\n' \"$@\" >> '\(receipt.path)'\nexit 1\n".utf8).write(to: opener)
try fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: opener.path)
let verifier = root.appendingPathComponent("verify")
try Data("#!/bin/sh\nexit 0\n".utf8).write(to: verifier)
try fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: verifier.path)
let target = root.appendingPathComponent("Vane '$(touch should-not-exist)'.app")
let directory = root.appendingPathComponent("isolated data ' with spaces")
let helper = Process()
helper.executableURL = URL(fileURLWithPath: "/bin/sh")
helper.arguments = ["-c", UpdateRelaunch.script(parentPID: Int32.max, target: target,
    isolatedDirectory: directory.path, opener: opener, verifier: verifier)]
try helper.run(); helper.waitUntilExit()
let entries = try String(contentsOf: receipt, encoding: .utf8).split(separator: "\n").map(String.init)
let expected = ["-n", "--env", "VANE_DATA_DIR=" + directory.path, target.path]
let ok = helper.terminationStatus == 1 && entries == Array(repeating: expected, count: 3).flatMap { $0 }
    && !fm.fileExists(atPath: "should-not-exist")
print("\(ok ? "PASS" : "FAIL"): failed relaunch retries literal target and preserves isolated data directory")
try fm.removeItem(at: receipt)
try Data("#!/bin/sh\nexit 1\n".utf8).write(to: verifier)
let rejected = Process()
rejected.executableURL = URL(fileURLWithPath: "/bin/sh")
rejected.arguments = ["-c", UpdateRelaunch.script(parentPID: Int32.max, target: target,
    isolatedDirectory: directory.path, opener: opener, verifier: verifier)]
try rejected.run(); rejected.waitUntilExit()
let refused = rejected.terminationStatus != 0 && !fm.fileExists(atPath: receipt.path)
print("\(refused ? "PASS" : "FAIL"): relaunch refuses a target that fails Vane signature identity verification")
let recovery = root.appendingPathComponent("recover")
let recovered = root.appendingPathComponent("recovered")
try Data("#!/bin/sh\nprintf '%s\n' \"$@\" > '\(recovered.path)'\nexit 1\n".utf8).write(to: recovery)
try fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: recovery.path)
try Data("#!/bin/sh\nexit 0\n".utf8).write(to: verifier)
let unlaunched = Process()
unlaunched.executableURL = URL(fileURLWithPath: "/bin/sh")
unlaunched.arguments = ["-c", UpdateRelaunch.script(parentPID: Int32.max, target: target,
    isolatedDirectory: directory.path, opener: opener, verifier: verifier, recoveryTool: recovery)]
try unlaunched.run(); unlaunched.waitUntilExit()
let recoveryArgs = (try String(contentsOf: recovered, encoding: .utf8)).split(separator: "\n").map(String.init)
let callback = unlaunched.terminationStatus == 1 && recoveryArgs == ["--relaunch", target.path] && !fm.fileExists(atPath: receipt.path)
print("\(callback ? "PASS" : "FAIL"): failed launch invokes recovery helper without reporting success")
try fm.removeItem(at: recovered)
try Data("#!/bin/sh\nexit 1\n".utf8).write(to: verifier)
let untrusted = Process()
untrusted.executableURL = URL(fileURLWithPath: "/bin/sh")
untrusted.arguments = ["-c", UpdateRelaunch.script(parentPID: Int32.max, target: target,
    isolatedDirectory: directory.path, verifier: verifier, recoveryTool: recovery)]
try untrusted.run(); untrusted.waitUntilExit()
let guarded = untrusted.terminationStatus != 0 && !fm.fileExists(atPath: recovered.path)
print("\(guarded ? "PASS" : "FAIL"): unverified replacement cannot execute its recovery helper")
// Exercise the real codesign parser: -R needs '=' for an inline requirement.
let signed = root.appendingPathComponent("signed")
try fm.copyItem(at: URL(fileURLWithPath: CommandLine.arguments[0]), to: signed)
let signer = Process()
signer.executableURL = URL(fileURLWithPath: "/usr/bin/codesign")
signer.arguments = ["--force", "--sign", "-", "--identifier", "io.github.notnaki.vane", signed.path]
try signer.run(); signer.waitUntilExit()
// A rolled-back bundle is only relaunched when it is team-signed: an ad-hoc copy with
// Vane's identifier is refused before the opener runs.
let real = Process()
real.executableURL = URL(fileURLWithPath: "/bin/sh")
real.arguments = ["-c", UpdateRelaunch.script(parentPID: Int32.max, target: signed,
    isolatedDirectory: nil, opener: opener)]
try real.run(); real.waitUntilExit()
// codesign exits 3 for a parsed requirement the code fails, 1 for a malformed one.
let parse = Process()
parse.executableURL = URL(fileURLWithPath: "/usr/bin/codesign")
parse.arguments = ["--verify", "-R", "=" + UpdateInstaller.requirement(identifier: "io.github.notnaki.vane"), signed.path]
parse.standardError = FileHandle.nullDevice
try parse.run(); parse.waitUntilExit()
let valid = signer.terminationStatus == 0 && real.terminationStatus != 0
    && !fm.fileExists(atPath: receipt.path) && parse.terminationStatus == 3
print("\(valid ? "PASS" : "FAIL"): real codesign refuses an ad-hoc Vane under the team relaunch requirement")
// Vane puts its icon on its own bundle at every launch, which leaves Finder information there:
// a restored copy that has run must still pass. Signed ad hoc, so the team is not asked for.
let ran = root.appendingPathComponent("Ran.app")
let contents = ran.appendingPathComponent("Contents")
try fm.createDirectory(at: contents.appendingPathComponent("MacOS"), withIntermediateDirectories: true)
try fm.copyItem(at: URL(fileURLWithPath: CommandLine.arguments[0]), to: contents.appendingPathComponent("MacOS/Vane"))
let info = ["CFBundleIdentifier": "io.github.notnaki.vane", "CFBundleExecutable": "Vane", "CFBundlePackageType": "APPL"]
try PropertyListSerialization.data(fromPropertyList: info, format: .xml, options: 0)
    .write(to: contents.appendingPathComponent("Info.plist"))
let adHoc = Process()
adHoc.executableURL = URL(fileURLWithPath: "/usr/bin/codesign")
adHoc.arguments = ["--force", "--sign", "-", ran.path]
try adHoc.run(); adHoc.waitUntilExit()
var finderInfo = [UInt8](repeating: 0, count: 32)
finderInfo[8] = 0x04 // has a custom icon
let stamped = setxattr(ran.path, "com.apple.FinderInfo", finderInfo, finderInfo.count, 0, 0) == 0
let teamless = root.appendingPathComponent("teamless")
try Data("""
    #!/bin/sh
    for a in "$@"; do shift; case "$skip$a" in -R) skip=y;; y*) skip=;; *) set -- "$@" "$a";; esac; done
    exec /usr/bin/codesign "$@"

    """.utf8).write(to: teamless)
try fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: teamless.path)
let reopened = Process()
reopened.executableURL = URL(fileURLWithPath: "/bin/sh")
reopened.arguments = ["-c", UpdateRelaunch.script(parentPID: Int32.max, target: ran, isolatedDirectory: nil,
    opener: URL(fileURLWithPath: "/usr/bin/true"), verifier: teamless)]
try reopened.run(); reopened.waitUntilExit()
let iconed = adHoc.terminationStatus == 0 && stamped && reopened.terminationStatus == 0
print("\(iconed ? "PASS" : "FAIL"): a restored bundle that has run, with Vane's icon on it, opens again")
exit(ok && refused && callback && guarded && valid && iconed ? 0 : 1)
