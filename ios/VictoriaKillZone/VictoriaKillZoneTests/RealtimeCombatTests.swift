import Foundation
import XCTest
@testable import VictoriaKillZone

final class RealtimeCombatTests: XCTestCase {
  func testClockRequiresSeveralFreshBoundedSamples() {
    var clock=CombatClock()
    for index in 0..<3 {
      let sent=Double(1000 + index * 100)
      XCTAssertTrue(clock.observe(localSentMs:sent,serverReceivedMs:sent - 990,serverSentMs:sent - 990,localReceivedMs:sent + 20))
      XCTAssertEqual(clock.isReady(at:sent + 20),index == 2)
    }
    XCTAssertEqual(clock.matchTime(at:1250),250)
    XCTAssertEqual(clock.uncertaintyMs,10)
    XCTAssertFalse(clock.isReady(at:5000))
    clock.reset(); XCTAssertNil(clock.matchTime(at:5000))
  }

  func testSightingAcceptsSteadySixtyMillisecondRoundTripsOnlyAfterFiveSamples() {
    var clock = CombatClock()
    for i in 0..<5 {
      let sent = 1000 + Double(i) * 100
      clock.observe(localSentMs: sent, serverReceivedMs: sent - 970,
        serverSentMs: sent - 970, localReceivedMs: sent + 60)
      XCTAssertFalse(clock.isReady(at: sent + 60))
      XCTAssertEqual(clock.isReady(at: sent + 60, sighting: true), i == 4)
    }
    XCTAssertEqual(clock.uncertaintyMs, 30)
    XCTAssertFalse(clock.isReady(at: 4461, sighting: true))
    clock.observe(localSentMs: 1500, serverReceivedMs: 554, serverSentMs: 554, localReceivedMs: 1560)
    XCTAssertFalse(clock.isReady(at: 1560, sighting: true), "A new offset jump blocks input immediately")
  }

  func testSightingSurvivesOneSlowReplyWithUnchangedOutboundTime() {
    var clock = CombatClock()
    for index in 0..<5 {
      let sent = Double(1000 + index * 100)
      clock.observe(localSentMs: sent, serverReceivedMs: sent + 30, serverSentMs: sent + 30, localReceivedMs: sent + 60)
    }
    XCTAssertTrue(clock.isReady(at: 1460, sighting: true))
    clock.observe(localSentMs: 1500, serverReceivedMs: 1530, serverSentMs: 1530, localReceivedMs: 1605)
    XCTAssertTrue(clock.isReady(at: 1605, sighting: true), "One delayed reply still agrees with the established clock interval")
    XCTAssertEqual(clock.offsetMs, 0)
    XCTAssertFalse(clock.isReady(at: 1605))
  }

  func testSightingRejectsExcessLatencyJitterAndSparseSamples() {
    for (rtt, spacing, offsets) in [(150.0, 100.0, [0,0,0,0,0]),
      (60, 100, [0,18,-17,16,0]), (60, 2000, [0,0,0,0,0])] {
      var clock = CombatClock()
      for (index, delta) in offsets.enumerated() {
        let sent = 1000 + Double(index) * spacing
        let server = sent + rtt / 2 + Double(delta)
        clock.observe(localSentMs: sent, serverReceivedMs: server, serverSentMs: server, localReceivedMs: sent + rtt)
      }
      XCTAssertFalse(clock.isReady(at: 1000 + 4 * spacing + rtt, sighting: true))
    }
  }

  func testOnlyEstablishedSightingMayBridgeBriefJitter() {
    var clock = CombatClock()
    for (i, drift) in [0.0, 0, 0, 0, 0, 15, -14, 0, 16, -18, 17].enumerated() {
      let sent = 1000 + Double(i) * 550
      let server = sent + 45 + drift
      clock.observe(localSentMs: sent, serverReceivedMs: server, serverSentMs: server, localReceivedMs: sent + 90)
      if i == 4 {XCTAssertTrue(clock.isReady(at: sent + 90, sighting: true))}
      if i == 8 {
        XCTAssertFalse(clock.isReady(at: sent + 90, sighting: true))
        XCTAssertTrue(clock.isReady(at: sent + 90, sighting: true, maintaining: true))
        XCTAssertFalse(clock.isReady(at: sent + 90, maintaining: true))
      }
      if i == 10 {XCTAssertFalse(clock.isReady(at: sent + 90, sighting: true, maintaining: true))}
    }
  }

