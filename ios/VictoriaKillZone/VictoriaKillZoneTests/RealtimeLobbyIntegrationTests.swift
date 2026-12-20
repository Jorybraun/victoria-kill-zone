import Foundation
import XCTest
@testable import VictoriaKillZone

@MainActor
final class RealtimeLobbyIntegrationTests: XCTestCase {
  func testFinalLobbyResultEndsCameraRecoveryAndHonorsTiebreaks() async throws {
    let client = ArenaLobbyClient()
    let store = makeStore(client)
    await store.performCreateDuel(combatMode: .durableObject)
    client.emit(Self.snapshot(count: 2, phase: .running, geometry: QuickDuel.geometry))
    try await until {store.realtimeArena != nil}
    let arena = try XCTUnwrap(store.realtimeArena)
    await arena.start()
    XCTAssertTrue(arena.canRetryCamera)
    let final = Self.snapshot(count: 2, phase: .finished, serverNow: 200, geometry: QuickDuel.geometry, winner: "p1")
    client.emit(final)
    try await until {arena.stage == .finished}
    XCTAssertEqual(arena.finalMatch, final)
    XCTAssertFalse(arena.canRetryCamera)
    await arena.start()
    XCTAssertEqual(arena.stage, .finished)
    XCTAssertFalse(arena.eligibility.fire)
    XCTAssertEqual(RealtimeArenaPresentation.result(local: 0, opponent: 0, final: arena.finalMatch), "DEFEAT")
    XCTAssertEqual(RealtimeArenaPresentation.result(local: 0, opponent: 0, final:
      Self.snapshot(count: 2, phase: .finished, winner: "p0")), "VICTORY")
    XCTAssertEqual(RealtimeArenaPresentation.result(local: 0, opponent: 0, final:
      Self.snapshot(count: 2, phase: .finished)), "DRAW")
    store.leave()
    try await until {store.route == .home}
  }

  func testGuestCanReopenTheSameCodeAfterReturningHomeWhileConnecting() async throws {
    let client = ArenaLobbyClient()
    let store = makeStore(client)
    store.joinCode = "ABC123"
    await store.performJoinDuel()
    XCTAssertTrue(store.waitingForFirstSnapshot)
    store.leave()
    client.reopenSubscription()
    store.joinCode = "ABC123"
    await store.performJoinDuel()
    client.emit(Self.snapshot(count: 2, geometry: QuickDuel.geometry))
    try await until {if case .waiting = store.route {true} else {false}}
    XCTAssertEqual(client.joins, 1)
    store.leave()
  }

  func testGuestCatchesHostStartAfterLobbySubscriptionEndsCleanly() async throws {
    let client = ArenaLobbyClient()
    let store = makeStore(client)
    store.joinCode = "ABC123"
    await store.performJoinDuel()
    client.emit(Self.snapshot(count: 2, geometry: QuickDuel.geometry))
    try await until {if case .waiting = store.route {true} else {false}}
    client.endSubscription()
    try await until {store.syncStatus == .stale}
    client.reopenSubscription()
    client.emit(Self.snapshot(count: 2, phase: .running, serverNow: 120, geometry: QuickDuel.geometry))
    try await until {store.realtimeArena != nil}
    XCTAssertEqual(client.joins, 1)
    store.leave()
  }

  func testFailedFirstSubscriptionRetriesTheExistingSeat() async throws {
    let client = ArenaLobbyClient()
    let store = makeStore(client)
    store.displayName = "Guest"
    store.joinCode = "ABC123"
    await store.performJoinDuel()
    XCTAssertTrue(store.waitingForFirstSnapshot)
    client.endSubscription()
    try await until {store.errorMessage != nil}
    XCTAssertFalse(store.isBusy)
    client.reopenSubscription()
    await store.performJoinDuel()
    XCTAssertEqual(client.joins, 1)
    XCTAssertNil(store.errorMessage)
    client.emit(Self.snapshot(count: 2, geometry: QuickDuel.geometry))
    try await until {if case .waiting = store.route {true} else {false}}
    XCTAssertFalse(store.waitingForFirstSnapshot)
    store.leave()
  }

