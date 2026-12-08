import Foundation
import Testing
@testable import PoddleKit

// Several devices on one account, each with the real LiveStore (outbox, overlay, catch-up) and a
// player keeping its place by PositionSync's rules, against a small in-memory server that applies
// the backend's newest-wins rules (convex/lib/state.ts, convex/lib/queue.ts). Devices go offline
// and come back, clocks run a little fast or slow, and episodes are played on one device while
// another has them loaded. Afterwards every device must show what the server holds, and each
// episode's saved place must be the last place someone actually played it to.
//
// The backend's own version of this is tests/syncSim.test.ts. A failure prints the run as a
// story with its seed: SYNC_SIM_SEED=<seed> swift test --filter SyncSimulation.
// SYNC_SIM_RUNS sets how many runs.

// MARK: - Randomness

/// Seeded, so a failing run can be replayed.
struct SplitMix: RandomNumberGenerator {
    var state: UInt64
    init(seed: UInt64) { state = seed }
    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }
}

// MARK: - Time

/// The true time of the run. Each device reads it through its own clock offset.
final class SimClock: @unchecked Sendable {
    private let lock = NSLock()
    private var t: Millis
    init(start: Millis) { t = start }
    var now: Millis { lock.lock(); defer { lock.unlock() }; return t }
    func advance(_ ms: Millis) { lock.lock(); t += ms; lock.unlock() }
}

// MARK: - The server

/// The backend's newest-wins rules for the parts the simulation touches: played, starred,
/// archived, position, and Up Next membership with tombstones. Answers `sync:changes` with a 30 s
/// overlap, as convex/sync.ts does.
final class SimServer: @unchecked Sendable {
    struct State {
        var position: Double = 0, positionUpdatedAt: Millis = 0, positionDeviceId: String?
        var played = false, playedAt: Millis?, playedUpdatedAt: Millis = 0
        var starred = false, starredAt: Millis?, starredUpdatedAt: Millis = 0
        var archived = false, archivedUpdatedAt: Millis = 0
        var updatedAt: Millis = 0
    }
    struct Item { var id: String; var orderKey: String; var orderUpdatedAt: Millis; var addedAt: Millis; var updatedAt: Millis }
    struct Tomb { var docId: String; var deletedAt: Millis; var updatedAt: Millis }

    private let lock = NSLock()
    private let clock: SimClock
    private var lastStamp: Millis = 0
    private var ids = 0
    private(set) var states: [String: State] = [:]
    private(set) var queue: [String: Item] = [:]
    private var tombs: [String: Tomb] = [:]
    /// Every position save that reached the server, in arrival order.
    private(set) var positionSaves: [(device: String, episodeId: String, position: Double, at: Millis, applied: Bool)] = []

    init(clock: SimClock) { self.clock = clock }

    private func locked<T>(_ body: () throws -> T) rethrows -> T { lock.lock(); defer { lock.unlock() }; return try body() }

    /// Server time for `updatedAt`, strictly increasing like a commit timestamp.
    private func stamp() -> Millis { lastStamp = max(lastStamp + 1, clock.now); return lastStamp }
    /// lib/state.ts clientAt: a device's stamp is at most a minute ahead of the server.
    private func clamp(_ at: Millis) -> Millis { min(at, clock.now + 60_000) }

    var debug: String {
        locked {
            "now \(clock.now) queue \(queue.map { "\($0.key):\($0.value.id) at \($0.value.orderUpdatedAt) upd \($0.value.updatedAt)" }) tombs \(tombs.map { "\($0.key):\($0.value.docId) del \($0.value.deletedAt) upd \($0.value.updatedAt)" })"
        }
    }
    var snapshot: (states: [String: State], queued: Set<String>) { locked { (states, Set(queue.keys)) } }
    var saves: [(device: String, episodeId: String, position: Double, at: Millis, applied: Bool)] { locked { positionSaves } }

