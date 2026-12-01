import Foundation
import Testing
@testable import PoddlePlayback

@Suite("Unloading")
@MainActor
struct EngineUnloadTests {
    @Test func unloadForgetsTheEpisodesLengthAndPlace() throws {
        let engine = PlaybackEngine()
        // Never answers (TEST-NET-1), so it stays paused at the start it was given.
        let a = PlaybackItem(id: "a", source: .remote(URL(string: "http://192.0.2.1/a.mp3")!), title: "A", showTitle: "S", duration: 1200)
        try engine.load(a, startAt: 600)
        #expect(engine.duration == 1200)
        engine.unload()
        // The next episode's load reads these: a skip while it loads mustn't clamp to this one's length.
        #expect(engine.duration == 0)
        #expect(engine.position == 0)
    }
}
