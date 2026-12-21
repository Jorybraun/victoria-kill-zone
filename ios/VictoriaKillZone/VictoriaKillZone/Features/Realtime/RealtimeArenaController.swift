import Combine
import Foundation

struct RealtimeAssociatedBody: Equatable {
  let association: RealtimeBodyAssociation
  let skeleton: TargetingSkeleton
}
struct RealtimeHitFeedback: Identifiable {
  let id: Int
  let targetPlayerID: String?
  let zone: TargetingHitZone?
  let damage: Int
  let incoming: Bool
  let skeleton: TargetingSkeleton?
}

@MainActor
final class RealtimeArenaController: ObservableObject {
  let session: PlayerSession
  let targeting: any TargetingSession
  let combat: RealtimeCombatSession
  @Published private(set) var snapshot: CombatWire.Snapshot?
  @Published private(set) var finalMatch: MatchSnapshot?
  @Published private(set) var targetingSnapshot = TargetingSnapshot.unavailable()
  @Published private(set) var associatedBody: RealtimeAssociatedBody?
  @Published private(set) var confirmedHits: [RealtimeHitFeedback] = []
  @Published private(set) var connection: RealtimeConnectionState = .disconnected
  @Published private(set) var triggerHeld = false
  @Published private(set) var localShotSequence = 0
  @Published private(set) var message: String?
  /// Set when the authority's rules contradict the lobby's chosen mode; the
  /// match cannot continue and no retry control may reopen it.
  @Published private(set) var incompatibleRules = false
  @Published private(set) var actionFeedback: String?
  @Published private(set) var connectionIssue: String?
  @Published private(set) var now = Date()
  private var subscriptions: Set<AnyCancellable> = []
  private var cameraTask: Task<Void, Never>?
  private var retryTask: Task<Void, Never>?
  private var pumpTask: Task<Void, Never>?
  private var triggerTask: Task<Void, Never>?
  private var startTask: Task<Void, Never>?
  private var stopTask: Task<Void, Never>?
  private var started = false
  private var cameraReady = false
  private var firstFramePending = false
  private var cameraLastLiveAt = Date.distantPast
  private(set) var cameraPermissionDenied = false
  private var sceneActive = true
  private var generation = 0
  private var authorityEpoch: Int?
  private var reconciledSnapshotRevision: Int?
  private var commands = RealtimeCommandState()
  private var lastSubmittedPose: CombatWire.Pose?
  private var lastPoseDate: Date?
  private var poseSequence = 0
  private var lastLocalFireAtMs: Double?
  private var diagnostics = MatchDiagnostics(startedAt: Date())
  private var lastDiagnosticStage: RealtimeArenaStage?
  private var lastTrackingSample = Date.distantPast
  private var lastSighting = Date.distantPast

  init(session: PlayerSession, client: any GameSessionClient, targeting: any TargetingSession,
       makeTransport: @escaping @MainActor () -> any CombatSocketConnecting = {CombatSocketTransport()},
       localNow: @escaping @Sendable () -> Double = {ProcessInfo.processInfo.systemUptime * 1000}) {
    self.session = session; self.targeting = targeting
    let combat = RealtimeCombatSession(gameClient: client, makeTransport: makeTransport, localNow: localNow)
    self.combat = combat
    combat.$connectionIssue.sink { [weak self] in self?.connectionIssue = $0 }.store(in: &subscriptions)
    combat.$snapshot.sink { [weak self] in self?.receiveSnapshot($0) }.store(in: &subscriptions)
    combat.$events.sink { [weak self] in self?.receiveEvents($0) }.store(in: &subscriptions)
    combat.$state.sink { [weak self] state in
      guard let self else {return}
      let previous = self.connection
      self.connection = state
      if previous != state {
        self.diagnostics.record("connection",
          "\(Self.connectionName(previous)) -> \(Self.connectionName(state))", at: Date())
      }
      self.recordStageTransition()
      if state != .connected {
        self.setTriggerHeld(false); self.associatedBody = nil
        self.lastSubmittedPose = nil; self.lastPoseDate = nil
      }
    }.store(in: &subscriptions)
  }

  deinit {cameraTask?.cancel(); pumpTask?.cancel(); triggerTask?.cancel()}