    func mutation(_ name: String, _ args: [String: JSONValue]) throws -> Data {
        try locked {
            let ep = args["episodeId"]?.stringValue ?? ""
            let result: Bool
            switch name {
            case "episodes:setPlayedState": result = setPlayed(ep, args["played"]?.boolValue ?? false, clamp(args["at"]!.numberValue!))
            case "episodes:setStarredState": result = setStarred(ep, args["starred"]?.boolValue ?? false, clamp(args["at"]!.numberValue!))
            case "episodes:setArchivedState": result = setArchived(ep, args["archived"]?.boolValue ?? false, clamp(args["at"]!.numberValue!))
            case "episodes:updatePosition":
                let at = clamp(args["positionUpdatedAt"]!.numberValue!)
                let position = args["position"]!.numberValue!
                result = setPosition(ep, position, at, args["deviceId"]?.stringValue)
                positionSaves.append((args["deviceId"]?.stringValue ?? "?", ep, position, at, result))
            case "queue:add": result = add(ep, args["position"]?.stringValue ?? "bottom", clamp(args["at"]!.numberValue!))
            case "queue:remove": result = remove(ep, clamp(args["at"]!.numberValue!))
            default: throw TransportError.server("SimServer doesn't know \(name)")
            }
            return Data((result ? "true" : "false").utf8)
        }
    }

    private func setPlayed(_ ep: String, _ played: Bool, _ at: Millis) -> Bool {
        var s = states[ep, default: State()]
        if at < s.playedUpdatedAt {
            if played, queue[ep] != nil { _ = remove(ep, at) }
            return false
        }
        if s.played == played {
            s.playedUpdatedAt = at
            states[ep] = s
            if played, queue[ep] != nil { _ = remove(ep, at) }
            return false
        }
        s.played = played
        s.playedAt = played ? at : nil
        s.playedUpdatedAt = at
        s.updatedAt = stamp()
        states[ep] = s
        if played { _ = remove(ep, at) }
        return true
    }

    private func setStarred(_ ep: String, _ starred: Bool, _ at: Millis) -> Bool {
        var s = states[ep, default: State()]
        guard at >= s.starredUpdatedAt else { return false }
        let changed = s.starred != starred
        s.starredAt = starred ? (s.starred ? s.starredAt : at) : nil
        s.starred = starred
        s.starredUpdatedAt = at
        s.updatedAt = stamp()
        states[ep] = s
        return changed
    }

    private func setArchived(_ ep: String, _ archived: Bool, _ at: Millis) -> Bool {
        var s = states[ep, default: State()]
        guard at >= s.archivedUpdatedAt else { return false }
        let changed = s.archived != archived
        s.archived = archived
        s.archivedUpdatedAt = at
        s.updatedAt = stamp()
        states[ep] = s
        return changed
    }

    private func setPosition(_ ep: String, _ position: Double, _ at: Millis, _ device: String?) -> Bool {
        var s = states[ep, default: State()]
        guard at >= s.positionUpdatedAt else { return false }
        s.position = max(0, position)
        s.positionUpdatedAt = at
        s.positionDeviceId = device
        s.updatedAt = stamp()
        states[ep] = s
        return true
    }

    private func add(_ ep: String, _ position: String, _ at: Millis) -> Bool {
        if let t = tombs[ep], t.deletedAt > at { return false }
        if let old = queue[ep], old.orderUpdatedAt > at { return false }
        let others = queue.values.filter { $0.id != queue[ep]?.id }.map(\.orderKey).sorted()
        let key: String
        switch position {
        case "top": key = OrderKey.between(nil, others.first)
        case "next": key = others.isEmpty ? OrderKey.between(nil, nil) : OrderKey.between(others[0], others.count > 1 ? others[1] : nil)
        default: key = OrderKey.between(others.last, nil)
        }
        if var old = queue[ep] {
            old.orderKey = key; old.orderUpdatedAt = at; old.updatedAt = stamp()
            queue[ep] = old
        } else {
            ids += 1
            queue[ep] = Item(id: "q\(ids)", orderKey: key, orderUpdatedAt: at, addedAt: at, updatedAt: stamp())
        }
        return true
    }

    private func remove(_ ep: String, _ at: Millis) -> Bool {
        let item = queue[ep]
        if let item, item.orderUpdatedAt > at { return false }
        queue[ep] = nil
        let old = tombs[ep]
        tombs[ep] = Tomb(docId: item?.id ?? old?.docId ?? "", deletedAt: max(old?.deletedAt ?? at, at), updatedAt: stamp())
        return item != nil
    }