  func testOneLateWorkerTickCannotReplaceOrRefreshAnEstablishedClock() {
    var clock = CombatClock()
    for index in 0..<5 {
      let sent = Double(1000 + index * 100)
      clock.observe(localSentMs: sent, serverReceivedMs: sent + 45, serverSentMs: sent + 45, localReceivedMs: sent + 90)
    }
    XCTAssertTrue(clock.isReady(at: 1490, sighting: true))
    // A faster ping with the server clock 40 ms behind would otherwise
    // displace the working estimate as the new minimum-latency sample.
    XCTAssertFalse(clock.observe(localSentMs: 2000, serverReceivedMs: 2000,
      serverSentMs: 2000, localReceivedMs: 2080, sighting: true, maintaining: true))
    XCTAssertEqual(clock.lastSampleAtMs, 1490)
    XCTAssertEqual(clock.offsetMs, 0)
    XCTAssertTrue(clock.isReady(at: 2080, sighting: true, maintaining: true))
    XCTAssertTrue(clock.observe(localSentMs: 3200, serverReceivedMs: 3200,
      serverSentMs: 3200, localReceivedMs: 3280, sighting: true, maintaining: true))
    XCTAssertFalse(clock.isReady(at: 3280, sighting: true, maintaining: true))
  }

  func testRecurringFastButLateHandshakeSampleCannotStrandDuel() {
    var clock = CombatClock()
    for index in 0..<21 {
      let sent = Double(1000 + index * 300)
      let late = index % 10 == 0
      let server = sent + (late ? 0 : 45)
      let now = sent + (late ? 80 : 90)
      clock.observe(localSentMs: sent, serverReceivedMs: server, serverSentMs: server, localReceivedMs: now,
        sighting: true, maintaining: index > 4)
      if index >= 4 {
        XCTAssertTrue(clock.isReady(at: now, sighting: true, maintaining: index > 4))
        XCTAssertEqual(clock.offsetMs, 0)
      }
    }
  }

  func testClockRejectsImpossibleTimingAndDetectsClockDiscontinuity() {
    var clock=CombatClock()
    XCTAssertFalse(clock.observe(localSentMs:100,serverReceivedMs:100,serverSentMs:99,localReceivedMs:110))
    XCTAssertFalse(clock.observe(localSentMs:100,serverReceivedMs:100,serverSentMs:100,localReceivedMs:99))
    for _ in 0..<3 {_ = clock.observe(localSentMs:1000,serverReceivedMs:10,serverSentMs:10,localReceivedMs:1020)}
    XCTAssertTrue(clock.isReady(at:1020))
    _ = clock.observe(localSentMs:1100,serverReceivedMs:500,serverSentMs:500,localReceivedMs:1120)
    XCTAssertFalse(clock.isReady(at:1120))
  }

  func testClientIntentEncodingMatchesTaggedProtocolAndOmitsIdentity() throws {
    let message=CombatWire.ClientMessage.command(.init(commandId:"c1",clientSequence:1,authorityEpoch:1,frameEpoch:1,sentAtMs:100,command:.fire(shotId:"s1",poseSequence:7,origin:[0,0,0],direction:[0,0,-1])))
    let data=try JSONEncoder().encode(message)
    let root=try XCTUnwrap(JSONSerialization.jsonObject(with:data) as? [String:Any])
    XCTAssertEqual(root["type"] as? String,"command")
    let envelope=try XCTUnwrap(root["envelope"] as? [String:Any])
    XCTAssertNil(envelope["playerId"])
    let command=try XCTUnwrap(envelope["command"] as? [String:Any])
    XCTAssertEqual(command["kind"] as? String,"fire")
    XCTAssertNil(command["damage"])
    XCTAssertNil(command["targetPlayerId"])
  }