  var startPending: Bool {commands.contains(.start)}
  var displayAmmo: Int {commands.availableAmmo(localPlayer?.ammo ?? 0)}
  var canRetryCamera: Bool {finalMatch == nil && started && message != nil && !cameraReady && !incompatibleRules}
  var canOpenCameraSettings: Bool {canRetryCamera && cameraPermissionDenied}
  var localPlayer: CombatWire.Player? {snapshot?.players.first {$0.playerId == session.playerId}}
  var isHost: Bool {localPlayer?.role == "host"}
  var matchTimeMs: Double? {combat.matchTimeMs}
  var worldReady: Bool {sceneActive && connection == .connected && combat.clockReady}
  /// Keep UIKit's active touch alive during clock recovery on the same
  /// socket. Actual fire always requires a synchronized clock and fresh pose.
  var holdingThroughClockSync: Bool {triggerHeld && resyncingInPlay}
  var resyncingInPlay: Bool {
    stage == .paused && sceneActive && connection == .connected && !combat.timingDelayed
      && !combat.clockReady && snapshot?.phase == .running && (localPlayer?.health ?? 0) > 0
  }
  var waitingForCamera: Bool {
    stage == .connecting && (!cameraReady || firstFramePending || combat.connectionSuspended)
  }
  var aimHint: String? {
    guard stage == .running, associatedBody == nil, now.timeIntervalSince(lastSighting) >= 1 else {return nil}
    if !cameraIsFresh(at: Date()) {return "Hold steady while the camera catches up."}
    return "Keep both shoulders in view. Fire when the crosshair turns green."
  }

  private func cameraIsFresh(at date: Date) -> Bool {
    guard let ray = targetingSnapshot.cameraRay else {return false}
    return RealtimeAssociationPolicy.fresh(ray.capturedAt, at: date)
  }
  var eligibility: RealtimeActionEligibility {
    guard finalMatch == nil else {return .init(reason: "Match complete")}
    // Actions send the current camera ray synchronously. The previous
    // upload may already be stale when a newer, usable camera frame arrives.
    let date = Date()
    let fresh = cameraIsFresh(at: date)
    let recent = targetingSnapshot.cameraRay.map {
      (0...0.25).contains(date.timeIntervalSince($0.capturedAt))
    } ?? false
    var result = RealtimeActionEligibility.evaluate(snapshot: snapshot, localPlayerID: session.playerId, clockReady: combat.clockReady,
      sceneActive: sceneActive, canSubmit: combat.canSubmitSpatialInput, poseFresh: fresh,
      localFireAtMs: lastLocalFireAtMs, matchTimeMs: matchTimeMs, canWaitForFrame: recent)
    if commands.contains(.reload) || commands.contains(.shield) {
      result.fire = false; result.canHoldFire = false; result.reload = false; result.shield = false; result.reason = "Confirming action"
    }
    if commands.contains(.slowField) {result.slowField = false}
    if startPending {result.begin = false; result.reason = "Starting match"}
    if displayAmmo == 0 {
      result.fire = false; result.canHoldFire = false
      if (localPlayer?.ammo ?? 0) > 0 {result.reason = "Confirming shots"}
    }
    return result
  }
  var stage: RealtimeArenaStage {
    if incompatibleRules {return .unavailable}
    if finalMatch != nil || snapshot?.phase == .finished || connection == .finished {return .finished}
    if message != nil || (connectionIssue != nil && connection == .disconnected) {return .unavailable}
    if connection == .retrying {return .reconnecting}
    if connection != .connected {return .connecting}
    if !combat.clockReady || !sceneActive {return .paused}
    if localPlayer?.health == 0 {return .respawning}
    if snapshot?.phase == .running {return .running}
    return snapshot?.phase == .paused ? .paused : .awaitingMembers
  }

  // The lobby subscription survives a lost camera or combat socket. It also
  // carries the official tiebreak decision that the socket score lacks.
  func receiveResult(_ value: MatchSnapshot) {
    guard value.match.phase == .finished, value.match.id == session.matchId,
      value.localPlayerId == session.playerId else {return}
    let firstResult = finalMatch == nil
    finalMatch = value
    guard firstResult else {return}
    setTriggerHeld(false)
    retryTask?.cancel()
    Task {await stop()}
  }

  func start() async {
    if let stopTask {await stopTask.value}
    guard finalMatch == nil else {return}
    if started {await startTask?.value; return}
    started = true; message = nil; incompatibleRules = false; generation += 1; let token = generation
    diagnostics.reset(at: Date()); lastDiagnosticStage = nil
    lastTrackingSample = .distantPast
    recordStageTransition()
    let task = Task { [weak self] in
      guard let self else {return}
      await self.performStart(token: token)
    }
    // Give each caller the same start completion, including a stop arriving while
    // the camera permission/session operation is suspended.
    startTask = task
    await task.value
    if generation == token {startTask = nil}
  }

