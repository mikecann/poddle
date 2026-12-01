import Foundation
import Testing
@testable import PoddleKit

struct ShareLinksTests {
    let links = ShareLinks(base: URL(string: "https://poddle.mikecann.app")!)

    @Test func makesEpisodeAndShowLinks() {
        #expect(links.episode("jx73abc").absoluteString == "https://poddle.mikecann.app/e/jx73abc")
        #expect(links.episode("jx73abc", at: 754.9).absoluteString == "https://poddle.mikecann.app/e/jx73abc?t=754")
        #expect(links.episode("jx73abc", at: 0).absoluteString == "https://poddle.mikecann.app/e/jx73abc")
        #expect(links.show("m17b").absoluteString == "https://poddle.mikecann.app/s/m17b")
        let dev = ShareLinks(base: URL(string: "https://striped-turtle-260.ap-southeast-2.convex.site")!)
        #expect(dev.show("m17b").absoluteString == "https://striped-turtle-260.ap-southeast-2.convex.site/s/m17b")
    }

    @Test func readsTheLinksBack() {
        #expect(ShareLinks.parse(links.episode("jx73abc", at: 90)) == .episode(id: "jx73abc", startAt: 90))
        #expect(ShareLinks.parse(links.show("m17b")) == .show(id: "m17b"))
        #expect(ShareLinks.parse(URL(string: "poddle://e/jx73abc?t=12:34")!) == .episode(id: "jx73abc", startAt: 754))
        #expect(ShareLinks.parse(URL(string: "poddle://s/m17b")!) == .show(id: "m17b"))
        #expect(ShareLinks.parse(URL(string: "https://poddle.mikecann.app/e/jx73abc/")!) == .episode(id: "jx73abc", startAt: nil))
        #expect(ShareLinks.parse(URL(string: "https://poddle.mikecann.app/e/jx73abc?t=1h2m3s")!) == .episode(id: "jx73abc", startAt: 3723))
        #expect(ShareLinks.parse(URL(string: "https://poddle.mikecann.app/e/jx73abc?t=soon")!) == .episode(id: "jx73abc", startAt: nil))
    }

    /// These used to crash the app as the link opened: Arabic-Indic digits passed `isNumber` and then
    /// `Double(_)!`, and 1e19 seconds went on to trap `Int` in the clock formatting.
    @Test func ignoresStartTimesNoEpisodeHas() {
        for t in ["%D9%A1%D9%A2:%D9%A3%D9%A4", "%C2%BD:00", "1e19", "99999999999:00", "8d", "700000"] {
            #expect(ShareLinks.parse(URL(string: "poddle://e/jx73abc?t=\(t)")!) == .episode(id: "jx73abc", startAt: nil), "\(t)")
        }
        #expect(ShareLinks.parse(URL(string: "poddle://e/jx73abc?t=167:59:59")!) == .episode(id: "jx73abc", startAt: 604_799))
    }

    @Test func ignoresEverythingElse() {
        for s in ["poddle://signed-in?convexAuthCode=x", "https://poddle.mikecann.app/me", "https://poddle.mikecann.app/",
                  "https://poddle.mikecann.app/e/", "https://poddle.mikecann.app/e/a/b", "https://poddle.mikecann.app/e/a%2Fb",
                  "ftp://poddle.mikecann.app/e/abc"] {
            #expect(ShareLinks.parse(URL(string: s)!) == nil, "\(s)")
        }
    }

    @Test func privateShowsAreNotShared() {
        var podcast = Podcast(id: "p", feedURL: "https://x.test/feed?auth=1", isPrivate: true, title: "Secret", author: "", artworkURL: nil, subscribed: true)
        #expect(!ShareLinks.canShare(podcast))
        podcast.isPrivate = false
        #expect(ShareLinks.canShare(podcast))
    }
}
