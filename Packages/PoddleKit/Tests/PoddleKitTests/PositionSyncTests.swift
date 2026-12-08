import Testing
@testable import PoddleKit

struct PositionSyncTests {
    private func state(_ position: Double, at stamp: Millis, played: Bool = false, by device: String? = nil) -> EpisodeState {
        EpisodeState(episodeId: "e1", position: position, positionUpdatedAt: stamp, positionDevice: device, played: played)
    }

    /// This phone's clock runs 3 min fast. It paused at 100 s and stamped that T+180 s; the server
    /// kept it as T+60 s. The iPad then played on to 200 s at T+120 s, which the server took over
    /// ours. The phone never saw its own save come back, so it still went by T+180 s and stayed put.
    @Test func anotherDevicesPlaceTheServerKeptOverOursIsTaken() {
        var sync = PositionSync(store: 100, stamp: 180_000, engine: 100)
        let newer = sync.newerPlace(in: state(200, at: 120_000, by: "ipad"), device: "phone")
        #expect(newer?.position == 200)
        #expect(newer?.stamp == 120_000)
        // Our own save coming back isn't someone else's place.
        var mine = PositionSync(store: 100, stamp: 180_000, engine: 100)
        #expect(mine.newerPlace(in: state(100.4, at: 60_000, by: "phone"), device: "phone") == nil)
    }

    /// This phone's clock runs ahead, so the server stamped our own save lower than we did. Going by
    /// our stamp, a newer place from the iPad (still under it) would be ignored.
    @Test func ourSaveStampedLowerStillLetsANewerPlaceIn() {
        var sync = PositionSync(store: 600, stamp: 1_180_000, engine: 600)
        #expect(sync.newerPlace(in: state(600, at: 1_060_000), device: "phone") == nil)
        #expect(sync.stamp == 1_060_000)
        let newer = sync.newerPlace(in: state(900, at: 1_120_000), device: "phone")
        #expect(newer?.position == 900)
        #expect(newer?.stamp == 1_120_000)
    }

    @Test func anOlderOrNearbyPlaceIsLeftAlone() {
        var sync = PositionSync(store: 600, stamp: 1_000, engine: 600)
        #expect(sync.newerPlace(in: state(300, at: 900), device: "phone") == nil)
        #expect(sync.newerPlace(in: state(600.8, at: 2_000), device: "phone") == nil)
        #expect(sync.newerPlace(in: state(900, at: 2_000, played: true), device: "phone") == nil)
    }

    @Test func onlyAMoveOfItsOwnIsSaved() {
        let sync = PositionSync(store: 600, stamp: 1_000, engine: 600)
        #expect(!PositionSync.isDirty(sync, enginePosition: 600.3, isPlaying: false))
        #expect(PositionSync.isDirty(sync, enginePosition: 650, isPlaying: false))
        #expect(PositionSync.isDirty(sync, enginePosition: 600, isPlaying: true))
        #expect(PositionSync.isDirty(nil, enginePosition: 0, isPlaying: false))
    }
}