  private func performStart(token: Int) async {
    guard started, generation == token else {return}
    cameraPermissionDenied = false
    let stream = targeting.snapshots()
    do {try await targeting.start()} catch {
      guard token == generation else {return}
      diagnostics.record("camera", "start=failed reason=\(Self.cameraFailureReason(error))", at: Date())
      if case TargetingSessionError.cameraPermissionDenied = error {
        cameraPermissionDenied = true
        message = "Camera access is required. Allow the camera in Settings, then retry."
      } else {
        message = "The rear camera could not start. Check that your device supports AR and try again."
      }
      recordStageTransition()
      return
    }
    guard token == generation else {return}
    cameraReady = true
    guard targeting.currentSnapshot.state != .cameraFailed else {
      cameraFailed()
      return
    }
    firstFramePending = true
    cameraLastLiveAt = Date()
    cameraTask = Task { [weak self] in
      for await value in stream {
        guard let self, !Task.isCancelled, token == generation else {return}
        if value.state == .cameraFailed {
          cameraFailed()
          return
        }
        targetingSnapshot = value
        let received = Date()
        if sceneActive, let ray = value.cameraRay, RealtimeAssociationPolicy.fresh(ray.capturedAt, at: received) {
          cameraLastLiveAt = received
          // A connected socket is the opponent's ready signal. Wait for
          // real camera frames, never a room scan or a detected opponent.
          if firstFramePending {
            firstFramePending = false
            combat.start(session: session)
          } else if combat.connectionSuspended && !incompatibleRules {
            combat.retryConnection()
          }
        }
        refreshAssociation(at: received)
      }
    }
    diagnostics.record("camera", "start=ok", at: Date())
    pumpTask = Task { [weak self] in
      while !Task.isCancelled {
        self?.tick()
        do {try await Task.sleep(for: .milliseconds(50))} catch {return}
      }
    }
  }

  private func cameraFailed() {
    guard cameraReady, !incompatibleRules, stage != .finished else {return}
    cameraReady = false
    cameraTask?.cancel()
    pumpTask?.cancel()
    setTriggerHeld(false)
    lastSubmittedPose = nil
    lastPoseDate = nil
    associatedBody = nil
    combat.suspendConnection()
    message = "Camera stopped. Retry to rejoin this duel."
    diagnostics.record("camera", "live=lost", at: Date())
    recordStageTransition()
  }

  func stop() async {
    retryTask?.cancel()
    retryTask = nil
    await stopSession()
  }

  private func stopSession() async {
    if let stopTask {await stopTask.value; return}
    guard started else {return}; started = false; cameraReady = false; generation += 1
    setTriggerHeld(false); cameraTask?.cancel(); cameraTask = nil; pumpTask?.cancel(); pumpTask = nil
    combat.stop(); diagnostics.flush(); authorityEpoch = nil
    targetingSnapshot = .unavailable()
    associatedBody = nil; confirmedHits = []; lastSubmittedPose = nil; lastPoseDate = nil
    commands = RealtimeCommandState(); actionFeedback = nil; lastLocalFireAtMs = nil
    let pendingStart = startTask
    let teardown = Task { [self] in
      // An AR start may ignore cancellation while awaiting camera permission.
      // Wait for it, then stop; otherwise it can turn the camera on after leave.
      await pendingStart?.value
      await targeting.stop()
      startTask = nil; stopTask = nil
    }
    stopTask = teardown
    await teardown.value
  }

