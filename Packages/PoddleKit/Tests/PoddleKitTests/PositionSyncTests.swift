import Testing
@testable import PoddleKit

struct PositionSyncTests {
    private func state(_ position: Double, at stamp: Millis, played: Bool = false) -> EpisodeState {
        EpisodeState(episodeId: "e1", position: position, positionUpdatedAt: stamp, played: played)
    }

    /// This phone's clock runs ahead, so the server stamped our own save lower than we did. Going by
    /// our stamp, a newer place from the iPad (still under it) would be ignored.
    @Test func ourSaveStampedLowerStillLetsANewerPlaceIn() {
        var sync = PositionSync(store: 600, stamp: 1_180_000, engine: 600)
        #expect(sync.newerPlace(in: state(600, at: 1_060_000)) == nil)
        #expect(sync.stamp == 1_060_000)
        let newer = sync.newerPlace(in: state(900, at: 1_120_000))
        #expect(newer?.position == 900)
        #expect(newer?.stamp == 1_120_000)
    }

    @Test func anOlderOrNearbyPlaceIsLeftAlone() {
        var sync = PositionSync(store: 600, stamp: 1_000, engine: 600)
        #expect(sync.newerPlace(in: state(300, at: 900)) == nil)
        #expect(sync.newerPlace(in: state(600.8, at: 2_000)) == nil)
        #expect(sync.newerPlace(in: state(900, at: 2_000, played: true)) == nil)
    }

    @Test func onlyAMoveOfItsOwnIsSaved() {
        let sync = PositionSync(store: 600, stamp: 1_000, engine: 600)
        #expect(!PositionSync.isDirty(sync, enginePosition: 600.3, isPlaying: false))
        #expect(PositionSync.isDirty(sync, enginePosition: 650, isPlaying: false))
        #expect(PositionSync.isDirty(sync, enginePosition: 600, isPlaying: true))
        #expect(PositionSync.isDirty(nil, enginePosition: 0, isPlaying: false))
    }
}