  func testRealtimeCreateRequestsTwoSlotsWithoutChangingClassicRequest() async {
    let client = ArenaLobbyClient()
    let store = makeStore(client)
    store.displayName = "Host"
    await store.performCreateDuel(combatMode: .durableObject)
    XCTAssertEqual(client.requests.first?.combatMode, .durableObject)
    XCTAssertEqual(client.requests.first?.maxPlayers, QuickDuel.maxPlayers)
    store.leave()
  }

  func testQuickDuelSelectsSightingWhileClassicKeepsItsGeometry() async throws {
    let client = ArenaLobbyClient()
    let store = makeStore(client)
    store.displayName = "Host"
    await store.performCreateDuel(combatMode: .durableObject)
    XCTAssertEqual(client.requests.last?.combatGeometry, QuickDuel.geometry,
      "A Quick Duel without a saved arena is exactly two sighting players")
    XCTAssertEqual(client.requests.last?.maxPlayers, QuickDuel.maxPlayers)
    store.leave()
    try await until { store.route == .home }

    await store.performCreateDuel()
    XCTAssertNil(client.requests.last?.combatGeometry,
      "The classic duel cannot select a realtime-only geometry")
    store.leave()
  }

  func testThreeReadyMembersWithMissingGeometryCannotPrepareAuthority() async throws {
    let client = ArenaLobbyClient()
    let store = makeStore(client)
    await store.performCreateDuel(combatMode: .durableObject)
    client.emit(Self.snapshot(count: 3))
    try await until { if case .waiting = store.route { true } else { false } }
    guard case .waiting(let room) = store.route else { return XCTFail("Missing lobby") }
    XCTAssertEqual(room.maxPlayers, 4)
    XCTAssertFalse(room.isFull)
    XCTAssertTrue(room.needsMatchUpdate)
    XCTAssertTrue(room.canLocalPlayerStart)
    await store.performStartDuel()
    XCTAssertEqual(client.prepares, 0)
    XCTAssertEqual(client.legacyStarts, 0)
    XCTAssertEqual(store.errorMessage, QuickDuel.updateRequiredMessage)
    store.leave()
  }

  func testFifthMemberSnapshotIsRejected() async throws {
    let client = ArenaLobbyClient()
    let store = makeStore(client)
    await store.performCreateDuel(combatMode: .durableObject)
    client.emit(Self.snapshot(count: 5))
    try await until {store.errorMessage != nil}
    XCTAssertEqual(store.route, .home)
    XCTAssertNil(store.realtimeArena)
    store.leave()
  }

  func testProjectionKeepsOneCombatControllerAndLeaveClearsIt() async throws {
    let client = ArenaLobbyClient()
    let store = makeStore(client)
    await store.performCreateDuel(combatMode: .durableObject)
    client.emit(Self.snapshot(count: 4, phase: .running))
    try await until {store.realtimeArena != nil}
    let arena = try XCTUnwrap(store.realtimeArena)
    XCTAssertNil(store.duel.session, "Legacy combat must not run alongside realtime combat")
    client.emit(Self.snapshot(count: 4, phase: .running, serverNow: 101))
    try await until { if case .active(let duel) = store.route { duel.serverNow == 101 } else { false } }
    XCTAssertTrue(store.realtimeArena === arena)
    store.leave()
    try await until {store.route == .home}
    XCTAssertNil(store.realtimeArena)
  }

  func testRealtimeLeaveWaitsForExactlyOneCameraStopBeforeNextArena() async throws {
    let client = ArenaLobbyClient()
    let camera = LobbyTeardownCamera()
    let store = LobbyStore(environment: .init(gameSessionClient: client, targetingSession: camera))
    await store.performCreateDuel(combatMode: .durableObject)
    client.emit(Self.snapshot(count: 2, phase: .running))
    try await until {store.realtimeArena != nil}
    let firstArena = try XCTUnwrap(store.realtimeArena)
    await firstArena.start()

    store.leave()
    await camera.waitForStop()
    XCTAssertEqual(store.operation, .leaving)
    await store.performCreateDuel(combatMode: .durableObject)
    XCTAssertEqual(client.requests.count, 1, "A new arena cannot start during camera teardown")

    await camera.releaseStop()
    try await until {store.route == .home}
    let stopsAfterLeave = await camera.stops
    XCTAssertEqual(stopsAfterLeave, 1, "Lobby reset must not schedule another camera stop")

    let nextArena = RealtimeArenaController(
      session: .init(matchId: "next-match", code: "DEF456", playerId: "p0", sessionSecret: UUID().uuidString),
      client: client, targeting: camera)
    await nextArena.start()
    // Drain any old unstructured cleanup task before inspecting the new camera.
    for _ in 0..<10 {await Task.yield()}
    let stopsAfterRestart = await camera.stops
    let running = await camera.running
    XCTAssertEqual(stopsAfterRestart, 1)
    XCTAssertTrue(running)
    await nextArena.stop()
  }