  func setSceneActive(_ active: Bool) {
    sceneActive = active
    recordStageTransition()
    if !active {
      setTriggerHeld(false); associatedBody = nil
      combat.suspendConnection()
    } else if started && cameraReady {
      cameraLastLiveAt = Date()
    }
  }
  func retryCamera() {
    guard canRetryCamera, retryTask == nil else {return}
    retryTask = Task { [weak self] in
      guard let self, !Task.isCancelled else {return}
      await self.stopSession()
      guard !Task.isCancelled else {return}
      self.retryTask = nil
      await self.start()
    }
  }
  func retryConnection() {
    guard finalMatch == nil, cameraReady, sceneActive, !firstFramePending, !incompatibleRules else {return}
    setTriggerHeld(false)
    combat.retryConnection()
  }
  func diagnosticEvents() -> [MatchDiagnosticEvent] {
    let surfaces = targeting as? any LocalSurfaceDiagnosticsProviding
    let surfaceEvents = surfaces?.localSurfaceDiagnosticEvents() ?? []
    let csvEvent = surfaces?.localSurfaceTelemetryCSV().map {csv in
      MatchDiagnosticEvent(
        elapsedMs: surfaceEvents.last?.elapsedMs ?? 0, kind: "telemetryCsv",
        detail: MatchDiagnostics.boundedTelemetryCSV(csv))
    }
    return MatchDiagnostics.reportWindow(
      match: diagnostics.events, surface: surfaceEvents, csv: csvEvent)
  }
  func beginRound() {
    guard eligibility.begin, let id = combat.submit(.start) else {return}
    commands.queued(.start, id: id); objectWillChange.send()
  }
  func reload() {
    guard eligibility.reload, let time = matchTimeMs, let ray = targetingSnapshot.cameraRay,
      submitPose(for: ray, at: Date(), time: time) != nil else {return}
    setTriggerHeld(false)
    if let id = combat.submit(.reload) {commands.queued(.reload, id: id); objectWillChange.send()}
  }
  func toggleShield() {
    guard eligibility.shield, let time = matchTimeMs, let ray = targetingSnapshot.cameraRay,
      let pose = submitPose(for: ray, at: Date(), time: time) else {return}
    setTriggerHeld(false)
    let active = (localPlayer?.shield.activeUntilMs ?? 0) > (matchTimeMs ?? 0)
    if let id = combat.submit(.shield(active: !active, poseSequence: pose.sequence)) {commands.queued(.shield, id: id); objectWillChange.send()}
  }
  func activateSlowField() {
    guard eligibility.slowField, let pose = lastSubmittedPose,
      let id = combat.submit(.slowField(poseSequence: pose.sequence)) else {return}
    commands.queued(.slowField, id: id); objectWillChange.send()
  }
  func fireOnce() {
    let date = Date()
    guard eligibility.fire, let time = matchTimeMs, let ray = targetingSnapshot.cameraRay,
      let pose = submitPose(for: ray, at: date, time: time) else {return}
    let shotID = UUID().uuidString
    refreshAssociation(at: date)
    let origin = [ray.origin.x, ray.origin.y, ray.origin.z]
    let direction = [ray.direction.x, ray.direction.y, ray.direction.z]
    var observation: CombatWire.Observation?
    if let body = associatedBody {
      let colliders = RealtimeAssociationPolicy.colliders(body.skeleton)
      let captured = time - date.timeIntervalSince(body.skeleton.capturedAt) * 1000
      if !colliders.isEmpty, captured >= 0 {
        observation = .init(targetPlayerId: body.association.playerID, capturedAtMs: captured,
          associationConfidence: body.association.confidence, uncertaintyMeters: 0.08, colliders: colliders)
      }
    }
    guard let id = combat.submit(.fire(shotId: shotID, poseSequence: pose.sequence, origin: origin, direction: direction,
      observation: observation)) else {return}
    diagnostics.record("fire", "observation=\(observation != nil)", at: Date())
    commands.queued(.fire, id: id, shotID: shotID)
    (targeting as? any LocalSurfaceDiagnosticsProviding)?.recordSightingFire(ray: ray, skeleton: associatedBody?.skeleton)
    lastLocalFireAtMs = time; localShotSequence += 1
  }
  func setTriggerHeld(_ held: Bool) {
    if !held {
      guard triggerHeld else {return}
      diagnostics.record("trigger", "released", at: Date())
      triggerHeld = false; triggerTask?.cancel(); triggerTask = nil; return
    }
    guard triggerTask == nil, stage == .running else {return}
    let allowed = eligibility
    guard allowed.canHoldFire else {
      diagnostics.record("trigger", "blocked cameraFresh=\(cameraIsFresh(at: Date()))", at: Date())
      return
    }
    let frameDeadline = !allowed.fire && !cameraIsFresh(at: Date()) ? Date().addingTimeInterval(0.25) : nil
    let waiting = frameDeadline == nil ? "pressed during cooldown" : "waiting for frame"
    triggerHeld = true
    if allowed.fire {fireOnce()}
    diagnostics.record("trigger", allowed.fire ? "pressed" : waiting, at: Date())
    triggerTask = Task { [weak self] in
      var waitingForFrame = frameDeadline != nil
      while !Task.isCancelled {
        do {try await Task.sleep(for: .milliseconds(25))} catch {return}
        guard let self, self.triggerHeld else {return}
        if waitingForFrame, let frameDeadline {
          if Date() > frameDeadline {self.setTriggerHeld(false); return}
          if !self.cameraIsFresh(at: Date()) {continue}
          waitingForFrame = false
        }
        if self.holdingThroughClockSync {continue}
        if !self.worldReady || self.snapshot?.phase != .running || (self.localPlayer?.health ?? 0) <= 0 || (self.localPlayer?.ammo ?? 0) <= 0 {
          self.setTriggerHeld(false); return
        }
        self.fireOnce()
      }
    }
  }