  func testFireCommandEncodesSightingObservationOnlyWhenPresent() throws {
    let fire: (CombatWire.Command) throws -> [String:Any] = {command in
      let data=try JSONEncoder().encode(CombatWire.ClientMessage.command(.init(commandId:"c1",clientSequence:1,authorityEpoch:1,frameEpoch:1,sentAtMs:100,command:command)))
      let root=try XCTUnwrap(JSONSerialization.jsonObject(with:data) as? [String:Any])
      let envelope=try XCTUnwrap(root["envelope"] as? [String:Any])
      return try XCTUnwrap(envelope["command"] as? [String:Any])
    }
    // Exact-key wire contract: without an observation the key must be absent.
    let bare=try fire(.fire(shotId:"s1",poseSequence:7,origin:[0,0,0],direction:[0,0,-1]))
    XCTAssertEqual(bare["kind"] as? String,"fire"); XCTAssertNil(bare["observation"])
    let observation=CombatWire.Observation(targetPlayerId:"p2",capturedAtMs:100,associationConfidence:0.9,uncertaintyMeters:0.08,
      colliders:[.init(id:"torso",kind:"capsule",zone:.torso,center:nil,a:[0,0.9,0],b:[0,1.5,0],radius:0.18)])
    let sighted=try fire(.fire(shotId:"s2",poseSequence:8,origin:[0,0,0],direction:[0,0,-1],observation:observation))
    let encoded=try XCTUnwrap(sighted["observation"] as? [String:Any])
    XCTAssertEqual(encoded["targetPlayerId"] as? String,"p2")
    XCTAssertEqual((encoded["colliders"] as? [Any])?.count,1)
  }

  func testRulesValidationAcceptsSightingGeometry() {
    var rules=Self.snapshot().rules; rules.geometry="sighting"
    var snapshot=Self.snapshot(); snapshot.rules=rules
    XCTAssertTrue(CombatWireValidation.valid(snapshot))
    snapshot.rules.geometry="invented"
    XCTAssertFalse(CombatWireValidation.valid(snapshot))
  }

  func testNITokenServerMessageDecodesAndRejectsBadBase64() throws {
    let payload="{\"type\":\"niToken\",\"playerId\":\"p2\",\"token\":\"\(Data([9,8]).base64EncodedString())\"}"
    let message=try JSONDecoder().decode(CombatWire.ServerMessage.self,from:Data(payload.utf8))
    guard case .niToken(let playerId,let data)=message else {return XCTFail("Expected niToken relay")}
    XCTAssertEqual(playerId,"p2"); XCTAssertEqual(data,Data([9,8]))
    XCTAssertThrowsError(try JSONDecoder().decode(CombatWire.ServerMessage.self,
      from:Data("{\"type\":\"niToken\",\"playerId\":\"p2\",\"token\":\"!!!\"}".utf8)))
  }

  func testCollaborationServerMessageDecodesAndRejectsBadBase64() throws {
    let payload="{\"type\":\"collab\",\"playerId\":\"p2\",\"data\":\"\(Data([9,8]).base64EncodedString())\"}"
    let message=try JSONDecoder().decode(CombatWire.ServerMessage.self,from:Data(payload.utf8))
    guard case .collab(let playerId,let data)=message else {return XCTFail("Expected collaboration relay")}
    XCTAssertEqual(playerId,"p2"); XCTAssertEqual(data,Data([9,8]))
    XCTAssertThrowsError(try JSONDecoder().decode(CombatWire.ServerMessage.self,
      from:Data("{\"type\":\"collab\",\"playerId\":\"p2\",\"data\":\"!!!\"}".utf8)))
  }

  func testNITokenValidationBoundsPayloadAndSender() {
    XCTAssertTrue(CombatWireValidation.valid(.niToken(playerId:"p2",
      data:Data(repeating:1,count:CombatWire.maximumNITokenBytes))))
    XCTAssertFalse(CombatWireValidation.valid(.niToken(playerId:"p2",data:Data())))
    XCTAssertFalse(CombatWireValidation.valid(.niToken(playerId:"p2",
      data:Data(repeating:1,count:CombatWire.maximumNITokenBytes + 1))))
    XCTAssertFalse(CombatWireValidation.valid(.niToken(playerId:"",data:Data([1]))))
  }

  func testEventBatchIsAtomicAndReplayDoesNotRepeatPresentation() throws {
    var replica=CombatReplica(matchID:"match",localPlayerID:"p1")
    try replica.replace(Self.snapshot(),eventSequence:0,clientSequence:0)
    let spawn=Self.event(1,.projectileSpawn(Self.projectile()))
    XCTAssertEqual(try replica.apply([spawn]).count,1)
    XCTAssertTrue(try replica.apply([spawn]).isEmpty)
    let terminal=Self.event(2,.projectileTerminal(.init(projectileId:"bullet",shotId:"shot",shooterId:"p1",reason:"bodyHit",atMs:50,position:[0,1,-2],targetPlayerId:"p2",zone:.torso,damage:34)))
    XCTAssertThrowsError(try replica.apply([terminal,Self.event(4,.phaseChanged(.paused,reason:"gap"))]))
    XCTAssertEqual(replica.eventSequence,1)
    XCTAssertEqual(replica.snapshot?.projectiles.count,1)
    XCTAssertEqual(try replica.apply([terminal]).count,1)
    XCTAssertTrue(replica.snapshot?.projectiles.isEmpty == true)
  }

