import Foundation
import simd

struct RealtimeBodyAssociation: Equatable, Sendable {
  let playerID: String
  let confidence: Double
  let handDistanceMeters: Double
  let marginMeters: Double
  let capturedAt: Date
}

/// Conservative identity heuristic in an already independently aligned frame.
/// Hands and phone positions are observed. Distance/margin/radii are gameplay
/// parameters requiring device validation, never a claim of anatomical accuracy.
enum RealtimeAssociationPolicy {
  static let maximumAge = 0.1
  static let maximumHandDistance = 0.45
  static let minimumMargin = 0.35

  /// ADR 0013 sighting geometry: with exactly one remote roster member the
  /// observed body is unambiguous — no phone poses, no shared frame.
  static func associateSighting(skeleton: TargetingSkeleton?, observationConfidence: Double,
                                players: [CombatWire.Player], localPlayerID: String,
                                now: Date) -> RealtimeBodyAssociation? {
    guard let skeleton, fresh(skeleton.capturedAt, at: now),
      observationConfidence.isFinite, observationConfidence >= 0.8 else {return nil}
    let remote = players.filter {$0.playerId != localPlayerID}
    guard remote.count == 1, let target = remote.first, target.connected else {return nil}
    return RealtimeBodyAssociation(playerID: target.playerId, confidence: observationConfidence,
      handDistanceMeters: 0, marginMeters: .infinity, capturedAt: skeleton.capturedAt)
  }

  static func colliders(_ skeleton: TargetingSkeleton) -> [CombatWire.Collider] {
    var result: [CombatWire.Collider] = []
    if let head = skeleton.position(of: "head"), valid(head) {
      result.append(.init(id: "head", kind: "sphere", zone: .head, center: values(head), a: nil, b: nil, radius: 0.12))
    }
    let pairs: [(String, String, String, HitZone, Double)] = [
      ("torso", "root", "neck_1_joint", .torso, 0.18),
      ("left-upper-arm", "left_arm_joint", "left_forearm_joint", .limbs, 0.065),
      ("left-forearm", "left_forearm_joint", "leftHand", .limbs, 0.055),
      ("right-upper-arm", "right_arm_joint", "right_forearm_joint", .limbs, 0.065),
      ("right-forearm", "right_forearm_joint", "rightHand", .limbs, 0.055),
      ("left-thigh", "left_upLeg_joint", "left_leg_joint", .limbs, 0.09),
      ("left-shin", "left_leg_joint", "leftFoot", .limbs, 0.07),
      ("right-thigh", "right_upLeg_joint", "right_leg_joint", .limbs, 0.09),
      ("right-shin", "right_leg_joint", "rightFoot", .limbs, 0.07),
    ]
    for (id, from, to, zone, radius) in pairs {
      guard let a = skeleton.position(of: from), let b = skeleton.position(of: to), valid(a), valid(b),
        distance(a, b) >= 0.02, distance(a, b) <= 3 else {continue}
      result.append(.init(id: id, kind: "capsule", zone: zone, center: nil, a: values(a), b: values(b), radius: radius))
    }
    // Both shoulders may be visible when the neck or hips are occluded. Do not
    // extend this short observed segment down behind the furniture.
    if !result.contains(where: { $0.zone == .torso }),
      let a = skeleton.position(of: "left_arm_joint"),
      let b = skeleton.position(of: "right_arm_joint"),
      valid(a), valid(b), (0.12...0.75).contains(distance(a, b)) {
      result.append(.init(id: "torso", kind: "capsule", zone: .torso,
        center: nil, a: values(a), b: values(b), radius: 0.075))
    }
    return result
  }

  static func hitSkeleton(targetPlayerID: String?, association: RealtimeBodyAssociation?, skeleton: TargetingSkeleton?, now: Date) -> TargetingSkeleton? {
    guard let targetPlayerID, let association, association.playerID == targetPlayerID,
      fresh(association.capturedAt, at: now), let skeleton, fresh(skeleton.capturedAt, at: now) else {return nil}
    return skeleton
  }

  static func fresh(_ capturedAt: Date, at now: Date) -> Bool {
    let age = now.timeIntervalSince(capturedAt)
    return age.isFinite && age >= 0 && age <= maximumAge
  }
  private static func values(_ p: TargetingVector3) -> [Double] {[p.x, p.y, p.z]}
  private static func valid(_ p: TargetingVector3) -> Bool {[p.x, p.y, p.z].allSatisfy {$0.isFinite && abs($0) <= 1000}}
  private static func distance(_ a: TargetingVector3, _ b: TargetingVector3) -> Double {
    let delta = a - b; return sqrt(delta.dot(delta))
  }
}

enum RealtimePoseBuilder {
  /// Sighting poses come from the local camera ray; the shared frame never
  /// exists, so only self-consistency against the shooter's own stream matters.
  static func pose(ray: TargetingCameraRay, sequence: Int, matchTimeMs: Double, now: Date) -> CombatWire.Pose? {
    guard RealtimeAssociationPolicy.fresh(ray.capturedAt, at: now), matchTimeMs.isFinite else {return nil}
    let forward = SIMD3<Double>(0, 0, -1)
    let vector = SIMD3(ray.direction.x, ray.direction.y, ray.direction.z)
    guard [vector.x, vector.y, vector.z].allSatisfy(\.isFinite), simd_length(vector) > 1e-9 else {return nil}
    let direction = simd_normalize(vector)
    let axis = simd_cross(forward, direction)
    let q = simd_normalize(simd_quaternion(SIMD4(axis.x, axis.y, axis.z, 1 + simd_dot(forward, direction)))).vector
    let captured = matchTimeMs - now.timeIntervalSince(ray.capturedAt) * 1000
    guard captured >= 0, [q.x, q.y, q.z, q.w].allSatisfy(\.isFinite) else {return nil}
    return .init(sequence: sequence, capturedAtMs: captured,
      position: [ray.origin.x, ray.origin.y, ray.origin.z], orientation: [q.x, q.y, q.z, q.w], tracking: "normal")
  }
}