  private func receiveSnapshot(_ value: CombatWire.Snapshot?) {
    snapshot = value
    guard let value else {
      recordStageTransition()
      return
    }
    if value.rules.geometry != "sighting" {
      if !incompatibleRules {
        diagnostics.record("rules", "incompatible geometry=\(Self.geometryName(value.rules.geometry))", at: Date())
      }
      incompatibleRules = true
      message = RealtimeArenaPresentation.Sighting.incompatibleServerMessage
      recordStageTransition()
      combat.stop()
      return
    }
    if reconciledSnapshotRevision != combat.snapshotRevision {
      commands.reconcile(pendingIDs: combat.pendingCommandIDs)
      reconciledSnapshotRevision = combat.snapshotRevision
    }
    if let authorityEpoch, authorityEpoch != value.authorityEpoch {
      lastSubmittedPose = nil; lastPoseDate = nil
      commands = RealtimeCommandState(); actionFeedback = nil; lastLocalFireAtMs = nil; setTriggerHeld(false)
      associatedBody = nil
    }
    authorityEpoch = value.authorityEpoch
    recordStageTransition()
  }
  /// ADR 0013 zero-step Quick Duel: the host starts the round the moment the
  /// sighting gate opens — no second tap after the lobby start. `eligibility`
  /// already gates on host role, every member connected, an unstarted round,
  /// and no pending start command, so a pause/reconnect cannot re-fire once
  /// `roundStartedAtMs` is set.
  private var lastAutoBegin: Date?
  private func autoBeginIfReady() {
    guard eligibility.begin else {return}
    if let last = lastAutoBegin, now.timeIntervalSince(last) < 2 {return}
    lastAutoBegin = now
    beginRound()
  }
  private func tick() {
    guard started, cameraReady else {return}
    let date = Date(); now = date
    if sceneActive, date.timeIntervalSince(cameraLastLiveAt) > (firstFramePending ? 12 : 5), stage != .finished {
      cameraFailed()
      return
    }
    recordStageTransition(at: date)
    commands.tick(at: date); actionFeedback = commands.notice
    refreshAssociation(at: date)
    if sceneActive, stage != .finished, date.timeIntervalSince(lastTrackingSample) >= 2 {
      lastTrackingSample = date
      let camera = cameraIsFresh(at: date) ? "fresh" : targetingSnapshot.cameraRay == nil ? "unavailable" : "late"
      let uncertainty = combat.clockUncertaintyMs
      let timing = uncertainty.isFinite ? String(Int(min(uncertainty, 9999))) : "pending"
      diagnostics.record("tracking",
        "camera=\(camera) body=\(targetingSnapshot.bodyDetected) sighting=\(associatedBody != nil) clock=\(combat.clockReady) uncertaintyMs=\(timing)", at: date)
    }
    // A sighting duel has no shared pose stream. The server uses each
    // action's own camera sample. Avoid queuing idle pose traffic in front
    // of shots. Keep updates for startup and an active shield.
    guard sceneActive, combat.canSubmitSpatialInput, let matchTimeMs,
      snapshot?.roundStartedAtMs == nil || (localPlayer?.shield.activeUntilMs ?? 0) > matchTimeMs,
      let ray = targetingSnapshot.cameraRay,
      submitPose(for: ray, at: date, time: matchTimeMs) != nil else {return}
    autoBeginIfReady()
  }