  func testClassicLeaveAndLateViewCleanupCannotStopOfflineSetup() async throws {
    let camera = LobbyTeardownCamera()
    let store = LobbyStore(environment: .init(gameSessionClient: ArenaLobbyClient(), targetingSession: camera))
    await store.startTargeting()
    store.leave()
    await camera.waitForStop()
    let disappearingView = Task { await store.stopTargeting() }
    let openingLibrary = Task { await store.waitForTargetingTeardown() }
    let before = await camera.stops
    XCTAssertEqual(before, 1)
    await camera.releaseStop()
    await openingLibrary.value
    await disappearingView.value

    // Offline setup now owns this same camera; a late classic onDisappear must
    // be an idempotent wait, even after the earlier cleanup already completed.
    try await camera.start()
    await store.stopTargeting()
    let after = await camera.stops, running = await camera.running
    XCTAssertEqual(after, 1)
    XCTAssertTrue(running)
    await camera.stop()
  }

  func testQuickDuelMatchBuildsRealtimeController() async throws {
    let client = ArenaLobbyClient()
    let store = makeStore(client)
    await store.performCreateDuel(combatMode: .durableObject)
    client.emit(Self.snapshot(count: 2, phase: .running, geometry: QuickDuel.geometry))
    try await until {store.realtimeArena != nil}
    XCTAssertNotNil(store.realtimeArena)
    XCTAssertNil(store.duel.session)
    store.leave()
  }

  func testLegacyPhoneProxyRoomStillUsesRealtimeController() async throws {
    let client = ArenaLobbyClient()
    let store = makeStore(client)
    await store.performCreateDuel(combatMode: .durableObject)
    client.emit(Self.snapshot(count: 2, phase: .running, geometry: "phoneProxy"))
    try await until {store.realtimeArena != nil}
    XCTAssertNotNil(store.realtimeArena)
    XCTAssertNil(store.duel.session)
    store.leave()
  }

  func testThreePlayerPhoneProxyRoomUsesOnlyRealtimeController() async throws {
    let client = ArenaLobbyClient()
    let store = makeStore(client)
    await store.performCreateDuel(combatMode: .durableObject)
    client.emit(Self.snapshot(count: 3, phase: .running, geometry: "phoneProxy"))
    try await until {store.realtimeArena != nil}
    XCTAssertNotNil(store.realtimeArena)
    XCTAssertNil(store.duel.session)
    store.leave()
  }

  func testMissingGeometryRoomUsesOnlyRealtimeController() async throws {
    let client = ArenaLobbyClient()
    let store = makeStore(client)
    await store.performCreateDuel(combatMode: .durableObject)
    client.emit(Self.snapshot(count: 2, phase: .running))
    try await until {store.realtimeArena != nil}
    XCTAssertNotNil(store.realtimeArena)
    XCTAssertNil(store.duel.session)
    store.leave()
  }