    func query(_ name: String, _ args: [String: JSONValue]) -> Data {
        guard name == "sync:changes" else { return Data("null".utf8) }
        return locked {
            let since = (args["since"]?.numberValue ?? 0) - 30_000
            var page: [[String: Any]] = []
            switch args["table"]?.stringValue {
            case "episodeStates":
                for (ep, s) in states where s.updatedAt >= since {
                    var row: [String: Any] = [
                        "episodeId": ep, "position": s.position, "positionUpdatedAt": s.positionUpdatedAt,
                        "played": s.played, "starred": s.starred, "starredUpdatedAt": s.starredUpdatedAt,
                        "archived": s.archived, "inInbox": false, "updatedAt": s.updatedAt,
                    ]
                    if let v = s.positionDeviceId { row["positionDeviceId"] = v }
                    if let v = s.playedAt { row["playedAt"] = v }
                    if let v = s.starredAt { row["starredAt"] = v }
                    page.append(row)
                }
            case "queueItems":
                for (ep, q) in queue where q.updatedAt >= since {
                    page.append(["_id": q.id, "episodeId": ep, "orderKey": q.orderKey, "addedAt": q.addedAt, "addedBy": "manual", "updatedAt": q.updatedAt])
                }
            case "deletions":
                for (ep, t) in tombs where t.updatedAt >= since {
                    page.append(["table": "queueItems", "docId": t.docId, "episodeId": ep, "updatedAt": t.updatedAt])
                }
            default: break
            }
            let max = page.compactMap { $0["updatedAt"] as? Double }.max()
            let body: [String: Any] = ["page": page, "isDone": true, "continueCursor": "", "maxUpdatedAt": max as Any? ?? NSNull()]
            return try! JSONSerialization.data(withJSONObject: body)
        }
    }
}

/// One device's connection to the server: online or not.
final class SimTransport: ConvexTransport, @unchecked Sendable {
    private let lock = NSLock()
    private let server: SimServer
    private var _online = true
    private var connection: [UUID: AsyncStream<Bool>.Continuation] = [:]
    init(server: SimServer) { self.server = server }

    var online: Bool {
        get { lock.lock(); defer { lock.unlock() }; return _online }
        set {
            lock.lock(); _online = newValue; let all = Array(connection.values); lock.unlock()
            for c in all { c.yield(newValue) }
        }
    }

    func setAuth(_ source: (any AuthTokenSource)?) async {}
    func query(_ name: String, _ args: [String: JSONValue]) async throws -> Data {
        guard online else { throw TransportError.network("offline") }
        return server.query(name, args)
    }
    func mutation(_ name: String, _ args: [String: JSONValue]) async throws -> Data {
        guard online else { throw TransportError.network("offline") }
        return try server.mutation(name, args)
    }
    func action(_ name: String, _ args: [String: JSONValue]) async throws -> Data {
        guard online else { throw TransportError.network("offline") }
        return Data("null".utf8)
    }
    /// No live queries: everything arrives through catch-up, the path an offline device takes.
    func subscribe(_ name: String, _ args: [String: JSONValue]) -> AsyncThrowingStream<Data, Error> {
        AsyncThrowingStream { _ in }
    }
    func connectionStates() -> AsyncStream<Bool> {
        let (stream, continuation) = AsyncStream.makeStream(of: Bool.self)
        lock.lock(); connection[UUID()] = continuation; let up = _online; lock.unlock()
        continuation.yield(up)
        return stream
    }
    func upload(to url: URL, data: Data, contentType: String) async throws -> Data { Data("null".utf8) }
}

// MARK: - A device

/// The real store plus a player that keeps its place the way EnginePlayer does.
final class SimDevice: @unchecked Sendable {
    let name: String
    let skew: Millis
    let transport: SimTransport
    let store: LiveStore
    let disk: LiveDisk
    private var listener: Task<Void, Never>?

    // The player.
    var loaded: String?
    var engine: Double = 0
    var synced: PositionSync?

