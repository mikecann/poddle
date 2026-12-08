import Foundation

/// Where the player and the store last agreed on the loaded episode's place. The player only
/// saves a place it moved itself, so a paused iPad holding an old copy can't put it over the
/// phone's newer one; and while paused and unmoved it takes a newer place another device saved
/// (docs/api.md: "the playing device owns the position until it pauses").
///
/// The rules live here, apart from the audio engine, so tests can run several players against
/// one account (`SyncSimulationTests`). `EnginePlayer` in the app holds one of these.
public struct PositionSync: Sendable, Hashable {
    /// The store's position when they agreed.
    public var store: Double
    /// The store's `positionUpdatedAt` then.
    public var stamp: Millis
    /// The engine's position then.
    public var engine: Double

    public init(store: Double, stamp: Millis, engine: Double) {
        self.store = store; self.stamp = stamp; self.engine = engine
    }

    /// On loading an episode that starts at `start`. A start someone asked for (a share link's
    /// time) is this device's own move, so it counts as unsaved; the usual one doesn't.
    public static func loaded(_ state: EpisodeState, start: Double, saved: Double, asked: Bool) -> PositionSync {
        PositionSync(store: state.position, stamp: state.positionUpdatedAt, engine: asked ? saved : start)
    }

    /// After saving `engine`: agreed with whatever the store holds now.
    public static func saved(_ state: EpisodeState?, engine: Double) -> PositionSync {
        PositionSync(store: state?.position ?? engine, stamp: state?.positionUpdatedAt ?? 0, engine: engine)
    }

    /// Whether this player has moved the playhead since they agreed (playing counts), and so
    /// has a place of its own to save. With nothing agreed yet, it has.
    public static func isDirty(_ synced: PositionSync?, enginePosition: Double, isPlaying: Bool) -> Bool {
        guard let synced else { return true }
        return isPlaying || abs(enginePosition - synced.engine) > 0.5
    }

    /// A newer place to take from `state`, or nil to stay put. Call it only while paused, with
    /// `device` this device's id. May update the stamp even when it returns nil (our own save,
    /// stamped lower by the server).
    public mutating func newerPlace(in state: EpisodeState, device: String) -> (position: Double, stamp: Millis)? {
        guard !state.played, abs(state.position - store) > 1 else {
            // Our own save, stamped lower by the server (this device's clock runs ahead): go by its stamp.
            if !state.played, state.positionUpdatedAt < stamp { stamp = state.positionUpdatedAt }
            return nil
        }
        // Another device's place the server holds over ours counts as newer even with a lower stamp:
        // our clock may run ahead, and the server only keeps a place it judged newer than ours.
        let elsewhere = state.positionDevice.map { $0 != device } ?? false
        guard state.positionUpdatedAt > stamp || elsewhere else { return nil }
        return (state.position, state.positionUpdatedAt)
    }
}