  private func makeStore(_ client: ArenaLobbyClient) -> LobbyStore {
    LobbyStore(environment: .init(gameSessionClient: client, targetingSession: UnavailableTargetingSession()))
  }
  private func until(_ predicate: @MainActor () -> Bool) async throws {
    let deadline = Date().addingTimeInterval(2)
    while !predicate(), Date() < deadline {try await Task.sleep(for: .milliseconds(5))}
    XCTAssertTrue(predicate())
  }
  private static func snapshot(count: Int, phase: MatchPhase = .lobby, serverNow: Double = 100,
    geometry: String? = nil, winner: String? = nil) -> MatchSnapshot {
    .init(serverNow: serverNow,
      match: .init(id: "match", code: "ABC123", phase: phase, durationMs: 180_000, startsAt: nil, endsAt: nil,
        winnerPlayerId: winner, combatMode: .durableObject, combatPhase: phase == .running ? .calibrating : nil, combatGeometry: geometry,
        maxPlayers: 4),
      localPlayerId: "p0", players: (0..<count).map {
        .init(id: "p\($0)", displayName: "Player \($0)", role: $0 == 0 ? .host : .guest,
          ready: true, connected: true, health: 100, ammo: 8)
      }, events: [])
  }
}

private actor LobbyTeardownCamera: TargetingSession {
  nonisolated let availability = TargetingAvailability.available
  nonisolated let currentSnapshot = TargetingSnapshot.unavailable()
  private var stopContinuation: CheckedContinuation<Void, Never>?
  private var firstStopObserver: CheckedContinuation<Void, Never>?
  private(set) var stops = 0
  private(set) var running = false

  nonisolated func snapshots() -> AsyncStream<TargetingSnapshot> {AsyncStream {$0.finish()}}
  func start() async throws {running = true}
  func stop() async {
    stops += 1
    if stops == 1 {
      await withCheckedContinuation {continuation in
        stopContinuation = continuation
        firstStopObserver?.resume(); firstStopObserver = nil
      }
    }
    running = false
  }
  func waitForStop() async {
    if stops > 0 {return}
    await withCheckedContinuation {firstStopObserver = $0}
  }
  func releaseStop() {stopContinuation?.resume(); stopContinuation = nil}
}

private final class ArenaLobbyClient: GameSessionClient, @unchecked Sendable {
  let availability = GameSessionAvailability.available
  private let lock = NSLock()
  private var pair = AsyncThrowingStream<MatchSnapshot, Error>.makeStream()
  private var storedRequests: [CreateDuelRequest] = []
  private var storedJoins = 0
  var joins: Int {lock.withLock {storedJoins}}
  func endSubscription() {lock.withLock {pair.continuation}.finish()}
  func reopenSubscription() {lock.withLock {pair = AsyncThrowingStream<MatchSnapshot, Error>.makeStream()}}
  private var storedPrepares = 0
  private var storedLegacyStarts = 0
  var requests: [CreateDuelRequest] {lock.withLock {storedRequests}}
  var prepares: Int {lock.withLock {storedPrepares}}
  var legacyStarts: Int {lock.withLock {storedLegacyStarts}}
  func createDuel(_ request: CreateDuelRequest) async throws -> PlayerSession {
    lock.withLock {storedRequests.append(request); pair = AsyncThrowingStream<MatchSnapshot, Error>.makeStream()}
    return .init(matchId: "match", code: "ABC123", playerId: "p0", sessionSecret: UUID().uuidString)
  }
  func joinDuel(_ request: JoinDuelRequest) async throws -> PlayerSession {
    lock.withLock {storedJoins += 1; pair = AsyncThrowingStream<MatchSnapshot, Error>.makeStream()}
    return .init(matchId: "match", code: "ABC123", playerId: "p0", sessionSecret: UUID().uuidString)
  }
  func setReady(session: PlayerSession, isReady: Bool) async throws {}
  func startDuel(session: PlayerSession) async throws {lock.withLock {storedLegacyStarts += 1}}
  func prepareRealtimeCombat(session: PlayerSession) async throws {lock.withLock {storedPrepares += 1}}
  func debugFire(session: PlayerSession, clientShotId: String) async throws -> DebugFireResult {throw GameSessionClientError.notConfigured}
  func snapshots(for session: PlayerSession) -> AsyncThrowingStream<MatchSnapshot, Error> {lock.withLock {pair.stream}}
  func connectionStates() -> AsyncStream<GameSessionConnectionState> {AsyncStream {$0.yield(.connected); $0.finish()}}
  func emit(_ snapshot: MatchSnapshot) {lock.withLock {pair.continuation}.yield(snapshot)}
}