    init(name: String, skew: Millis, server: SimServer, clock: SimClock) {
        self.name = name
        self.skew = skew
        let transport = SimTransport(server: server)
        let disk = tempDisk()
        self.transport = transport
        self.disk = disk
        store = LiveStore(
            deploymentURL: URL(string: "https://sim.convex.cloud")!, deviceId: name, userId: "user-sim",
            auth: FixedToken("sim"), transport: { _ in transport }, disk: { _, _ in disk }, timing: .fast,
            now: { Date(timeIntervalSince1970: (clock.now + skew) / 1000) }
        )
    }

    func start() async {
        let stream = await store.snapshots()
        listener = Task { for await _ in stream {} }
    }

    func stop() async {
        listener?.cancel()
        await store.stop()
        disk.erase()
    }

    func state(_ ep: String) async -> EpisodeState { await store.snapshotNow().state(ep) }

    // EnginePlayer.load: save where we were, then start at the saved place.
    func load(_ ep: String) async throws {
        if let current = loaded, current != ep { try await save() }
        let s = await state(ep)
        let saved = s.played ? 0 : s.position
        let start = saved > 1 ? saved : 0
        loaded = ep
        engine = start
        synced = .loaded(s, start: start, saved: saved, asked: false)
    }

    /// Plays on from here for `seconds`, then pauses (which saves, as EnginePlayer's tick does).
    func play(_ seconds: Double) async throws {
        guard loaded != nil else { return }
        engine += seconds
        try await save()
    }

    // EnginePlayer.savePosition, paused.
    func save() async throws {
        guard let ep = loaded, PositionSync.isDirty(synced, enginePosition: engine, isPlaying: false) else { return }
        try await store.send(.savePosition(episodeId: ep, position: engine, device: name))
        synced = .saved(await state(ep), engine: engine)
    }

    // EnginePlayer.adoptNewerPosition, paused with the episode loaded.
    func tick() async {
        guard let ep = loaded, var s = synced else { return }
        let newer = s.newerPlace(in: await state(ep), device: name)
        synced = s
        guard let newer else { return }
        engine = newer.position
        synced = PositionSync(store: newer.position, stamp: newer.stamp, engine: engine)
    }
}

// MARK: - The run

enum SimOp: CustomStringConvertible {
    case played(String, Bool), starred(String, Bool), archived(String, Bool)
    case enqueue(String), remove(String)
    case load(String), play(Double), tick
    case offline, online

    var description: String {
        switch self {
        case let .played(e, v): "\(v ? "" : "un")played \(e)"
        case let .starred(e, v): "\(v ? "" : "un")starred \(e)"
        case let .archived(e, v): "\(v ? "" : "un")archived \(e)"
        case let .enqueue(e): "add \(e) to Up Next"
        case let .remove(e): "remove \(e) from Up Next"
        case let .load(e): "load \(e) in the player"
        case let .play(s): "play \(Int(s)) s and pause"
        case .tick: "player looks for a newer place"
        case .offline: "go offline"
        case .online: "come online"
        }
    }
}

/// Episodes the library ops touch, and separate ones the players use, so a "played" mark (which
/// zeroes the place on the phone) doesn't blur whose place should win.
private let libraryEpisodes = ["e0", "e1", "e2"]
private let playerEpisodes = ["p0", "p1"]
/// Within the server's 60 s clamp and under 2 min apart, so a later move always gets the later
/// stamp even when it was saved offline. (A clock further out really can win with an older move:
/// that's last-writer-wins, not a bug this test should flag.)
private let skews: [Millis] = [0, 0, 20_000, -45_000, 50_000]

private func randomOp(_ rng: inout SplitMix) -> SimOp {
    let e = libraryEpisodes.randomElement(using: &rng)!
    let p = playerEpisodes.randomElement(using: &rng)!
    switch Int.random(in: 0..<14, using: &rng) {
    case 0: return .played(e, Bool.random(using: &rng))
    case 1: return .starred(e, Bool.random(using: &rng))
    case 2: return .archived(e, Bool.random(using: &rng))
    case 3, 4: return .enqueue(e)
    case 5: return .remove(e)
    case 6, 7: return .load(p)
    case 8, 9: return .play(Double(Int.random(in: 10...900, using: &rng)))
    case 10, 11: return .tick
    case 12: return .offline
    default: return .online
    }
}

