import Foundation
import XCTest
@testable import VictoriaKillZone

final class RealtimeCommandStateTests: XCTestCase {
  private let now = Date(timeIntervalSince1970: 5000)

  func testLatePositionIsDistinctFromLosingSightAndReturnsTheRound() {
    var state = RealtimeCommandState()
    for reason in ["poseStale", "poseMismatch", "trackingLost"] {
      state.queued(.fire, id: reason)
      state.resolve(id: reason, accepted: false, reason: reason, at: now)
      XCTAssertTrue(state.notice?.contains("Hold Fire") == true)
      XCTAssertEqual(state.availableAmmo(8), 8)
    }
    state.queued(.reload, id: "reload")
    state.resolve(id: "reload", accepted: false, reason: "poseStale", at: now)
    XCTAssertEqual(state.notice, "Camera update arrived late. Try again.")
  }

  func testAcceptedShotClearsNoSightingAndCannotBeOverwrittenByOldResult() {
    var state = RealtimeCommandState()
    for id in ["a", "b", "c"] { state.queued(.fire, id: id) }
    state.resolve(id: "a", accepted: false, reason: "noSighting", at: now)
    XCTAssertEqual(state.notice, "Shot blocked. Fire when the crosshair turns green.")
    state.resolve(id: "c", accepted: true, reason: nil, at: now)
    state.resolve(id: "b", accepted: false, reason: "noSighting", at: now)
    XCTAssertNil(state.notice)
  }

  func testUnconfirmedShotsReserveMagazineUntilAuthorityResult() {
    var commands = RealtimeCommandState()
    for index in 0..<8 {commands.queued(.fire, id: "shot-\(index)")}
    XCTAssertEqual(commands.availableAmmo(8), 0)
    commands.resolve(id: "shot-0", accepted: true, reason: nil, at: now)
    XCTAssertEqual(commands.availableAmmo(7), 0, "Accepted shot consumes authority ammo and releases only its reservation")
    commands.resolve(id: "shot-1", accepted: false, reason: "cooldown", at: now)
    XCTAssertEqual(commands.availableAmmo(7), 1, "A refusal returns the local reservation without granting authority ammo")
    XCTAssertEqual(commands.availableAmmo(0), 0)
  }

  func testPendingBeginResolvesToActionableFeedbackWithoutChangingGamePhase() {
    var commands = RealtimeCommandState()
    commands.queued(.start, id: "begin")
    XCTAssertTrue(commands.contains(.start))
    commands.resolve(id: "begin", accepted: false, reason: "notReady", at: now)
    XCTAssertFalse(commands.contains(.start))
    XCTAssertEqual(commands.notice, "Keep the game open on both phones. The host will retry automatically.")
    commands.tick(at: now.addingTimeInterval(3.9)); XCTAssertNotNil(commands.notice)
    commands.tick(at: now.addingTimeInterval(4)); XCTAssertNil(commands.notice)
  }

  func testSplitSpawnPlayerAndResultBatchesNeverDoubleReserveAcceptedAmmo() {
    var commands = RealtimeCommandState()
    commands.queued(.fire, id: "command", shotID: "shot")
    XCTAssertEqual(commands.availableAmmo(2), 1)
    commands.projectileSpawned(shotID: "shot", atMs: 1000)
    XCTAssertEqual(commands.availableAmmo(2), 1, "Spawn alone does not mean the player update arrived")
    commands.playerChanged(lastFireAtMs: 900)
    XCTAssertEqual(commands.availableAmmo(2), 1, "An older player change cannot release this reservation")
    commands.playerChanged(lastFireAtMs: 1000)
    XCTAssertEqual(commands.availableAmmo(1), 1, "Player state already includes accepted ammo consumption")
    commands.queued(.fire, id: "next", shotID: "next-shot")
    XCTAssertEqual(commands.availableAmmo(1), 0)
    commands.resolve(id: "command", accepted: true, reason: nil, at: now)
    XCTAssertEqual(commands.availableAmmo(1), 0, "Late result releases no extra ammunition")
  }

  func testReplayAndOldResultsCannotReplaceNewerActionFeedback() {
    var commands = RealtimeCommandState()
    commands.queued(.fire, id: "older"); commands.queued(.slowField, id: "newer")
    commands.resolve(id: "newer", accepted: false, reason: "abilityCooldown", at: now)
    let notice = commands.notice
    commands.resolve(id: "older", accepted: false, reason: "outOfAmmo", at: now)
    commands.resolve(id: "newer", accepted: false, reason: "private raw error", at: now)
    XCTAssertEqual(commands.notice, notice)
  }

  func testSnapshotReleasesReflectedActionsButRetainsExactReplayReservations() {
    var commands = RealtimeCommandState()
    commands.queued(.fire, id: "committed"); commands.queued(.fire, id: "retry")
    commands.queued(.reload, id: "reload")
    commands.reconcile(pendingIDs: ["retry"])
    XCTAssertEqual(commands.availableAmmo(7), 6)
    XCTAssertFalse(commands.contains(.reload))
    commands.resolve(id: "retry", accepted: false, reason: "tooLate", at: now)
    XCTAssertEqual(commands.availableAmmo(7), 7)
    XCTAssertNotNil(commands.notice)
  }

  func testUnknownFailureDoesNotExposeRawTransportText() {
    var commands = RealtimeCommandState()
    commands.queued(.start, id: "begin")
    commands.resolve(id: "begin", accepted: false, reason: "untrusted transport text", at: now)
    XCTAssertEqual(commands.notice, "The action was not accepted. Try again when the arena is ready.")
  }

}