  func testRecoveryCannotAcceptOldAuthorityEventsOrForeignMembers() throws {
    var replica=CombatReplica(matchID:"match",localPlayerID:"p1")
    try replica.replace(Self.snapshot(),eventSequence:0,clientSequence:0)
    var recovered=Self.snapshot(); recovered.authorityEpoch=2; recovered.phase = .paused
    XCTAssertTrue(try replica.replace(recovered,eventSequence:4,clientSequence:2))
    XCTAssertThrowsError(try replica.apply([Self.event(5,.projectileSpawn(Self.projectile()))]))
    var foreign=Self.projectile(); foreign.shooterId="outsider"
    var event=Self.event(5,.projectileSpawn(foreign)); event.authorityEpoch=2
    XCTAssertThrowsError(try replica.apply([event]))
    XCTAssertEqual(replica.eventSequence,4)
  }

  func testProjectileInterpolationChangesOnlyItsOwnWorldline() {
    var bullet=Self.projectile()
    bullet.timeScale=0.25
    XCTAssertEqual(bullet.position(at:1000),[0,1,-2])
    XCTAssertEqual(bullet.position(at:-100),[0,1,0])
    XCTAssertEqual(bullet.position(at:10_000),[0,1,-8])
  }

  func testSnapshotBoundsAndTicketRedaction() throws {
    XCTAssertTrue(CombatWireValidation.valid(Self.snapshot()))
    var invalid=Self.snapshot(); invalid.players += invalid.players
    XCTAssertFalse(CombatWireValidation.valid(invalid))
    let ephemeral=UUID().uuidString
    let ticket=CombatAccessTicket(endpoint:try XCTUnwrap(URL(string:"https://combat.example.test/v1/matches/match/connect")),token:ephemeral,expiresAt:Date(),authorityEpoch:1,frameEpoch:1)
    XCTAssertFalse(ticket.description.contains(ephemeral))
    XCTAssertFalse(ticket.debugDescription.contains(ephemeral))
  }

  static func projectile() -> CombatWire.Projectile {
    .init(projectileId:"bullet",shotId:"shot",shooterId:"p1",spawnedAtMs:0,position:[0,1,0],direction:[0,0,-1],speed:8,segmentStartedAtMs:0,segmentOrigin:[0,1,0],timeScale:1,radius:0.015,expiresAtMs:4000,distanceTravelled:0)
  }
  static func event(_ sequence: Int,_ event: CombatWire.Event) -> CombatWire.ServerEvent {
    .init(v:1,matchId:"match",authorityEpoch:1,frameEpoch:1,eventSequence:sequence,tick:1,matchTimeMs:50,event:event)
  }
  static func snapshot() -> CombatWire.Snapshot {
    let players=(1...2).map {index in
      CombatWire.Player(playerId:"p\(index)",displayName:"Player \(index)",role:index == 1 ? "host" : "player",health:100,ammo:8,kills:0,deaths:0,connected:true,frameReady:true,lastFireAtMs:nil,reloadEndsAtMs:nil,respawnAtMs:nil,protectedUntilMs:nil,shield:.init(activeUntilMs:nil,cooldownUntilMs:0,energy:100),slowFieldReadyAtMs:0)
    }
    let rules=CombatWire.Rules(durationMs:180_000,geometry:"trackedBody",respawnMs:5000,protectionMs:2000,
      weapon:.init(id:"pulse",kind:"projectile",damage:.init(head:75,torso:34,limbs:20),cooldownMs:150,magazine:8,reloadMs:1250,speed:8,projectileRadius:0.015,lifetimeMs:4000,rangeMeters:25),
      shield:.init(radius:0.4,offsetMeters:0.15,durationMs:2000,cooldownMs:8000,energy:100),
      slowField:.init(radius:2,durationMs:2000,cooldownMs:10000,scale:0.25))
    return .init(matchId:"match",authorityEpoch:1,frameEpoch:1,tick:0,matchTimeMs:0,phase:.running,rules:rules,players:players,projectiles:[],slowFields:[])
  }
}
