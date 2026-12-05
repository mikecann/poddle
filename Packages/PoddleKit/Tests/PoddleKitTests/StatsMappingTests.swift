import Foundation
import Testing
@testable import PoddleKit

@Suite struct StatsMappingTests {
    /// `stats:yearInReview` as the backend sends it, minus the fields the app doesn't read.
    private func doc(extra: String = "") throws -> YearInReviewDoc {
        let json = """
        {
          "year": 2026, "availableFrom": "2026-12-01",
          "totals": { "wall": 36000, "content": 54000, "speedSaved": 15000, "smartSaved": 3000, "timeSaved": 18000,
                      "estimatedWall": 0, "sessions": 42, "averageSpeed": 1.5 },
          "episodesCompleted": 12,
          "topShows": [
            { "podcast": { "_id": "p1", "title": "One", "isPrivate": false }, "wall": 7200, "content": 9000, "sessions": 3 },
            { "podcast": { "_id": "p2", "title": "Two", "isPrivate": true }, "wall": 3600, "content": 5400, "sessions": 2 }
          ],
          "topEpisode": null, "longestStreak": { "length": 4 }, "biggestDay": null, "busiestMonth": null,
          "personality": null, "firstEpisode": null, "lastEpisode": null, "newShows": [],
          "heatmap": [], "months": [], "includesEstimated": false, "estimatedBefore": null\(extra)
        }
        """
        return try JSONDecoder().decode(YearInReviewDoc.self, from: Data(json.utf8))
    }

    @Test func usesTheBackendsOtherShowCountAndName() throws {
        let r = StatsMapping.yearInReview(try doc(extra: #", "otherShowCount": 3, "listenerName": "Ada Lovelace""#))
        #expect(r.otherShowCount == 3)
        #expect(r.otherShowsSeconds == 36000 - 7200 - 3600)
        #expect(r.listenerName == "Ada")
    }

    @Test func anOlderBackendWithoutTheNewFieldsStillDecodes() throws {
        let r = StatsMapping.yearInReview(try doc())
        #expect(r.otherShowCount == 0)
        #expect(r.listenerName == "You")
    }

    @Test func listenerNameFallsBackToYou() {
        #expect(StatsMapping.listenerName("Mike Cann") == "Mike")
        #expect(StatsMapping.listenerName("  Mike ") == "Mike")
        #expect(StatsMapping.listenerName(nil) == "You")
        #expect(StatsMapping.listenerName("") == "You")
        #expect(StatsMapping.listenerName("   ") == "You")
        #expect(StatsMapping.listenerName("test@example.com") == "You")
    }

    @Test func otherShowsLine() {
        #expect(Format.otherShows(0) == nil)
        #expect(Format.otherShows(1) == "+ 1 OTHER SHOW")
        #expect(Format.otherShows(79) == "+ 79 OTHER SHOWS")
    }

    /// `stats:screen` as the backend sends it.
    private func screen(current: String, longest: String) throws -> StatsScreenDoc {
        let json = """
        {
          "startDay": "2026-01-01", "endDay": "2026-12-31",
          "totals": { "wall": 7200, "content": 10800, "speedSaved": 3000, "smartSaved": 600, "timeSaved": 3600,
                      "estimatedWall": 0, "sessions": 4, "averageSpeed": 1.5 },
          "completion": { "started": 3, "completed": 2, "rate": 0.66 },
          "topShows": [{ "podcast": { "_id": "p1", "title": "One", "isPrivate": false }, "wall": 7200, "content": 10800, "sessions": 4 }],
          "heatmap": [], "recentDays": [{ "day": "2026-12-04", "wall": 600 }, { "day": "2026-12-05", "wall": 1200 }],
          "currentStreak": \(current), "longestStreak": \(longest), "years": [2026, 2024], "includesEstimated": false
        }
        """
        return try JSONDecoder().decode(StatsScreenDoc.self, from: Data(json.utf8))
    }

    @Test func screenPadsRecentDaysAndComparesStreaks() throws {
        let s = StatsMapping.summary(
            year: 2026,
            try screen(current: #"{ "length": 2, "startDay": "2026-12-04", "endDay": "2026-12-05" }"#,
                       longest: #"{ "length": 9, "startDay": "2026-03-01", "endDay": "2026-03-09" }"#),
            estimatedBefore: nil)
        #expect(s.recentDays == Array(repeating: 0, count: 8) + [10, 20])
        #expect(s.currentStreakDays == 2)
        #expect(s.bestStreakDays == 9)
        #expect(s.previousBestStreakDays == 9)
        #expect(s.episodesCompleted == 2)
        #expect(s.showCount == 1)
    }

    @Test func theCurrentStreakBeingTheLongestHasNoPreviousBest() throws {
        let streak = #"{ "length": 5, "startDay": "2026-12-01", "endDay": "2026-12-05" }"#
        let doc = try screen(current: streak, longest: streak)
        #expect(StatsMapping.summary(year: 2026, doc, estimatedBefore: nil).previousBestStreakDays == 0)
        #expect(StatsMapping.years(from: doc, current: 2027) == [2027, 2026, 2024])
    }
}