  /// Actions and the periodic pump share one sequence. A new ray must carry
  /// its own capture time and orientation before the server sees that shot.
  private func submitPose(for ray: TargetingCameraRay, at date: Date, time: Double) -> CombatWire.Pose? {
    guard RealtimeAssociationPolicy.fresh(ray.capturedAt, at: date) else {return nil}
    if ray.capturedAt == lastPoseDate {return lastSubmittedPose}
    guard ray.capturedAt > (lastPoseDate ?? .distantPast),
      let pose = RealtimePoseBuilder.pose(ray: ray, sequence: poseSequence + 1, matchTimeMs: time, now: date),
      combat.submit(.pose(pose, observations: [])) != nil else {return nil}
    poseSequence = pose.sequence; lastSubmittedPose = pose; lastPoseDate = ray.capturedAt
    return pose
  }
  private func refreshAssociation(at date: Date) {
    if let snapshot, let skeleton = targetingSnapshot.skeleton,
      !RealtimeAssociationPolicy.colliders(skeleton).isEmpty,
      let association = RealtimeAssociationPolicy.associateSighting(skeleton: skeleton,
        observationConfidence: targetingSnapshot.confidence, players: snapshot.players,
        localPlayerID: session.playerId, now: date) {
      lastSighting = date
      let current = RealtimeAssociatedBody(association: association, skeleton: skeleton)
      if current != associatedBody {associatedBody = current}
      return
    }
    if associatedBody != nil {associatedBody = nil}
  }
  private func receiveEvents(_ values: [CombatWire.ServerEvent]) {
    var hits: [RealtimeHitFeedback] = []
    for wrapped in values {
      switch wrapped.event {
      case .projectileSpawn(let projectile):
        if projectile.shooterId == session.playerId {
          commands.projectileSpawned(shotID: projectile.shotId, atMs: projectile.spawnedAtMs)
        }
      case .playerChanged(let player):
        if player.playerId == session.playerId {commands.playerChanged(lastFireAtMs: player.lastFireAtMs)}
      case .commandResult(let commandID, _, let playerID, let accepted, let reason):
        guard playerID == session.playerId else {continue}
        if !accepted {
          diagnostics.record("command", "refused reason=\(Self.commandRefusalReason(reason))", at: Date())
        }
        commands.resolve(id: commandID, accepted: accepted, reason: reason, at: Date())
        actionFeedback = commands.notice
        objectWillChange.send()
      case .projectileTerminal(let terminal):
        guard terminal.reason == "bodyHit", terminal.damage > 0, sceneActive, connection == .connected else {continue}
        let incoming = terminal.targetPlayerId == session.playerId
        guard incoming || terminal.shooterId == session.playerId else {continue}
        refreshAssociation(at: Date())
        let skeleton = incoming ? nil : RealtimeAssociationPolicy.hitSkeleton(targetPlayerID: terminal.targetPlayerId,
          association: associatedBody?.association, skeleton: associatedBody?.skeleton, now: Date())
        hits.append(.init(id: wrapped.eventSequence, targetPlayerID: terminal.targetPlayerId,
          zone: terminal.zone.flatMap {TargetingHitZone(rawValue: $0.rawValue)}, damage: terminal.damage, incoming: incoming, skeleton: skeleton))
      default: break
      }
    }
    if !hits.isEmpty {confirmedHits = hits}
  }

  private func recordStageTransition(at date: Date = Date()) {
    let next = stage
    guard next != lastDiagnosticStage else {return}
    if next == .running {lastSighting = date}
    let previous = lastDiagnosticStage.map {String(describing: $0)} ?? "initial"
    diagnostics.record("stage", "\(previous) -> \(String(describing: next))", at: date)
    lastDiagnosticStage = next
  }

  private static func connectionName(_ state: RealtimeConnectionState) -> String {
    switch state {
    case .disconnected: "disconnected"
    case .connecting: "connecting"
    case .synchronizing: "synchronizing"
    case .connected: "connected"
    case .retrying: "retrying"
    case .finished: "finished"
    }
  }

  private static func cameraFailureReason(_ error: Error) -> String {
    switch error as? TargetingSessionError {
    case .cameraPermissionDenied: "permissionDenied"
    case .notConfigured: "notConfigured"
    case nil: "other"
    }
  }

  private static func geometryName(_ geometry: String) -> String {
    switch geometry {
    case "sighting", "trackedBody", "phoneProxy": geometry
    default: "other"
    }
  }

  private static func commandRefusalReason(_ reason: String?) -> String {
    switch reason {
    case "notReady", "trackingLost", "poseStale", "poseMismatch", "notAlive", "protected",
      "cooldown", "reloading", "outOfAmmo", "shieldActive", "abilityCooldown", "projectileLimit",
      "tooLate", "futureInput", "noSighting", "ambiguousTarget", "notHost", "notRunning":
      reason ?? "other"
    default:
      "other"
    }
  }
}