/// Whether every device sent all it had and caught up.
private func waitSettled(_ devices: [SimDevice]) async -> Bool {
    var settled = false
    for _ in 0..<3 {
        for d in devices { await d.store.syncNow() }
        settled = await eventually {
            for d in devices where !(await d.store.isSettled) { return false }
            return true
        }
    }
    return settled
}

/// The library fields and Up Next membership the ops touch.
struct SimLibrary: Equatable {
    var played: [String: Bool] = [:], starred: [String: Bool] = [:], archived: [String: Bool] = [:]
    var queued: Set<String> = []
    /// Episodes a finish took out of Up Next. The backend only records that removal when the
    /// finish arrives as the newest played mark or finds the episode queued, so an older add
    /// arriving after a newer "unplayed" can still land: a known gap (tests/syncSim.test.ts).
    /// Their membership is checked against the server instead, until the next add or remove.
    var finishRemoved: Set<String> = []

    init() {}
    init(_ server: (states: [String: SimServer.State], queued: Set<String>)) {
        for e in libraryEpisodes {
            let s = server.states[e] ?? SimServer.State()
            played[e] = s.played; starred[e] = s.starred; archived[e] = s.archived
        }
        queued = server.queued.intersection(libraryEpisodes)
    }
    init(_ view: LibrarySnapshot) {
        for e in libraryEpisodes {
            let s = view.state(e)
            played[e] = s.played; starred[e] = s.isStarred; archived[e] = s.archived
        }
        queued = Set(view.queue.map(\.episodeId)).intersection(libraryEpisodes)
    }

    /// What `other` shows differently, said as `who` showing it.
    func differences(_ who: String, _ other: SimLibrary, _ whose: String) -> [String] {
        var out: [String] = []
        for e in libraryEpisodes {
            for (field, mine, theirs) in [("played", played, other.played), ("starred", starred, other.starred), ("archived", archived, other.archived)]
            where (theirs[e] ?? false) != (mine[e] ?? false) {
                out.append("\(who) shows \(e) \(field)=\(theirs[e] ?? false), \(whose) \(mine[e] ?? false)")
            }
        }
        let settled = libraryEpisodes.filter { !finishRemoved.contains($0) }
        if other.queued.intersection(settled) != queued.intersection(settled) { out.append("\(who) shows Up Next \(other.queued.sorted()), \(whose) \(queued.sorted())") }
        return out
    }
}

