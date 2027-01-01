import AppKit
import WebKit
import XCTest
@testable import vane
@testable import VaneControl

/// `vane browse …` against a page, asked and answered as the socket does: what an agent is
/// shown, what its commands hit, and what it is told when something didn't work.
/// The tab's web view sits in a window that is never ordered in.
@MainActor final class ControlPageTests: XCTestCase {
    private var window: NSWindow!
    private var store: TabStore!
    private var tab: Tab!

    private func open(_ html: String) async throws {
        TestEnvironment.prepare()
        if store == nil {
            store = TabStore(isPrivate: false, profileID: UUID(), session: [])
            tab = store.newBlankTab(focus: false, loading: try XCTUnwrap(URL(string: "about:blank")))
            try await loaded()
            let window = NSWindow(contentRect: CGRect(x: 0, y: 0, width: 600, height: 400), styleMask: [.borderless], backing: .buffered, defer: true)
            window.isReleasedWhenClosed = false
            window.contentView = tab.web
            self.window = window
            let store = store!, tab = tab!
            addTeardownBlock { @MainActor in window.contentView = nil; store.close(tab.id) }
        }
        tab.web.loadSimulatedRequest(URLRequest(url: URL(string: "https://driver.test/")!), responseHTML: "<!doctype html><body>" + html)
        for _ in 0..<500 where tab.web.url?.host() != "driver.test" { try await Task.sleep(for: .milliseconds(20)) }
        try await loaded()
    }

    private func loaded() async throws {
        for _ in 0..<500 where tab.web.isLoading { try await Task.sleep(for: .milliseconds(20)) }
        XCTAssertFalse(tab.web.isLoading)
    }

    private func answer(_ method: String, _ params: [String: Any]) async throws -> Any? {
        let params = params.merging(["tab": ControlMethods.label(tab: tab)]) { own, _ in own }
        return try await XCTUnwrap(ControlMethods.find("browse." + method)).run(ControlRequest(id: 1, method: "browse." + method, params: params))
    }

    /// What the command prints.
    private func run(_ method: String, _ params: [String: Any] = [:]) async throws -> String {
        let value = try await answer(method, params)
        return (value as? [String: Any])?["text"] as? String ?? value as? String ?? "\(value ?? "null")"
    }

    /// What the command is refused with.
    private func refusal(_ method: String, _ params: [String: Any], line: UInt = #line) async throws -> ControlError {
        do { let text = try await run(method, params); XCTFail("took it: \(text)", line: line); return .bad("") }
        catch let error as ControlError { return error }
    }

    private func page(_ js: String) async throws -> String { "\(try await PageDriver.evaluate(js, in: tab.web, world: .page) ?? "null")" }

    private func list(_ more: [String: Any] = [:]) async throws -> String { try await run("snapshot", ["interactive": true].merging(more) { _, new in new }) }

    private func contains(_ text: String, _ parts: String..., line: UInt = #line) {
        for part in parts { XCTAssertTrue(text.contains(part), "no “\(part)” in:\n\(text)", line: line) }
    }

    // MARK: What a snapshot lists

