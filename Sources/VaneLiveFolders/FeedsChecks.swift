import Foundation
import vane

// `vane selfcheck`'s feed folder checks: parsing, discovery and the cap, with no network.
extension Feeds {
    package static func check() -> [(String, Bool)] {
        var out: [(String, Bool)] = []
        func assert(_ name: String, _ ok: Bool) { out.append((name, ok)) }
        func xml(_ s: String) -> Data { Data(s.utf8) }

        let rss = parse(xml("""
        <?xml version="1.0"?><rss version="2.0"><channel><title>Ex Blog</title><link>https://ex.com/</link>
        <item><title>One</title><link>https://ex.com/1</link><pubDate>Mon, 14 Dec 2026 10:00:00 GMT</pubDate></item>
        <item><title>A &amp; B</title><link>https://ex.com/2</link></item>
        </channel></rss>
        """))
        assert("an RSS feed parses to its entries",
               rss?.title == "Ex Blog" && rss?.entries.map(\.url) == ["https://ex.com/1", "https://ex.com/2"])
        assert("…with entities decoded in titles", rss?.entries.last?.title == "A & B")
        assert("…and a date read", rss?.entries.first?.date != nil)

        let atom = parse(xml("""
        <feed xmlns="http://www.w3.org/2005/Atom"><title>Atom Ex</title>
        <link rel="self" href="https://ex.com/feed.atom"/><link href="https://ex.com/"/>
        <entry><title type="html"><![CDATA[C & D]]></title>
        <link rel="replies" href="https://ex.com/a#comments"/>
        <link rel="alternate" href="https://ex.com/a"/>
        <link rel="self" href="https://ex.com/a.atom"/>
        <updated>2026-12-14T10:00:00Z</updated></entry></feed>
        """))
        assert("an Atom entry is its alternate link, not self or replies",
               atom?.entries.map(\.url) == ["https://ex.com/a"])
        assert("…with CDATA titles read as text", atom?.entries.first?.title == "C & D")
        assert("…and the feed's site is its rel-less link", atom?.site == "https://ex.com/")

        let rdf = parse(xml("""
        <rdf:RDF xmlns:rdf="http://www.w3.org/1999/02/22-rdf-syntax-ns#" xmlns="http://purl.org/rss/1.0/">
        <channel><title>RDF Ex</title><link>https://ex.com/</link></channel>
        <item><title>R</title><link>https://ex.com/r</link></item></rdf:RDF>
        """))
        assert("an RSS 1.0 (RDF) feed parses", rdf?.entries.map(\.url) == ["https://ex.com/r"])

        let podcast = parse(xml("""
        <rss version="2.0"><channel><title>Pod</title><link>https://pod.com/</link>
        <item><title>E1</title><link>https://pod.com/</link><enclosure url="https://cdn.pod.com/e1.mp3" type="audio/mpeg"/></item>
        <item><title>E2</title><link>https://pod.com/</link><enclosure url="https://cdn.pod.com/e2.mp3" type="audio/mpeg"/></item>
        </channel></rss>
        """))
        assert("podcast episodes sharing the show page become their own files",
               podcast?.entries.map(\.url) == ["https://cdn.pod.com/e1.mp3", "https://cdn.pod.com/e2.mp3"])

        let twice = parse(xml("""
        <rss version="2.0"><channel><title>News</title>
        <item><title>A</title><link>https://ex.com/a</link><enclosure url="https://ex.com/a.jpg" type="image/jpeg"/></item>
        <item><title>A</title><link>https://ex.com/a</link><enclosure url="https://ex.com/small.jpg" type="image/jpeg"/></item>
        </channel></rss>
        """))
        assert("an article listed twice opens the article, not its picture",
               twice?.entries.map(\.url) == ["https://ex.com/a", "https://ex.com/a"])

        let photos = parse(xml("""
        <rss version="2.0"><channel><title>Photos</title><link>https://ex.com</link>
        <item><description>A</description><link>https://ex.com/all</link><enclosure url="https://ex.com/a.jpg" type="image/jpeg"/></item>
        <item><description>B</description><link>https://ex.com/all</link><enclosure url="https://ex.com/b.jpg" type="image/jpeg"/></item>
        <item><description>B</description><link>https://ex.com/all</link><enclosure url="https://ex.com/c.jpg" type="image/jpeg"/></item>
        <item><title>D</title><link>https://ex.com</link><enclosure url="https://ex.com/d.jpg" type="image/jpeg"/></item>
        <item><title>D</title><link>https://ex.com</link><enclosure url="https://ex.com/e.jpg" type="image/jpeg"/></item>
        </channel></rss>
        """))
        assert("photos sharing one page open as their own pictures",
               photos?.entries.map(\.url) == ["a", "b", "c", "d", "e"].map { "https://ex.com/\($0).jpg" })

        let hostile = parse(xml("""
        <rss version="2.0"><channel><title>H</title>
        <item><title>x</title><link>javascript:alert(1)</link></item>
        <item><title>y</title><link>file:///etc/passwd</link></item>
        <item><title>z</title><link>https://ok.com/z</link></item>
        </channel></rss>
        """))
        assert("only web links become rows", hostile?.entries.map(\.url) == ["https://ok.com/z"])
        let guid = parse(xml("""
        <rss version="2.0"><channel><title>G</title>
        <item><title>g</title><guid isPermaLink="true">https://ex.com/g</guid></item>
        <item><title>h</title><guid isPermaLink="false">tag:ex.com,1</guid></item>
        </channel></rss>
        """))
        assert("a permalink guid stands in for a missing link, an opaque one does not",
               guid?.entries.map(\.url) == ["https://ex.com/g"])

        let marked = parse(xml(#"<feed xmlns="http://www.w3.org/2005/Atom"><title>M</title><entry><title type="xhtml"><div>A <b>B</b> C</div></title><link href="https://ex.com/m"/></entry></feed>"#),
                           base: URL(string: "https://ex.com/feed.xml")!)
        assert("an XHTML title is all of its words", marked?.entries.first?.title == "A B C")
        let planet = parse(xml(#"<feed xmlns="http://www.w3.org/2005/Atom" xml:base="/blog/"><title>P</title><entry><title>Mine</title><link href="post"/><updated>2026-01-02T00:00:00Z</updated><source><title>Theirs</title><link href="https://other.com"/><updated>2020-01-01T00:00:00Z</updated></source></entry></feed>"#),
                           base: URL(string: "https://ex.com/feed.xml"))
        assert("an entry keeps its own title, date and link beside its source's, and a relative link counts from the feed",
               planet?.entries.map(\.title) == ["Mine"] && planet?.entries.first?.url == "https://ex.com/blog/post"
                   && planet?.entries.first?.date == date("2026-01-02T00:00:00Z"))
        let relative = parse(xml("<rss version=\"2.0\"><channel><title>R</title><item><title>r</title><link>posts/r.html</link></item></channel></rss>"),
                             base: URL(string: "https://ex.com/blog/feed.xml"))
        assert("an RSS link relative to the feed without a leading slash still makes a row",
               relative?.entries.map(\.url) == ["https://ex.com/blog/posts/r.html"])
        assert("a bare W3CDTF day is a date, so a dc:date feed still sorts newest first",
               date("2024-12-02") == date("2024-12-02T00:00:00Z") && date("2024-12-02T10:00:00") == nil)
        assert("…and so are a time without seconds and one broken over lines",
               [date("2024-12-02T01:00+01:00"), date("2024-12-02\nT00:00:00\nZ")] == [date("2024-12-02"), date("2024-12-02")])
        let edited = parse(xml("<feed><title>E</title><entry><title>e</title><link href=\"https://ex.com/e\"/><updated>2026-12-23T00:00:00Z</updated><published>2026-12-18T00:00:00Z</published></entry></feed>"))
        assert("an edited post keeps the day it came out", edited?.entries.first?.date == date("2026-12-18"))
        let jobs = parse(xml("<rss version=\"2.0\"><channel><title>J</title><item><title>Post</title><link>https://ex.com/j</link><author><name>Ada</name><title>Engineer</title></author></item></channel></rss>"))
        assert("a post keeps its own title beside its author's", jobs?.entries.map(\.title) == ["Post"])
        assert("a page that is not a feed parses to nothing", parse(xml("<html><body>hi</body></html>")) == nil)
        assert("…and neither do arbitrary bytes", parse(Data([0xff, 0x00, 0x13])) == nil)

        let archive = xml("<rss><channel><title>L</title><item><link>https://ex.com/new</link></item><item><title>"
            + String(repeating: "x", count: maxBytes))
        assert("a feed longer than Vane reads still has its newest posts, and a broken one has none",
               parse(archive.prefix(maxBytes))?.entries.map(\.url) == ["https://ex.com/new"] && parse(archive.prefix(100)) == nil)
        let blank = parse(xml("\r\n\n<?xml version=\"1.0\"?><rss version=\"2.0\"><channel><title>B</title></channel></rss>"))
        assert("a blank line before the XML declaration does not hide a feed", blank?.title == "B")
        let untitled = parse(xml("<rss version=\"2.0\"><channel><title>S</title><description>About S</description><item><link>https://ex.com/p</link><description>&lt;p&gt;Hello &lt;b&gt;there&lt;/b&gt;&lt;/p&gt;</description></item></channel></rss>"))
        assert("a post with no title is called by its text", untitled?.entries.map(\.title) == ["Hello there"])

        let base = URL(string: "https://ex.com/blog/")!
        assert("a page's feed link is found and resolved against the page",
               discover(xml(#"<html><head><link rel="alternate" type="application/atom+xml" title="Feed" href="/feed.xml"></head></html>"#),
                        base: base)?.absoluteString == "https://ex.com/feed.xml")
        assert("…in either attribute order",
               discover(xml(#"<link href="rss" type="application/rss+xml" rel="alternate">"#),
                        base: base)?.absoluteString == "https://ex.com/blog/rss")
        assert("a page without one has none",
               discover(xml(#"<link rel="stylesheet" href="/s.css">"#), base: base) == nil)
        assert("a feed link to a non-web scheme is refused",
               discover(xml(#"<link rel="alternate" type="application/rss+xml" href="javascript:x">"#), base: base) == nil)

        let now = Date(timeIntervalSince1970: 2_000_000_000)
        let many = Parsed(title: "M", site: nil, entries: (0..<30).map {
            Entry(url: "https://ex.com/\($0)", title: "\($0)", date: now.addingTimeInterval(Double($0) * 60))
        })
        let top = newest(many)
        assert("a feed folder holds the newest twenty-five, newest first",
               top.count == 25 && top.first?.url == "https://ex.com/29" && top.last?.url == "https://ex.com/5")
        let undated = Parsed(title: "U", site: nil, entries: [Entry(url: "https://ex.com/b", title: "b", date: nil),
                                                              Entry(url: "https://ex.com/a", title: "a", date: now)])
        assert("…and keeps the feed's own order when not every entry has a date",
               newest(undated).map(\.url) == ["https://ex.com/b", "https://ex.com/a"])
        assert("a duplicated entry is one row",
               newest(Parsed(title: "D", site: nil, entries: [Entry(url: "https://ex.com/x", title: "1", date: nil),
                                                              Entry(url: "https://ex.com/x", title: "2", date: nil)])).count == 1)
        // Review fixes.
        let unicode = parse(xml(#"<rss version="2.0"><channel><title>U</title><item><title>u</title><link>https://ex.com/ü-post</link></item></channel></rss>"#))
        assert("an entry url is normalised the way a tab will store it",
               unicode?.entries.first?.url == URL(string: "https://ex.com/ü-post")?.absoluteString
                   && unicode?.entries.first?.url == "https://ex.com/%C3%BC-post")
        let messy = parse(xml(#"<rss version="2.0"><channel><title>M</title><item><title><![CDATA[Q&amp;A &#8217;s <em>x</em>]]></title><link>https://ex.com/m</link></item><item><title>Tom &amp;amp; Jerry</title><link>https://ex.com/t</link></item></channel></rss>"#))
        assert("titles come out as plain text, whatever the feed escaped",
               messy?.entries.map(\.title) == ["Q&A \u{2019}s x", "Tom & Jerry"])
        assert("an http feed is fetched over https (App Transport Security blocks http)",
               secure(URL(string: "http://ex.com/feed?a=1")!).absoluteString == "https://ex.com/feed?a=1"
                   && secure(URL(string: "https://ex.com/f")!).absoluteString == "https://ex.com/f")
        assert("a new feed folder's problem says nothing about a folder that does not exist yet",
               [GitHub.Trouble.badQuery, .offline, .refused(404)].allSatisfy { !problem(creating: $0).contains("kept") }
                   && problem(creating: .badQuery) == "No feed found at that address.")

        // The reconcile, matching feed rows by exact url: a site-wide link must never claim
        // pages under it (a page dragged in by hand, say).
        assert("with exact matching a page under an entry is not that entry",
               GitHub.plan(have: ["https://ex.com/a/b"], want: ["https://ex.com/a"], closing: [],
                           exact: true).add == ["https://ex.com/a"])
        assert("…a row under an owned url is not the folder's",
               GitHub.mine(["https://ex.com/x"], owned: ["https://ex.com/"], exact: true).isEmpty)
        assert("…while prefix matching, for GitHub, still claims it",
               GitHub.mine(["https://ex.com/x"], owned: ["https://ex.com"]) == ["https://ex.com/x"])
        assert("an entry taken out stays out",
               GitHub.dismissed(previous: [], owned: ["https://ex.com/1"], have: [],
                                want: ["https://ex.com/1"], exact: true) == ["https://ex.com/1"])
        assert("…also after the feed drops it for a while, unlike a pull request that closed",
               GitHub.dismissed(previous: ["b", "a"], owned: [], have: [], want: ["c"], exact: true) == ["b", "a"]
                   && GitHub.dismissed(previous: ["b", "a"], owned: [], have: [], want: ["a"]) == ["a"])
        assert("…and the oldest hidden posts are the ones forgotten",
               GitHub.dismissed(previous: (0..<300).map { "\($0)" }, owned: [], have: [], want: ["0"], exact: true)
                   == ["0"] + (101..<300).map { "\($0)" })
        let row = GitHub.Row(author: "The Verge", state: .open, date: Date().addingTimeInterval(-7200), feed: true)
        assert("a feed row says its site and how long ago",
               row.subtitle.hasPrefix("The Verge · ") && row.subtitle.count > "The Verge · ".count)
        let ahead = GitHub.Row(author: "Ex", state: .open, date: Date().addingTimeInterval(3 * 3600), feed: true)
        assert("a post dated ahead of the clock is not from the future",
               ahead.subtitle == GitHub.Row(author: "Ex", state: .open, date: Date(), feed: true).subtitle)
        assert("a feed row's goodbye adds no badge",
               GitHub.Row(author: "Ex", state: .unavailable, feed: true).subtitle == "Ex")
        assert("a closed issue reads as an issue",
               GitHub.State.closed.says("issue") == "Closed issue")
        return out
    }
}
