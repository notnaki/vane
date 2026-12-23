import vane
import AppKit

extension Passwords {
    // MARK: check

    /// The three rules that decide whose credentials this process can see, which of them
    /// counts as ours, and which one a login form is offered first. All pure, and all the
    /// kind of thing that fails silently: a namespace collision hands a test instance the
    /// user's real logins, a bad scope test reads or deletes another profile's item, and a
    /// bad ordering just puts the wrong username in the box.
    package static func check() -> [(String, Bool)] {
        let other = UUID(uuidString: "11111111-2222-3333-4444-555555555555")!
        let real = namespace(profileID: ProfileManager.defaultID, dataDir: nil)
        let realOther = namespace(profileID: other, dataDir: nil)
        let testA = namespace(profileID: ProfileManager.defaultID, dataDir: "/tmp/a")
        let testB = namespace(profileID: ProfileManager.defaultID, dataDir: "/tmp/b")
        let testAOther = namespace(profileID: other, dataDir: "/tmp/a")

        func login(_ account: String) -> Login { Login(host: "example.com", account: account) }
        let (ada, bob, cam) = (login("ada"), login("bob"), login("cam"))
        let now = Date(timeIntervalSince1970: 1_700_000_000)

        return [
            ("the real app's default profile stamps no security domain", real == nil),
            ("a second profile is namespaced", realOther == "vane-" + other.uuidString.lowercased()),
            ("a VANE_DATA_DIR instance namespaces even the default profile", testA != nil),
            ("…so it can never match the real app's items", testA != real && testA != realOther),
            ("two data dirs never share a namespace", testA != testB),
            ("…and profiles inside one still differ", testA != testAOther),
            ("the same data dir is stable across launches",
             testA == namespace(profileID: ProfileManager.defaultID, dataDir: "/tmp/a")),

            // The scope test. Every read, write and delete of a single item hangs off this,
            // and every wrong answer here is somebody else's password.
            ("the default profile owns an item with no domain", owns(scope: nil, itemDomain: nil)),
            ("…and an empty domain is the same as none", owns(scope: nil, itemDomain: "")),
            ("…but not another profile's item",
             owns(scope: nil, itemDomain: realOther) == false),
            ("…and not a test instance's item", owns(scope: nil, itemDomain: testA) == false),
            ("a profile owns only its own domain", owns(scope: realOther, itemDomain: realOther)),
            ("…not an undomained one", owns(scope: realOther, itemDomain: nil) == false),
            ("…and not another profile's", owns(scope: realOther, itemDomain: testAOther) == false),

            ("with nothing used, accounts are alphabetical",
             rank([cam, ada, bob], used: [:]).map(\.account) == ["ada", "bob", "cam"]),
            ("the last-used account leads",
             rank([ada, bob, cam], used: [bob.id: now]).map(\.account) == ["bob", "ada", "cam"]),
            ("…and the more recent of two wins",
             rank([ada, bob, cam], used: [bob.id: now, cam.id: now.addingTimeInterval(60)])
                .map(\.account) == ["cam", "bob", "ada"]),
            ("a tie falls back to the alphabet, not to keychain order",
             rank([cam, bob], used: [bob.id: now, cam.id: now]).map(\.account) == ["bob", "cam"]),
            ("a timestamp for a login that is gone changes nothing",
             rank([ada, bob], used: ["gone.example\nx": now]).map(\.account) == ["ada", "bob"]),
            ("one account is one account", rank([ada], used: [:]) == [ada]),
            ("nothing saved ranks to nothing", rank([], used: [ada.id: now]).isEmpty),

            ("a new password is offered as a save",
             PendingSave(host: "example.com", account: "ada", password: "x").title
                == "Save password for example.com?"),
            ("…and a replacement says so",
             PendingSave(host: "example.com", account: "ada", password: "x", update: true).title
                == "Update the password for example.com?"),
        ]
    }
}

extension FollowedSubmission {
    package static func check() -> [(String, Bool)] {
        let now = Date(timeIntervalSince1970: 1_000_000)
        let form = NSObject(), other = NSObject()
        let site = URL(string: "https://login.example/code")!, app = URL(string: "https://app.example/")!
        var follow = FollowedSubmission(request: UUID(), origin: PasswordOrigin(url: site)!, now: now)
        func isFirst(link: Bool, after: TimeInterval) -> Bool {
            follow.mayBeOwn(active: nil, finished: true, byUser: true, link: link, now: now.addingTimeInterval(after))
        }
        let before = isFirst(link: false, after: 90), strays = isFirst(link: true, after: 1) || isFirst(link: false, after: 300)
        let first = follow.started(form)
        let redirect = follow.mayBeOwn(active: form, finished: false, byUser: true)
        var second = follow
        let another = second.started(other)
        let afterwards = follow.mayBeOwn(active: form, finished: true, byUser: false)
        var landed = follow
        landed.land(at: app, now: now)
        var coded = follow
        coded.land(at: site, now: now)
        let onceMore = coded.mayBeOwn(active: form, finished: true, byUser: true, now: now.addingTimeInterval(40)) && coded.started(other)
        func moves(byUser: Bool, after: TimeInterval) -> Bool {
            landed.mayBeOwn(active: form, finished: true, byUser: byUser, now: now.addingTimeInterval(after))
        }
        var hop = landed
        let hopped = hop.started(other) && hop.owns(other) && !hop.owns(form)
        return [
            ("the first navigation after a submission is its own", before && first && follow.owns(form)),
            ("…unless it is a link, or comes much later", !strays),
            ("its cross-origin redirect keeps the offer", redirect),
            ("a code asked for on the same site comes in between", onceMore),
            ("any other navigation ends it", !another && !follow.owns(other) && !afterwards),
            ("the page it lands on may send itself on", moves(byUser: false, after: 2) && hopped),
            ("…not a link the user clicks there, nor much later",
             !moves(byUser: true, after: 2) && !moves(byUser: false, after: 20)),
        ]
    }
}