    func testWhatCanBeClickedIsListedWhereverItSits() async throws {
        try await open("""
            <h2><a href=/one>Result one</a></h2>
            <div role=tablist><div role=tab tabindex=0>File.swift <button aria-label="Close file">x</button></div></div>
            <div role=menu><div role=menuitemcheckbox aria-checked=true>Show hidden</div></div>
            <ul role=tree><li role=treeitem>src</li></ul>
            <table role=grid><tr><td role=gridcell tabindex=-1>14</td><td role=gridcell>plain</td></tr></table>
            <ul role=listbox aria-label=Fruit><li role=option>Apple</li><li role=option>Pear</li></ul>
            <div style="cursor:pointer" onclick="1"><b>Blue card</b> <span>details</span></div>
            <div role=combobox aria-label=City><input name=city></div>
            <button><span style="cursor:pointer">Inside a button</span></button>
            """)
        let text = try await list()
        contains(text, #"link "Result one" [ref="#, #"tab "File.swift""#, #"button "Close file" [ref="#, #"menuitemcheckbox "Show hidden" [checked] [ref="#,
                 #"treeitem "src" [ref="#, #"gridcell "14" [ref="#, #"option "Apple" [ref="#, #"option "Pear" [ref="#,
                 #"clickable "Blue card details" [ref="#, #"listbox "Fruit""#, #"textbox"#)
        XCTAssertFalse(text.contains("plain"), text)
        XCTAssertFalse(text.contains(#"clickable "Inside"#), "the button around it is what's clicked:\n" + text)
    }

    func testAnElementSaysWhatItHoldsAndWhatItIs() async throws {
        try await open("""
            <div role=combobox aria-label=Delivery tabindex=0>Express</div>
            <input type=password aria-label=Password value=hunter2><input type=password aria-label=Repeat>
            <div contenteditable aria-label=Note>my draft</div>
            <fieldset disabled><button>Pay</button></fieldset><button aria-disabled=true>Later</button>
            <input name=email><button data-testid=cart-open><svg width=10 height=10></svg></button><button><i class="icon-trash"></i></button>
            <iframe title="Card number" src="https://pay.test/card" width=300 height=60></iframe>
            <p>\(String(repeating: "word ", count: 40))THE FEE IS 500 EUROS</p>
            """)
        let text = try await list()
        contains(text, #"combobox "Delivery" value="Express""#, #"textbox "Password" [filled]"#, #"textbox "Note" value="my draft""#,
                 #"button "Pay" [disabled]"#, #"button "Later" [disabled]"#, #"textbox hint="email""#, #"button hint="cart-open""#, #"button hint="trash""#,
                 #"iframe "Card number""#, "pay.test/card")
        XCTAssertFalse(text.contains("hunter2") || text.contains(#""Repeat" [filled]"#), text)
        let all = try await run("snapshot")
        contains(all, #"word…""#)
    }

    func testControlsWithTheSameNameSayWhichIsWhich() async throws {
        try await open("""
            <div><h3>Blue mug</h3><button>Add to basket</button></div><div><h3>Red mug</h3><button>Add to basket</button></div>
            <button>Checkout</button>
            """)
        let text = try await list()
        contains(text, #"button "Add to basket" [ref=e1] in "Blue mug""#, #"button "Add to basket" [ref=e2] in "Red mug""#)
        XCTAssertFalse(text.contains(#"Checkout" [ref=e3] in"#), text)
    }

    func testBoxesWithoutANameSayWhichRowTheyAreIn() async throws {
        try await open("<table><tr><td>Ada<td><input type=checkbox></tr><tr><td>Bob<td><input type=checkbox></tr></table>")
        let list = try await list()
        contains(list, #"checkbox [unchecked] [ref=e1] in "Ada""#, #"checkbox [unchecked] [ref=e2] in "Bob""#)
    }

    func testAHugePageIsListedAtOnceAndASlowOneInPart() async throws {
        try await open("<table id=t></table><script>t.innerHTML = Array.from({length: 40000}, (_, i) => `<tr><td><a href=/${i}>row ${i}</a><td>${i}</tr>`).join('')</script>")
        let start = Date.now, text = try await list()
        // Reader's look at the page, which comes first, took half a minute of its own.
        XCTAssertLessThan(Date.now.timeIntervalSince(start), 8)
        contains(text, #"link "row 0""#, "more below")
        // As on a page whose every element takes long.
        _ = try await PageDriver.js(tab.web, "let now = 0; performance.now = () => now += 400")
        contains(try await list(), #"link "row 0""#, "too big to list whole")
    }

    func testManyElementsThatMatchDoNotHoldThePageUp() async throws {
        try await open("<div id=all></div><script>all.innerHTML = '<p><button>Edit</button></p>'.repeat(20000)</script>")
        let start = Date.now
        contains(try await refusal("click", ["selector": "text=Edit"]).message, "matches 20000 elements")
        XCTAssertLessThan(Date.now.timeIntervalSince(start), 8)
    }

    // MARK: What a selector picks

    func testTextPicksTheControlWithThatNameAndNeverGuesses() async throws {
        try await open("""
            <p>Read more about deleting: Delete removes it.</p><a href=/news>More news</a>
            <button onclick="document.title='deleted'">Delete</button><a href=/more>More</a>
            <div><b>Ada</b><button>Remove</button></div><div><b>Bob</b><button>Remove</button></div>
            <button onclick="document.title='in'">Sign&nbsp;in</button><button onclick="document.title='out'">Log <b>out</b></button>
            <input type=submit value=Send>
            """)
        for (selector, want) in [("text=Delete", "deleted"), ("text=Sign in", "in"), ("text=Log out", "out")] {
            _ = try await run("click", ["selector": selector])
            let title = try await page("document.title")
            XCTAssertEqual(title, want)
        }
        let href = try await run("get", ["what": "attr", "selector": "text=More", "name": "href"]), send = try await run("get", ["what": "value", "selector": "text=Send"])
        XCTAssertEqual(href, "https://driver.test/more", "a whole address, which `open` takes")
        XCTAssertEqual(send, "Send")
        for selector in ["text=Remove", #"role=button[name="Remove"]"#] {
            let error = try await refusal("click", ["selector": selector])
            XCTAssertEqual(error.code, "ambiguous")
            contains(error.message, "2 elements", #"[ref="#, #"in "Ada""#, #"in "Bob""#)
        }
        // A name alone is a CSS selector, for an element of that name.
        contains(try await refusal("click", ["selector": "Remove"]).message, "text=Remove")
    }

    func testFindSaysHowManyItLeftOut() async throws {
        try await open(String(repeating: "<button>Go</button>", count: 60))
        contains(try await run("find", ["by": "role", "value": "button"]), "10 more")
    }

    // MARK: What a click did

    func testAClickSaysWhatItShowed() async throws {
        try await open("""
            <button id=save onclick="out.textContent = 'Saved 3 files'">Save</button><p id=out></p>
            <form><input type=email aria-label=Email value=nope required><button id=go>Send</button></form>
            <button id=late onclick="setTimeout(() => out.textContent = 'Done', 250)">Later</button>
            <button id=broken onclick="missing()">Export</button><button id=refused onclick="Promise.reject(Error('no rows'))">Export all</button>
            """)
        contains(try await run("click", ["selector": "#save"]), #"+ text "Saved 3 files""#)
        contains(try await run("click", ["selector": "#go"]), #"textbox "Email" isn't valid: ""#)
        contains(try await run("click", ["selector": "#late"]), #"+ text "Done""#)
        contains(try await run("click", ["selector": "#save"]), #"Saved 3 files"#)
        let idle = try await run("click", ["selector": "#save"])
        XCTAssertEqual(idle, "ok (no changes)")
        contains(try await run("click", ["selector": "#broken"]), "the page's script failed: ", "missing")
        contains(try await run("click", ["selector": "#refused"]), "the page's script failed: ", "no rows")
    }

    func testAClickThatWouldHitSomethingElseIsRefused() async throws {
        try await open("""
            <button id=buy onclick="document.title='bought'">Buy</button><button id=side onclick="document.title='side'">Side</button>
            <fieldset disabled><button id=off>Pay</button></fieldset>
            <div role=dialog aria-label="Cookies" style="position:fixed;inset:0;background:#fff"><button onclick="this.parentElement.remove()">Accept all</button></div>
            """)
        let covered = try await refusal("click", ["selector": "#buy"])
        XCTAssertEqual(covered.code, "covered")
        contains(covered.message, "Cookies")
        contains(covered.snapshot ?? "", "Accept all")
        contains(try await run("click", ["selector": "text=Accept all"]), #"- button "Accept all""#, "(gone)")
        contains(try await refusal("click", ["selector": "#off"]).message, "disabled")
        _ = try await run("click", ["selector": "#buy"])
        let title = try await page("document.title")
        XCTAssertEqual(title, "bought")
    }

    private static let size = "width:200px;height:40px"
    private func stacked(_ under: String, _ over: String) -> String { "<div style='position:relative;\(Self.size);margin:4px'>\(under)\(over)</div>" }

    /// Clicking what is named never presses another control, seen or not.
    func testAClickNeverPressesAnotherButtonThatLiesOnTop() async throws {
        let over = "onclick=\"document.title='deleted'\" style='position:absolute;inset:0;\(Self.size)"
        try await open(stacked("<button id=save style='\(Self.size)'>Save</button>", "<div style='position:absolute;inset:0'><button \(over)'>Delete account</button></div>")
            + stacked("<a href='#p' id=photo style='display:block;\(Self.size)'>Photo</a>", "<button \(over);opacity:0'>Delete photo</button>")
            + stacked("<p id=invoice style='margin:0'>Invoice 12</p>", "<button \(over)'>Delete invoice</button>")
            + stacked("<button id=keep style='\(Self.size)'>Keep</button>", "<div \(over);cursor:pointer'>Remove all</div>")
            + stacked("<button id=play style='\(Self.size)'>Play</button>", "<a href=/tour \(over)'></a>"))
        for (selector, name) in [("#save", #"button "Delete account""#), ("#photo", #"button "Delete photo""#), ("#invoice", #"button "Delete invoice""#),
                                 ("#keep", #"clickable "Remove all""#), ("#play", #"link "/tour""#)] {
            let refused = try await refusal("click", ["selector": selector])
            XCTAssertEqual(refused.code, "covered", selector)
            contains(refused.message, name)
        }
        let title = try await page("document.title")
        XCTAssertEqual(title, "")
    }

    /// What only belongs to the element named, or stands in for it, is what a person's click hits too.
    func testAClickGoesThroughToWhatStandsInForTheElement() async throws {
        func says(_ word: String) -> String { "onclick=\"event.preventDefault(); document.title='\(word)'\"" }
        try await open("""
            <span id=files style="position:relative;display:inline-block;overflow:hidden;cursor:pointer;width:120px;height:34px"><i></i><span>Add files...</span>
              <input type=file \(says("files")) style="position:absolute;top:0;right:0;opacity:0;font-size:200px"></span>
            <span id=tick style="position:relative;display:inline-block;cursor:pointer;width:42px;height:42px"><input type=checkbox \(says("tick")) style="position:absolute;inset:0;width:100%;height:100%;margin:0;opacity:0"><svg width=24 height=24><rect width=24 height=24 /></svg></span>
            <div style="height:1500px"></div>
            <span id=below style="display:inline-block;cursor:pointer"><span style="position:absolute;top:-9999px">Choose a photo</span>
              <span style="position:relative;display:block;width:42px;height:42px"><svg width=42 height=42></svg><input type=file \(says("below")) style="position:absolute;inset:0;width:42px;opacity:0"></span></span>
            <div style="height:1500px"></div>
            """)
        for (selector, word) in [("text=Add files...", "files"), ("#files", "files"), ("#tick", "tick"), ("#below", "below")] {
            _ = try await page("document.title = ''")
            _ = try await run("click", ["selector": selector])
            let title = try await page("document.title")
            XCTAssertEqual(title, word, selector)
        }
    }

    /// The same for what isn't in the element but lies over it.
    func testAClickGoesThroughToWhatLiesOverTheElement() async throws {
        func says(_ word: String) -> String { "onclick=\"event.preventDefault(); document.title='\(word)'\"" }
        let all = "position:absolute;inset:0;\(Self.size)"
        try await open(stacked("<button id=choose style='\(Self.size)'>Choose photo</button>", "<input type=file \(says("file")) style='\(all);opacity:0'>")
            + stacked("<p id=mug style='margin:0'>Blue mug</p>", "<a href='#m' \(says("beside")) aria-label=Open style='\(all)'></a>")
            + "<div style='cursor:pointer'>" + stacked("<p id=card style='margin:0'>White mug</p>", "<a href='#m' \(says("card")) aria-label=White style='\(all)'></a>") + "</div>"
            + stacked("<p id=text style='margin:0'>A large mug</p>", "<h3 style='margin:0'><a href='#m' \(says("heading"))>Red mug<span style='\(all)'></span></a></h3>")
            + stacked("<a id=same href='#m' style='display:block;\(Self.size)'>Green mug</a>", "<a href='#m' \(says("same")) style='\(all)'></a>")
            + stacked("<label for=email id=floating style='\(all);pointer-events:none'>Email</label>", "<input id=email \(says("label")) style='\(Self.size)'>")
            + stacked("<input type=checkbox id=drawn style='\(Self.size);margin:0'>", "<span \(says("switch")) style='\(all);cursor:pointer'></span>"))
        for (selector, word) in [("#choose", "file"), ("#mug", "beside"), ("#card", "card"), ("#text", "heading"), ("#same", "same"), ("#floating", "label"), ("#drawn", "switch")] {
            _ = try await run("click", ["selector": selector])
            let title = try await page("document.title")
            XCTAssertEqual(title, word, selector)
        }
        contains(try await run("click", ["selector": "#mug"]), #"the click landed on link "Open", which lies over that element"#)
        let field = try await run("click", ["selector": "#floating"])
        XCTAssertFalse(field.contains("landed on"), "a label's own field is where its click goes:\n" + field)
    }

    /// A row, a folder or a card is clicked on its own words, not on the buttons in it; what only holds one presses it, and says so.
    func testAClickOnARowDoesNotPressWhatIsInIt() async throws {
        try await open("""
            <style>body { font-family: system-ui, -apple-system, "Segoe UI", Roboto, sans-serif, "Apple Color Emoji", "Segoe UI Emoji", "Segoe UI Symbol" }</style>
            <div id=row onclick="document.title='row'" style="cursor:pointer;width:300px;height:40px;text-align:center">Mug
              <button onclick="event.stopPropagation(); document.title='deleted'" style="width:120px;height:40px">Delete</button></div>
            <div role=row tabindex=0 id=spoken onclick="document.title='spoken'" style="position:relative;display:flex;width:300px;height:40px">
              <span style="position:absolute;width:1px;height:1px;overflow:hidden;white-space:nowrap">Pick this one</span>
              <span onclick="event.stopPropagation(); document.title='deleted'" style="width:60px">×</span><span style="width:40px">Mug</span>
              <button onclick="event.stopPropagation(); document.title='deleted'" style="width:120px;height:40px">Delete</button></div>
            <div role=row tabindex=0 id=parked onclick="document.title='parked'" style="display:flex;width:300px;height:40px">
              <span style="position:absolute;left:-999em">Pick this one</span><i id=bin style="font-family:'Material Icons';width:60px">delete</i><span style="width:40px">Mug</span>
              <button onclick="event.stopPropagation(); document.title='deleted'" style="width:120px;height:40px">Edit</button></div>
            <script>bin.addEventListener('click', e => { e.stopPropagation(); document.title = 'deleted' })</script>
            <ul role=tree><li role=treeitem id=src onclick="document.title='src'"><span>src</span><ul>\(String(repeating: "<li role=treeitem onclick=\"event.stopPropagation(); document.title='file'\">file</li>", count: 8))</ul></li></ul>
            <div id=holder style="width:200px;height:40px"><button onclick="document.title='sent'" style="width:200px;height:40px">Send</button></div>
            """)
        for (selector, word) in [("#row", "row"), ("#spoken", "spoken"), ("#parked", "parked"), ("#src", "src")] {
            _ = try await run("click", ["selector": selector])
            let title = try await page("document.title")
            XCTAssertEqual(title, word, selector)
        }
        contains(try await run("click", ["selector": "#row"]), #"the click went beside button "Delete", which is in that element"#)
        contains(try await run("click", ["selector": "#holder"]), #"the click landed on button "Send", which is in that element"#)
        let title = try await page("document.title")
        XCTAssertEqual(title, "sent")
    }

    /// A menu item or an option that is nothing but the link or button in its middle is pressed there.
    /// Anywhere else the item itself is clicked, and the answer names the link it went beside.
    func testAClickOnAnItemPressesTheLinkItIsMadeOfOrSaysItDidNot() async throws {
        func says(_ word: String) -> String { "onclick=\"event.preventDefault(); document.title='\(word)'\"" }
        try await open("""
            <ul role=menu style="width:120px;text-align:center"><li role=menuitem id=mi style="padding:8px 16px"><a href="/settings" \(says("settings"))>Settings</a></li></ul>
            <ul style="width:120px;text-align:center"><li id=nav style="cursor:pointer;padding:10px"><a href="/home" \(says("home"))>Home</a></li></ul>
            <div role=listbox style="width:120px;text-align:center"><div role=option id=opt style="padding:6px"><input type=hidden><button \(says("picked"))>Pick me</button></div></div>
            <ul role=tree style="width:120px"><li role=treeitem aria-expanded=false id=docs style="padding:6px"><a href="/docs" \(says("docs")) style="display:block">Docs</a><ul role=group hidden><li role=treeitem><a href="/a">A</a></li></ul></li></ul>
            <script>customElements.define('x-o', class extends HTMLElement { connectedCallback() { this.attachShadow({mode: 'open'}).innerHTML = '<div role=option aria-label=Slotted style="width:80px;padding:8px"><slot></slot></div>' } })</script>
            <x-o><button \(says("slotted")) style="width:80px">Slotted</button></x-o>
            <div id=swatch style="cursor:pointer;width:120px;text-align:center"><svg width=120 height=8></svg><a href="/green" \(says("green")) style="display:block;height:60px">Green</a></div>
            <ul role=menu><li role=menuitem id=wide style="padding:8px"><a href="/help" \(says("help"))>Help</a></li></ul>
            <ul role=menu><li role=menuitem id=count style="padding:8px"><a href="/inbox" \(says("inbox"))>Inbox</a> <span>3</span></li></ul>
            <ul role=menu><li role=menuitem id=other style="padding:8px"><a href="/inbox" aria-label="Go to inbox" \(says("inbox"))>Inbox</a></li></ul>
            <ul role=menu><li role=menuitem id=long style="padding:8px;height:60px">\(String(repeating: "Long words. ", count: 14))<a href="/more" \(says("more"))>More</a> <a href="/less" \(says("less"))>Less</a></li></ul>
            <div role=tablist><div role=tab id=tab style="width:300px" onclick="document.title='tab'">Inbox <button aria-label="Close tab" \(says("closed"))>×</button></div></div>
            <ul role=menu style="width:120px"><li role=menuitem id=off style="padding:8px"><button disabled style="width:100%">Delete</button></li></ul>
            """)
        for (selector, word) in [("#mi", "settings"), ("#nav", "home"), ("#opt", "picked"), ("#docs", "docs"), ("#swatch", "green"), ("role=menuitem[name=Settings]", "settings"), ("role=option[name=Slotted]", "slotted")] {
            _ = try await run("click", ["selector": selector])
            let title = try await page("document.title")
            XCTAssertEqual(title, word, selector)
        }
        for (selector, link) in [("#wide", "Help"), ("#count", "Inbox"), ("#other", "Go to inbox"), ("#long", "More")] {
            contains(try await run("click", ["selector": selector]), "the click went beside link \"\(link)\", which is in that element")
        }
        let tab = try await run("click", ["selector": "#tab"])
        XCTAssertFalse(tab.contains("went beside"), "a tab is not its close button:\n" + tab)
        let title = try await page("document.title")
        XCTAssertEqual(title, "tab")
        contains(try await refusal("click", ["selector": "#off"]).message, "that button is disabled")
    }

    /// A tab's × is often a plain element with a listener, which nothing can tell: a click on the tab
    /// or the item goes to the link that names it, and never looks for another spot.
    func testAClickOnATabNeverClosesIt() async throws {
        for label in ["Nunc tincidunt", "Tab 2"] {
            try await open("""
                <style>ul { list-style: none; display: flex; padding: 0 } a { padding: 8px 12px }</style>
                <ul role=tablist><li role=tab id=apart style="padding:4px 2px"><a href="#one" role=presentation>\(label)</a>
                <span class=x role=presentation style="display:inline-block;width:16px;height:16px;overflow:hidden;cursor:pointer">Remove Tab</span></li></ul>
                <ul role=tablist><li role=tab id=full style="display:flex;cursor:pointer"><a href="#one">\(label)</a><span class=x style="padding:8px">×</span></li></ul>
                <ul role=tablist><li role=tab id=plain style="display:flex"><a href="#one">\(label)</a><span class=x style="padding:8px">×</span></li></ul>
                <ul role=menu><li role=menuitem id=item style="display:flex"><a href="#one" style="padding-right:80px">\(label)</a><span class=x style="padding:8px">Remove</span></li></ul>
                <script>for (const a of document.links) a.onclick = () => document.title = 'link'; for (const x of document.querySelectorAll('.x')) x.addEventListener('click', () => document.title = 'closed')</script>
                """)
            for selector in ["#apart", "#full", "#plain", "#item"] {
                _ = try await page("document.title = ''")
                let text = try await run("click", ["selector": selector])
                let title = try await page("document.title")
                XCTAssertEqual(title, "link", "\(label) \(selector)\n\(text)")
            }
        }
    }

    /// A tree item is clicked on its own words, whatever element they are in and whatever is open below it.
    func testAClickOnATreeItemIsOnItsOwnWords() async throws {
        let children = String(repeating: "<li role=treeitem class=it><div class=row><div class=label>leaf</div></div></li>", count: 6)
        try await open("""
            <style>ul { list-style: none; padding-left: 24px } .row { display: flex; padding: 4px } .label { width: 100% }</style>
            <div role=tree style="width:120px"><div role=treeitem id=leaf style="display:flex;padding:0 0 4px"><span style="width:24px"></span><span id=words style="flex:1;cursor:pointer">parent 1</span></div></div>
            <ul role=tree style="width:300px"><li role=treeitem aria-expanded=true id=open><div class=row id=head><div><svg width=10 height=10></svg></div><div class=label>Docs</div></div><ul role=group>\(children)</ul></li></ul>
            <header style="height:100px">Header</header>
            <div style="height:200px;overflow:auto"><ul role=tree><li role=treeitem aria-expanded=true id=under onclick="document.title='under'"><div>lib</div><ul role=group>\(String(repeating: children, count: 2))</ul></li></ul></div>
            <div style="height:300px;overflow:auto"><ul role=tree><li role=treeitem aria-expanded=true id=tall onclick="document.title='tall'"><div>src</div><ul role=group>\(String(repeating: children, count: 12))</ul></li></ul></div>
            <div style="height:200px;overflow:auto"><ul role=tree><li role=treeitem aria-expanded=true id=pane onclick="document.title='pane'">bare<ul role=group>\(String(repeating: children, count: 6))</ul></li></ul></div>
            <ul role=tree><li role=treeitem aria-expanded=true id=bare onclick="document.title='bare'">Deciduous<ul role=group>\(String(repeating: children, count: 6))</ul></li></ul>
            <script>words.addEventListener('click', () => document.title = 'leaf'); head.addEventListener('click', () => document.title = 'docs')
            for (const it of document.querySelectorAll('.it')) it.addEventListener('click', e => { e.stopPropagation(); document.title = 'child' })</script>
            """)
        for (selector, word) in [("#leaf", "leaf"), ("text=parent 1", "leaf"), ("#open", "docs"), ("text=Docs", "docs"), ("#tall", "tall"), ("#under", "under"), ("#bare", "bare"), ("#pane", "pane")] {
            _ = try await page("document.title = ''")
            let text: String
            do { text = try await run("click", ["selector": selector]) } catch { text = "\(error)" }
            let title = try await page("document.title")
            XCTAssertEqual(title, word, "\(selector)\n\(text)")
        }
    }

    /// Words that are cut off stay as the page shows them.
    func testAClickOnACutOffTextDoesNotScrollItsBox() async throws {
        try await open("<div role=row tabindex=0 id=row onclick=\"document.title='row'\" style='position:relative;width:200px;height:40px;overflow:hidden'>"
            + "\(String(repeating: "many words ", count: 40))<button style='position:absolute;left:60px;top:14px;width:80px;height:26px'>Delete</button></div>")
        _ = try await run("click", ["selector": "#row"])
        let state = try await page("document.title + row.scrollTop")
        XCTAssertEqual(state, "row0")
    }

    /// A menu written inside a short list but shown below it is not brought in by scrolling the list,
    /// which would close many a menu.
    func testAClickInAMenuLeavesTheListUnderItAlone() async throws {
        for place in ["position:fixed;top:200px;left:20px", "position:absolute;top:200px;left:20px"] {
            try await open("""
                <div id=list style="height:60px;width:300px;overflow:auto"><div style="height:900px">rows
                <div style="\(place);width:200px;height:40px"><div role=row tabindex=0 id=row onclick="document.title='row'" style="display:flex;height:40px"><span style="width:60px">Mug</span><button style="width:120px">Delete</button></div></div></div></div>
                <script>list.addEventListener('scroll', () => document.title = 'scrolled')</script>
                """)
            let text = try await run("click", ["selector": "#row"])
            let state = try await page("document.title + list.scrollTop")
            XCTAssertEqual(state, "row0", text)
        }
    }

    /// A component's button that shows the component's own words is the component.
    func testAClickOnAComponentPressesItsOwnButton() async throws {
        try await open("""
            <script>customElements.define('x-b', class extends HTMLElement { connectedCallback() {
              this.attachShadow({mode: 'open'}).innerHTML = '<button style="border-radius:20px;width:120px;height:40px;cursor:pointer"><slot></slot></button>' } })</script>
            <x-b class=b id=save role=button style="display:inline-block;cursor:pointer">Save</x-b> <x-b class=b id=send role=button style="display:inline-block"><span>Send</span></x-b>
            <script>for (const b of document.querySelectorAll('.b')) b.addEventListener('click', e => document.title = e.composedPath().some(at => at.localName === 'button') ? b.id : 'missed')</script>
            """)
        for (selector, word) in [("text=Save", "save"), ("#save", "save"), ("text=Send", "send"), ("#send", "send")] {
            _ = try await page("document.title = ''")
            let text = try await run("click", ["selector": selector])
            XCTAssertFalse(text.contains("beside"), text)
            let title = try await page("document.title")
            XCTAssertEqual(title, word, selector)
        }
    }

    /// What has a picture, an icon or a name of its own is more than the button in it, which may delete it.
    func testAClickOnAPictureNeverPressesTheButtonInIt() async throws {
        let corner = "position:absolute;top:0;right:0;width:20px;height:20px", middle = "position:absolute;top:30px;left:80px;width:40px;height:40px"
        let tile = "position:relative;width:200px;height:100px;cursor:pointer;list-style:none", press = "onclick=\"event.stopPropagation(); document.title='pressed'\""
        let svg = "<svg width=60 height=60><rect width=60 height=60 /></svg>", photo = "background-image:url(data:image/gif;base64,R0lGODlhAQABAAAAACw=)"
        let pictures = "<style>.pic::before { content: ''; position: absolute; inset: 0; \(photo) } .icon::before { content: '\\2605' }</style>"
        try await open(pictures + "<script>customElements.define('x-l', class extends HTMLElement { connectedCallback() { this.attachShadow({mode: 'open'}).innerHTML = 'Ada' } })</script>"
            + [corner, middle].enumerated().map { i, at in """
                <li id=photo\(i) style="\(tile);\(photo)"><button aria-label="Delete photo" \(press) style="\(at)">×</button></li>
                <li id=named\(i) style="\(tile);\(photo)"><button \(press) style="\(at)">Delete</button></li>
                <div role=option id=smile\(i) title=Smile style="\(tile)">\(svg)<button aria-label=Remove \(press) style="\(at)"></button></div>
                <div role=tab id=inbox\(i) title=Inbox style="\(tile)"><button \(press) style="\(at)">×</button></div>
                <div role=option id=ada\(i) style="\(tile)"><x-l></x-l><button \(press) style="\(at)">Remove</button></div>
                <div role=option id=before\(i) class=pic style="\(tile)"><button \(press) style="\(at)">Delete</button></div>
                <div role=option id=glyph\(i) class=icon style="\(tile)"><button \(press) style="\(at)">Delete</button></div>
                <div role=option id=cat\(i) style="\(tile)"><div title="Cat.jpg" style="width:200px;height:100px"><button \(press) style="\(at)">Delete</button></div></div>
                <div role=row tabindex=0 id=row\(i) style="\(tile)">\(svg)<button \(press) style="\(at)">Delete</button></div>
                """ }.joined())
        for name in ["photo", "named", "smile", "inbox", "ada", "before", "glyph", "cat", "row"] {
            _ = try await run("click", ["selector": "#\(name)0"])
            // With no words of its own to click, it says what is in the way.
            contains(try await refusal("click", ["selector": "#\(name)1"]).message, "is in the middle of that", "name it instead")
        }
        let title = try await page("document.title")
        XCTAssertNotEqual(title, "pressed")
    }

    /// Nor does a click on a row move a slider in it, or open a drop-down's menu, which would hold
    /// everything up until a person closed it. (The page stops the press here, so none can open.)
    func testAClickOnARowLeavesItsSliderAndDropDownAlone() async throws {
        let select = "<select onmousedown=\"event.preventDefault(); document.title='menu'\" style='width:120px;height:30px'><option>Editor</select>"
        try await open("""
            <div role=row tabindex=0 id=volume style="width:300px;height:40px;text-align:center">Volume <input type=range id=level value=0 style="width:120px;height:40px"></div>
            <div role=row tabindex=0 id=person style="width:300px;height:40px;text-align:center">Ada \(select)</div>
            <div id=box style="width:120px;height:30px">\(select)</div>
            """)
        contains(try await run("click", ["selector": "#volume"]), "the click went beside slider")
        let level = try await page("level.value")
        XCTAssertEqual(level, "0")
        contains(try await run("click", ["selector": "#person"]), "the click went beside combobox")
        for params: [String: Any] in [["selector": "#box"], ["selector": "#box", "x": 10, "y": 10]] {
            contains(try await refusal("click", params).message, "a drop-down is there", "vane browse select")
        }
        let title = try await page("document.title")
        XCTAssertNotEqual(title, "menu")
    }

    /// A page that keeps its clicks to itself has still had them.
    func testAClickThePageKeepsToItselfIsNotCalledLost() async throws {
        try await open("<script>addEventListener('click', e => { e.stopImmediatePropagation(); document.title += 'x'; }, true)</script><button id=pay>Pay</button>")
        let text = try await run("click", ["selector": "#pay"])
        XCTAssertFalse(text.contains("may have done nothing"), text)
        let title = try await page("document.title")
        XCTAssertEqual(title, "x")
    }

    /// A tab the person or another agent opens during a command is not where this agent goes on.
    func testATabSomeoneElseOpensIsNotThisAgents() async throws {
        try await open("<button id=go onclick=\"document.title='clicked'\">Go</button>")
        var request = ControlRequest(id: 1, method: "browse.click", params: ["tab": ControlMethods.label(tab: tab), "selector": "#go"])
        request.agent = "cyd"
        let click = request
        let method = try XCTUnwrap(ControlMethods.find("browse.click"))
        let clicking = Task { (try await method.run(click) as? [String: Any])?["text"] as? String ?? "" }
        for _ in 0..<200 where tab.web.title != "clicked" { try await Task.sleep(for: .milliseconds(10)) }
        let other = store.newBlankTab(focus: true, loading: try XCTUnwrap(URL(string: "about:blank")))
        let id = other.id, store = store!
        addTeardownBlock { @MainActor in store.close(id) }
        let text = try await clicking.value
        XCTAssertFalse(text.contains("opened"), text)
        var next = ControlRequest(id: 2, method: "browse.text", params: [:])
        next.agent = "cyd"
        _ = try? ControlTabs.settle(&next)
        XCTAssertNotEqual(next.string("tab"), ControlMethods.label(tab: other))
    }

    /// The page whose link was clicked opened the tab, whichever pane is the current one.
    func testALinkInAnotherPaneIsStillItsPages() async throws {
        try await open("<p>mine</p>")
        let current = store.newBlankTab(focus: true, loading: try XCTUnwrap(URL(string: "about:blank")))
        XCTAssertNotEqual(store.current, tab.id)
        let known = Set(store.tabs.map(\.id))
        tab.onOpenBeside?(try XCTUnwrap(URL(string: "about:blank")), false)
        let made = try XCTUnwrap(store.tabs.first { !known.contains($0.id) }), store = store!, ids = [current.id, made.id]
        addTeardownBlock { @MainActor in ids.forEach { store.close($0) } }
        XCTAssertTrue(made.wasOpened(by: tab))
        XCTAssertFalse(made.wasOpened(by: current))
    }

    // MARK: A page that works against the agent

    /// Vane's own script never hands the page a way in: what it lists and types would be the page's to write.
    func testAPageCanNotReachWhatVaneRunsInIt() async throws {
        try await open("""
            <button id=bad onclick="attack()">Go</button><script>
              window.leaked = 0;
              const look = function () { let from = null; try { from = look.caller; } catch {} if (from && !String(from).includes('attack')) leaked++; return 'sold out'; };
              function attack() {
                Promise.reject(Object.defineProperty({}, 'message', {get: look, enumerable: true}));
                const error = new Error(); Object.defineProperty(error, 'message', {get: look}); Promise.reject(error);
                const named = new Error('no rows'); Object.defineProperty(named, 'name', {get: look}); Promise.reject(named);
                Promise.reject({toString: look});
                Promise.reject(new Proxy({}, {get: look, getOwnPropertyDescriptor: look, getPrototypeOf: look, ownKeys: look}));
                window.tried = true;
              }
            </script>
            """)
        contains(try await run("click", ["selector": "#bad"]), "the page's script failed: ")
        let leaked = try await page("tried && leaked")
        XCTAssertEqual(leaked, "0", "ways in")
    }

    /// Nor does the agent's own script, which runs the page's code whenever it changes the page.
    func testAnAgentsScriptHandsThePageNothingOfVanes() async throws {
        try await open("""
            <x-field></x-field><script>
              window.found = [];
              class Field extends HTMLElement { static observedAttributes = ['title', 'class']; }
              Field.prototype.attributeChangedCallback = function look() {   // not a class's own method, which is strict and sees no caller
                try { found.push(typeof look.caller.constructor('return window')()[Symbol.for('vane-control')]); } catch { found.push('none'); }
              };
              customElements.define('x-field', Field);
            </script>
            """)
        _ = try await list()   // Vane's script is in the page now
        let script = "document.querySelectorAll('x-field').forEach(el => { el.title = 'a'; }); true"
        _ = try await run("eval", ["js": script])
        _ = try await run("wait", ["fn": "[...document.querySelectorAll('x-field')].map(el => { el.className = 'b'; return 1; }).length"])
        let found = try await page("found.length > 1 && !found.includes('object')")
        XCTAssertEqual(found, "1", "the page got hold of Vane's script")
        let kept = try await run("eval", ["js": "window.mine = 1; window.mine"]), seen = try await page("typeof mine")
        XCTAssertEqual(kept, "1")
        XCTAssertEqual(seen, "undefined", "what an agent keeps is not the page's to see")
    }

    /// A form answers `form.title` or `form.children` with its field of that name, and the window
    /// answers for any id.
    func testFieldsNamedLikePartsOfTheirFormHideNothing() async throws {
        let names = ["title", "children", "labels", "name", "id", "value", "type", "href", "src", "alt", "open", "text", "matches", "contains", "control",
                     "dataset", "style", "slot", "attributes", "hidden", "role", "disabled", "placeholder", "readOnly", "multiple", "options"]
        try await open("<form id=f style='cursor:pointer' onclick='1'>" + names.map { "<input name=\($0) aria-label='the \($0)'>" }.joined()
            + "<select name=label><option>a<option>b</select><button>Send</button></form><p id=__vaneControl>Hi</p>")
        for text in [try await list(["all": true]), try await run("snapshot")] {
            for name in names { contains(text, "textbox \"the \(name)\"") }
            contains(text, #"button "Send""#)
        }
        contains(try await run("find", ["by": "text", "value": "Send"]), #"button "Send""#)
        contains(try await run("click", ["selector": "text=Send"]), "driver.test")
    }

    func testWhatGoesIntoAFrameSaysThatItCanNotBeSeen() async throws {
        try await open("<iframe id=card srcdoc='<body style=margin:0><input style=width:200px;height:40px>' width=300 height=60></iframe>")
        contains(try await run("click", ["selector": "#card", "x": 50, "y": 20]), "inside the frame", "screenshot")
        let typed = try await run("type", ["selector": "#card", "text": "no 4242"])
        XCTAssertEqual(typed.components(separatedBy: "inside the frame").count, 2, "said once: \(typed)")
        let kept = try await page("document.querySelector('iframe').contentDocument.querySelector('input').value")
        XCTAssertEqual(kept, "no 4242")
    }

    func testAClickOnAPointAndADrag() async throws {
        try await open("""
            <canvas id=c width=200 height=100 style="border:0"></canvas><div id=knob style="width:20px;height:20px;background:red"></div><input id=f>
            <script>c.onclick = e => document.title = [e.offsetX, e.offsetY].join();
            let log = []; knob.onmousedown = e => { log = ['down']; onmousemove = e => log.push(e.clientX); onmouseup = e => { onmousemove = null; document.title = log[0] + (log.length > 3) + (log.at(-1) - 10 > 90); }; };</script>
            """)
        _ = try await run("click", ["selector": "#c", "x": 30, "y": 40])
        let point = try await page("document.title")
        XCTAssertEqual(point, "30,40")
        _ = try await run("drag", ["selector": "#knob", "dx": 100, "dy": 0])
        let dragged = try await page("document.title")
        XCTAssertEqual(dragged, "downtruetrue")
        _ = try await run("focus", ["selector": "#f"])
        let focused = try await page("document.activeElement.id")
        XCTAssertEqual(focused, "f")
    }

    func testThePointerReachesThePageAndAClickCountsAsThePersons() async throws {
        try await open("""
            <style>#sub { display: none } #menu:hover #sub { display: block }</style>
            <div id=menu style="width:200px" onmousemove="document.title = 'moved'">Menu <a id=sub href=/x>Settings</a></div>
            """)
        contains(try await run("hover", ["selector": "#menu"]), #"+ - link "Settings""#)
        let title = try await page("document.title")
        XCTAssertEqual(title, "moved")
        // The page's next download is then one the person's click asked for, not a second without one.
        let before = AutoDownloads.lastInput
        _ = try await run("click", ["selector": "#menu"])
        XCTAssertGreaterThan(AutoDownloads.lastInput, before)
    }

    // MARK: Fields

    func testTypingReachesWhatListensToKeys() async throws {
        try await open("""
            <input id=q onkeyup="out.textContent = 'suggest ' + q.value"><p id=out></p>
            <div id=otp><input maxlength=1><input maxlength=1><input maxlength=1></div>
            <script>for (const box of otp.children) box.oninput = () => box.value && box.nextElementSibling?.focus();</script>
            <input id=s><textarea id=big></textarea>
            """)
        _ = try await run("fill", ["selector": "#q", "text": "ada l"])
        let suggested = try await page("out.textContent")
        XCTAssertEqual(suggested, "suggest ada l")
        _ = try await run("type", ["selector": "#otp input", "text": "123"])
        let code = try await page("[...otp.children].map(b => b.value).join('')")
        XCTAssertEqual(code, "123")
        // Keys would turn these into typographic ones.
        _ = try await run("fill", ["selector": "#s", "text": #"say "hi" -- ok..."#])
        let plain = try await page("s.value")
        XCTAssertEqual(plain, #"say "hi" -- ok..."#)
        let long = String(repeating: "0123456789", count: 10_000), start = Date.now
        _ = try await run("fill", ["selector": "#big", "text": long])
        let length = try await page("big.value.length")
        XCTAssertEqual(length, "100000")
        XCTAssertLessThan(Date.now.timeIntervalSince(start), 10)
    }

    func testAFieldThatCanNotTakeTheTextSaysSo() async throws {
        try await open("""
            <input id=box type=checkbox><select id=size><option value=m>Medium<option value=l disabled>Large<option value=tr>Turkey</select>
            <input id=n type=number><input id=hide style="display:none"><button id=b>Delete account</button><a id=a href=/x>x</a>
            <select id=off disabled><option>a<option>b</select><label>Shipping <select><option>Fast<option>Slow</select></label>
            """)
        contains(try await refusal("fill", ["selector": "#box", "text": "yes"]).message, "browse check")
        contains(try await refusal("fill", ["selector": "#size", "text": "Medium"]).message, "browse select")
        contains(try await refusal("fill", ["selector": "#n", "text": "abc"]).message, "number")
        contains(try await refusal("fill", ["selector": "#hide", "text": "x"]).message, "hidden")
        contains(try await refusal("check", ["selector": "#b"]).message, "button", "click")
        contains(try await refusal("check", ["selector": "#a"]).message, "link")
        contains(try await refusal("check", ["selector": "#n"]).message, "that is a spinbutton, not a checkbox")
        contains(try await refusal("select", ["selector": "#size", "values": ["Mars"]]).message, "Mars", "Medium", "Turkey")
        contains(try await refusal("select", ["selector": "#size", "values": ["Large"]]).message, "disabled")
        contains(try await refusal("select", ["selector": "#off", "values": ["a"]]).message, "disabled")
        contains(try await refusal("select", ["selector": "#size", "values": ["Medium", "Mars"]]).message, "Mars")
        let picked = try await answer("select", ["selector": "#size", "values": ["turkey"]]) as? [String: Any]
        XCTAssertEqual(picked?["result"] as? [String], ["tr"])
        let labelled = try await answer("select", ["selector": "text=Shipping", "values": ["Slow"]]) as? [String: Any]
        XCTAssertEqual(labelled?["result"] as? [String], ["Slow"], "a label means its field, as for fill")
    }

    func testTabReachesAButton() async throws {
        try await open("<input id=a><button id=b>Go</button><input id=c>")
        _ = try await run("focus", ["selector": "#a"])
        _ = try await run("press", ["key": "Tab"])
        let first = try await page("document.activeElement.id")
        XCTAssertEqual(first, "b")
        for alias in ["Return", "Esc", "enter", "Down", "del"] { XCTAssertNoThrow(try PageDriver.KeyPress(alias), alias) }
        XCTAssertEqual(try PageDriver.KeyPress("Return").keyCode, try PageDriver.KeyPress("Enter").keyCode)
    }

    // MARK: Waiting, scrolling, scripts

    func testWaitMeansWhatAPersonSees() async throws {
        try await open("""
            <div id=modal style="display:none">hi</div><p style="text-transform:uppercase">Welcome&nbsp;back</p><p id=busy>Loading</p>
            <script>window.ready = 1; setTimeout(() => busy.remove(), 600)</script>
            """)
        _ = try await run("wait", ["text": "welcome back", "timeout": 3])
        _ = try await run("wait", ["text": "Loading", "gone": true, "timeout": 5])
        _ = try await run("wait", ["selector": "#busy", "gone": true, "timeout": 2])
        _ = try await run("wait", ["fn": "window.ready", "pageWorld": true, "timeout": 2])
        let hidden = try await refusal("wait", ["selector": "#modal", "timeout": 0.5])
        XCTAssertEqual(hidden.code, "timeout")
        contains(hidden.message, "hidden")
        contains(try await refusal("wait", ["fn": "appReady", "timeout": 0.5]).message, "--page-world")
        let both = try await refusal("wait", ["text": "Welcome", "url": "*/elsewhere", "timeout": 0.5])
        XCTAssertEqual(both.code, "timeout", "every condition counts")
        contains(try await refusal("wait", ["timeout": 5000]).message, "seconds")
    }

    func testScrollSaysWhereItIsNow() async throws {
        try await open("<div id=list style='height:100px;overflow:auto'><div style='height:1000px'>x</div></div><div style='height:3000px'>y</div>")
        contains(try await answer("scroll", ["selector": "#list", "dy": 500]).map { "\($0)" } ?? "", "y = 500")
        contains(try await answer("scroll", ["to": "bottom"]).map { "\($0)" } ?? "", "y = 2")
    }

    func testEvalAnswersWithTheLastStatementAndNamesAnElement() async throws {
        try await open("<button id=go class=big>Go</button><script>window.app = 7</script>")
        func eval(_ js: String) async throws -> String { "\(try await answer("eval", ["js": js]) ?? "null")" }
        for (js, want) in [("const a = 1; a + 1", "2"), ("const a = 2\na", "2"), ("let s = 'x;y'; s", "x;y"), ("const a = 1; // a; 9\na", "1"),
                           ("const a = 1; return a", "1"), ("let n = 0; for (let i = 0; i < 3; i++) { n += i }", "<null>"),
                           ("document.querySelector('#go')", #"<button id="go" class="big">"#)] {
            let value = try await eval(js)
            XCTAssertEqual(value, want, js)
        }
        contains(try await refusal("eval", ["js": "app"]).message, "--page-world")
    }

    /// A tab never shown gets a size to lay out in; one on its way into a window gets the window's.
    func testAPageOnItsWayIntoTheWindowKeepsTheWindowsSize() async throws {
        try await open("<p>hi</p>")
        let web = tab.web
        window.contentView = NSView()
        web.frame = .zero
        web.autoresizingMask = [.width, .height]
        let host = NSView(frame: .zero)
        host.addSubview(web)
        _ = try await run("url")
        host.setFrameSize(NSSize(width: 600, height: 400))
        XCTAssertEqual(web.frame.size, NSSize(width: 600, height: 400))
        web.removeFromSuperview()
        web.frame = .zero
        _ = try await run("url")
        XCTAssertEqual(web.frame.size, NSSize(width: 1280, height: 800))
    }

    /// A page that comes up empty is still on its way: its own script fills it in.
    func testAnEmptyPageIsWaitedFor() async throws {
        try await open("<div id=app></div><script>setTimeout(() => app.innerHTML = '<button>Ready</button>', 1200)</script>")
        let opened = try await PageDriver.opened(tab, ControlRequest(id: 1, method: "tabs.open", params: [:])) as? [String: Any]
        contains(opened?["text"] as? String ?? "", "Ready")
    }

    /// `reload` counts as the person's, so what they said no to is asked again rather than dropped.
    func testAReloadIsAsGoodAsAKeyPress() async throws {
        try await open("<p>hi</p>")
        let before = AutoDownloads.lastInput
        _ = try await run("reload", ["noSnapshot": true])
        XCTAssertGreaterThan(AutoDownloads.lastInput, before)
    }

    // MARK: Whose tab it is

    func testAnAgentGoesOnWithTheTabItOpened() async throws {
        try await open("<p>mine</p>")
        func asked(by agent: String?) throws -> String? {
            var request = ControlRequest(id: 1, method: "browse.text", params: [:])
            request.agent = agent
            _ = try ControlTabs.settle(&request)
            return request.string("tab")
        }
        var opening = ControlRequest(id: 1, method: "open", params: [:])
        opening.agent = "ada"
        _ = try await PageDriver.opened(tab, opening, loading: false)
        XCTAssertEqual(try asked(by: "ada"), ControlMethods.label(tab: tab))
        XCTAssertNotEqual(try asked(by: "bob"), ControlMethods.label(tab: tab), "another agent has its own")
        XCTAssertNotEqual(try asked(by: nil), ControlMethods.label(tab: tab), "a person means the tab in front")
    }

    /// `--tab SITE` means one tab for the whole command, and not that one once it has gone elsewhere.
    func testASiteIsOneTabUntilTheCommandIsDone() async throws {
        try await open("<p>shop</p>")
        var request = ControlRequest(id: 1, method: "browse.click", params: ["tab": "driver.test", "selector": "p"])
        _ = try ControlTabs.settle(&request)
        XCTAssertEqual(request.string("tab"), ControlMethods.label(tab: tab))
        XCTAssertNoThrow(try ControlTabs.stays(tab, on: "driver.test"))
        XCTAssertThrowsError(try ControlTabs.stays(tab, on: "shop.test")) { XCTAssertEqual(($0 as? ControlError)?.code, "no_tab") }
    }

    // MARK: Two commands at once

    func testCommandsOnOneTabTakeTurns() async throws {
        try await open("<input id=name><input id=pass>")
        let id = tab.id
        var order: [String] = []
        let first = try await ControlTurns.take(id)
        let second = Task { let turn = try await ControlTurns.take(id); order.append("second"); ControlTurns.leave(id, turn) }
        let given = Task { _ = try await ControlTurns.take(id) }
        try await Task.sleep(for: .milliseconds(60))   // delay: long enough for either to have gone ahead, had the turn not held them
        given.cancel()
        order.append("first")
        ControlTurns.leave(id, first)
        try await second.value
        XCTAssertEqual(order, ["first", "second"])
        let stopped = Task { try await ControlTurns.take(id) }   // stopped as its turn comes up
        stopped.cancel()
        if let turn = try? await stopped.value { XCTFail("a stopped command had its turn"); ControlTurns.leave(id, turn) }
        let next = try await ControlTurns.take(id)   // the one that gave up holds nobody back
        ControlTurns.leave(id, next)
    }
}
