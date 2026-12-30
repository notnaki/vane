import AppKit
import vane
import VaneBlocker
import VaneSync
import VanePasswords
import VaneChecks
import VaneAI
import VaneEasel
import VaneCore
import VaneUpdater
import VaneExtensions
import VaneMenu
import VaneLinks
import VaneControl
import SwiftUI
import WebKit

// ponytail: no AppDelegate, no @main App struct — plain bootstrap, same shape as Vesta.
// main.swift calls this; `app.run()` never returns, so nothing here is released.
@MainActor func runVane() {
let args = Array(CommandLine.arguments.dropFirst())
// Before AppKit is touched at all: the checks must not need a window server.
if args.first == "selfcheck" { SelfCheck.run() }

let app = NSApplication.shared
app.setActivationPolicy(.regular)
BrowserAppearance.restore()
// The Dock icon has to lead somewhere when every window is closed, and its menu has to
// offer a window. That is the whole of the delegate; see AppLifecycle.swift.
app.delegate = AppLifecycle.shared
if args.first == "drmcheck"  { DRMCheck.run(url: args.dropFirst().first) }
if args.first == "browsercheck" { BrowserChecks.run() }
if args.first == "browsercheck-cleanup" { BrowserChecks.cleanupStore() }
if args.first == "controlcheck" { ControlChecks.run() }
if args.first == "extensioncheck" { ExtensionAppChecks.run() }
// Only from a terminal: another app launching Vane with `--args import` must not be able
// to add saved passwords without the user seeing it.
if args.first == "import" {
    guard isatty(STDIN_FILENO) == 1 else {
        FileHandle.standardError.write(Data("vane import only runs from a terminal; use Import Passwords… in Vane instead\n".utf8))
        exit(2)
    }
    guard let file = args.dropFirst().first else {
        FileHandle.standardError.write(Data("Usage: vane import <password-export.csv>\n".utf8))
        exit(2)
    }
    do {
        let result = try PasswordImport.importFile(URL(fileURLWithPath: file),
            existing: Set(Passwords.all().map(\.id)))
        let report = "imported \(result.imported), skipped \(result.skipped), failed \(result.failed)"
        if result.failed > 0 {
            FileHandle.standardError.write(Data("\(report) — check Keychain access and try again; \(file) is plain text\n".utf8))
            exit(1)
        }
        print("\(report) — now delete \(file), it is plain text")
        exit(0)
    } catch {
        FileHandle.standardError.write(Data("Could not import passwords: \(error.localizedDescription)\n".utf8))
        exit(1)
    }
}

// The event loop starts before disk recovery, while browser/storage bootstrap
// remains ordered behind it. Slow bundle verification cannot monopolize AppKit.
@MainActor func launchBrowser(_ args: [String], _ app: NSApplication) async {
    DiagnosticLog.shared.record(.launched)
    PerformanceLog.start()
    defer { AppLifecycle.shared.completeBootstrap() }
    // A replacement that failed before its first healthy launch restores the prior app and
    // relaunches it. This must happen before any browser window or storage migration begins.
    await Updater.recoverAtLaunch()

    // Recover before any profile migration, preference application or database opens.
    // A failed rollback must never let normal startup write over a partial library.
    let backupLaunchResult: BackupRestore.Result
    do {
        let library = BackupLibrary(directory: Store.directory, defaults: .vane, domain: UserDefaults.vaneDomain)
        backupLaunchResult = try await BackupWorker.shared.run {
            try BackupRestore.claimInstance(library.directory)
            return try BackupRestore(library: library).recoverAtLaunch()
        }
    } catch {
        let alert = NSAlert()
        // A second copy, not damaged data: a new version opened from its disk image or
        // Downloads while the installed one runs.
        let alreadyOpen = error is BackupRestore.InstanceInUse
        alert.messageText = alreadyOpen ? "Vane is already open" : "Vane needs data recovery"
        alert.informativeText = alreadyOpen
            ? "Quit the Vane that is open, then open this copy again." : error.localizedDescription
        alert.addButton(withTitle: "Quit")
        alert.runModal()
        exit(1)
    }
    if case .notApplied(let reason) = backupLaunchResult {
        let alert = NSAlert()
        alert.messageText = "The backup was not restored"
        alert.informativeText = reason + " Nothing in Vane has changed. To try again, choose the backup in Settings."
        alert.runModal()
    }

    // Before the first browser window writes profile and session files.
    guard Crash.begin() else {
        let alert = NSAlert()
        alert.messageText = "Vane could not protect your saved session"
        alert.informativeText = "Your saved files have been kept. Check available storage and folder access, then reopen Vane."
        alert.addButton(withTitle: "Quit")
        alert.runModal()
        exit(1)
    }
    // Remove private overrides written by earlier versions before opening any window.
    TidyTitles.forget(Profile.incognito.id)
    DeveloperMode.clearPrivateState()
    WebNotifications.clearAtLaunch()
    FirstLaunch.prepare()
    Favicons.resetAfter1074(profiles: ProfileManager.shared.profiles.map(\.id))
    ICloudController.markMissingFiles(of: ProfileManager.shared.profiles.map(\.id), in: Store.directory)
    await Suspension.SpaceState.prepare(profiles: ProfileManager.shared.profiles.map(\.id), in: Store.directory)
    await SiteBoosts.prepare(profiles: ProfileManager.shared.profiles.map(\.id))

    // Before the first window, and so before the Dock tile is first drawn: the tile belongs to
    // the running process, so a chosen icon has to be put back on every launch. See AppIcon.
    AppIcon.restoreAtLaunch()

    BatterySaver.shared.begin()

    // After a backup restore, the restored library's identities, for iCloud to compare
    // against. Read before any window opens, so nothing the user does lands in between, and
    // before filter subscriptions start downloading. Local only, and given a few seconds at most.
    if backupLaunchResult == .restored {
        Prefs.idleClocksStart = .now
        await ICloudController.shared.recordRestoredLibrary()
    }

    // Before any window: the refresh reattaches the compiled rules to every live web view, and
    // doing that to pages that are already loading is reconfiguring a load underneath itself.
    // Its work is a detached read-and-convert either way — see `Blocker.build`.
    Task.detached(priority: .utility) { try? BlockerPrivateCache.sweep() }
    Blocker.refresh()
    FilterSubscriptions.shared.start()
    LocalFilterSources.shared.start()

    let afterUpdate = Prefs.restoresAfterUpdate
    Prefs.restoresAfterUpdate = false
    // `vane <url>` beats a restored session; otherwise pick up where the user left off. The url
    // is routed exactly as a link from any other app is, so `open -a Vane <url>` and a click in
    // Mail land in the same place — a Little Arc, or a window with the page in it.
    if let first = args.first, first.hasPrefix("http"), let u = URL(string: first) {
        // A first-launch URL stays visible in the same full window that hosts the welcome.
        // Later launches keep the user's ordinary external-link routing preference.
        if FirstLaunch.needed { Windows.open(urls: [u]) }
        else { URLHandling.open([u]) }
    } else if backupLaunchResult == .restored {
        if !Session.restore() { Windows.open() }
    // Whoever chose to be asked after a crash is, also with reopening at launch off.
    } else if !(Prefs.restoreSession || afterUpdate || (Crash.crashed && Prefs.afterCrash == "ask")) || !Crash.offerRestore() {
        // What was open before is not coming back, so an update later has only today's windows to reopen.
        Session.closedProfiles.formUnion(ProfileManager.shared.profiles.map(\.id))
        Windows.open()
    }

    Inspector.configure()
    if backupLaunchResult == .restored { ICloudController.shared.pauseAfterRestore() }
    app.mainMenu = buildMenu()
    // Rebound keys are resolved here, before AppKit dispatches menu key equivalents. Commands
    // with no registered action fall through untouched. A Little Arc gets first refusal: three
    // of its keys mean something else in a window with a sidebar, and the registry would
    // otherwise answer for them. See LittleArc.handleKey. A Peek is ahead of both, for the same
    // reason: Escape and ⌘O both mean something else in a window with a sidebar, and only
    // Peek knows whether one is up. See Peek.handleKey.
    NSEvent.addLocalMonitorForEvents(matching: .keyDown) {
        if FirstLaunch.isPresenting { return $0 }
        // A page in full screen that locked this key has it ahead of all of them.
        if let locked = DevicesHooks.lockedKey($0) { return locked }
        if Tab.escapeFreesPointer($0) { return nil }
        if AppLifecycle.shared.quitOverSheet($0) || PasswordChooser.handleKey($0) || Peek.handleKey($0) || LittleArc.handleKey($0)
            || ExtensionManagement.handleKey($0)
            || Keybindings.handle($0) || ExtensionCommands.handle($0) { return nil }
        // Quit and Hide work whatever the page does with keys: AppKit would offer it them before the menu.
        guard $0.window?.firstResponder is WKWebView, $0.modifierFlags.intersection([.command, .shift, .control, .option]) == .command,
              ["q", "h"].contains($0.chordCharacters?.lowercased()) else { return $0 }
        return NSApp.mainMenu?.performKeyEquivalent(with: $0) == true ? nil : $0
    }
    app.activate(ignoringOtherApps: true)
    let opened = Date.now
    // The welcome covers the browser window, so it has to be in the first frame.
    let welcoming = FirstLaunch.presentIfNeeded()

    // The windows are ordered in but nothing is drawn until the run loop gets a turn, and none
    // of what follows is in that first frame. Menus and keys are ready above; a quit or a link
    // from another app still waits for the end of this function.
    await Task.yield()

    do {
        BackupController.shared.reportLaunch(backupLaunchResult)
        BackupController.shared.begin()
        Task { @MainActor in
            Tab.prepareFirstPage(profileID: ProfileManager.shared.active.id)
        }
        // Keep the previous bundle through startup and the first few seconds of WebKit work.
        // If this copy crashes first, its next launch restores the previous version.
        Task { @MainActor in
            try? await Task.sleep(for: .seconds(5))
            await Updater.markHealthyLaunchAsync()
            AppleAI.prewarm() // leave the first page's CPU and disk work ahead of model warming
        }
    }
    Updater.shared.begin() // a first look five seconds in, then a conditional one on a tick
    // Keychain saves an interruption left part way are finished, or removed, once per launch.
    Task.detached(priority: .utility) { _ = try? await Passwords.perform { Passwords.settleInterruptedSaves() } }
    ICloudController.shared.start()
    Screenshots.watch()
    Task { await AddToDock.mentionUpdates() }
    LittleVaneHotKey.start()
    // Agent control: always on for a VANE_DATA_DIR copy, else only behind Settings' switch.
    ControlServer.apply()
    // Before the default-browser prompt, which waits on the user. A launch that recovered from
    // a crash or a backup may already have; it is not a timing.
    if !Crash.didCrashLastLaunch, backupLaunchResult != .restored { PerformanceLog.recordLaunch(now: opened) }
    if !welcoming { URLHandling.promptIfNotDefaultOnce() }
}
// Install GetURL before starting AppKit: early launch events join the recovery gate.
URLHandling.registerAppleEventHandler()
AppLifecycle.shared.bootstrapTask = Task { @MainActor in await launchBrowser(args, app) }
app.run()
}