private func runOnce(seed: UInt64) async throws -> [String] {
    var rng = SplitMix(seed: seed)
    let clock = SimClock(start: 1_790_000_000_000)
    let server = SimServer(clock: clock)
    let devices = ["phone", "ipad", "mac"].map { SimDevice(name: $0, skew: skews.randomElement(using: &rng)!, server: server, clock: clock) }
    for d in devices { await d.start() }
    defer { Task { for d in devices { await d.stop() } } }

    var story = devices.map { "\($0.name) clock \(Int($0.skew / 1000)) s" }
    // The last place each player episode was actually played to, by true time.
    var truth: [String: Double] = [:]
    // What the library should end up as, from the ops alone: their stamps run in true-time order
    // (see `skews`), so the last op on each field wins. Not read back from the server, so an edit a
    // device lost shows up here.
    var expected = SimLibrary()
    var problems: [String] = []
    let steps = Int.random(in: 4...30, using: &rng)
    for _ in 0..<steps {
        clock.advance(Millis(Int.random(in: 2...30, using: &rng)) * 60_000)
        let d = devices.randomElement(using: &rng)!
        let op = randomOp(&rng)
        story.append("\(d.name): \(op)")
        switch op {
        case let .played(e, v):
            try await d.store.send(.setPlayed(episodeId: e, v))
            expected.played[e] = v
            if v, expected.queued.remove(e) != nil { expected.finishRemoved.insert(e) }
        case let .starred(e, v):
            try await d.store.send(.setStarred(episodeId: e, v))
            expected.starred[e] = v
        case let .archived(e, v):
            try await d.store.send(.setArchived(episodeId: e, v))
            expected.archived[e] = v
            if v { expected.queued.remove(e); expected.finishRemoved.remove(e) }  // archiving sends a removal too
        case let .enqueue(e):
            try await d.store.send(.enqueue(episodeId: e, position: .last))
            expected.queued.insert(e)
            expected.finishRemoved.remove(e)
        case let .remove(e):
            try await d.store.send(.removeFromQueue(episodeId: e))
            expected.queued.remove(e)
            expected.finishRemoved.remove(e)
        case let .load(p): try await d.load(p)
        case let .play(seconds):
            guard let p = d.loaded else { break }
            try await d.play(seconds)
            truth[p] = d.engine
        case .tick: await d.tick()
        case .offline: d.transport.online = false
        case .online: d.transport.online = true
        }
        // Let what's online reach the server before the next step, as a real minute would.
        if d.transport.online, !(await eventually { await d.store.isSettled }) {
            problems.append("step \(story.count - 3): \(d.name) never finished sending")
        }
        // One device catches up now and then, and must show what the server has at that moment,
        // so a mistake a later edit would paper over is caught when it happens. Only one, so the
        // others still go a while between catch-ups.
        let checked = devices.randomElement(using: &rng)!
        if checked.transport.online {
            await checked.store.syncNow()
            if await eventually({ await checked.store.isSettled }) {
                let now = SimLibrary(await checked.store.snapshotNow())
                problems += SimLibrary(server.snapshot).differences("step \(story.count - 3): \(checked.name)", now, "server")
            } else {
                problems.append("step \(story.count - 3): \(checked.name) never finished catching up")
            }
        }
    }

    // Everyone back online and caught up, players paused and looking for newer places.
    for d in devices { d.transport.online = true }
    var settled = await waitSettled(devices)
    for d in devices { await d.tick() }
    settled = await waitSettled(devices) && settled
    if !settled { problems.append("the devices never finished sending and catching up") }

    let server_ = server.snapshot
    problems += expected.differences("the server", SimLibrary(server_), "the ops say")
    for (p, position) in truth {
        let held = server_.states[p]?.position ?? 0
        if abs(held - position) > 1 { problems.append("\(p): server holds \(held) s, but it was last played to \(position) s") }
    }
    for d in devices {
        let view = await d.store.snapshotNow()
        problems += expected.differences(d.name, SimLibrary(view), "the ops say")
        problems += SimLibrary(server_).differences(d.name, SimLibrary(view), "server")
        if let p = d.loaded, let held = server_.states[p]?.position, abs(d.engine - held) > 1 {
            problems.append("\(d.name)'s player sits at \(d.engine) s in \(p), server holds \(held) s")
        }
    }
    if !problems.isEmpty, ProcessInfo.processInfo.environment["SYNC_SIM_DEBUG"] != nil {
        problems.append("server: \(server.debug)")
        for d in devices {
            let c = await d.store.cachedState
            problems.append("\(d.name) cache queue \(c.snapshot.queue.map { "\($0.episodeId):\($0.id)" }) since \(c.since)")
        }
    }
    return problems.isEmpty ? [] : ["seed \(seed)"] + story + ["→"] + problems
}

@Suite struct SyncSimulationTests {
    @Test func devicesEndUpAgreeingWithTheNewestChange() async throws {
        let env = ProcessInfo.processInfo.environment
        let runs = Int(env["SYNC_SIM_RUNS"] ?? "") ?? 25
        var seeds: [UInt64]
        if let s = env["SYNC_SIM_SEED"].flatMap(UInt64.init) { seeds = [s] } else {
            var g = SystemRandomNumberGenerator()
            seeds = (0..<runs).map { _ in g.next() }
        }
        for seed in seeds {
            let failure = try await runOnce(seed: seed)
            #expect(failure.isEmpty, "\(failure.joined(separator: "\n"))")
            if !failure.isEmpty { return }
        }
    }
}

private extension JSONValue {
    var stringValue: String? { if case let .string(s) = self { s } else { nil } }
    var numberValue: Double? { if case let .number(n) = self { n } else { nil } }
    var boolValue: Bool? { if case let .bool(b) = self { b } else { nil } }
}
