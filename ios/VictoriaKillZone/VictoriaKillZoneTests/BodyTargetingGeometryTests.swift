import Foundation
import simd
import XCTest

@testable import VictoriaKillZone

final class BodyTargetingGeometryTests: XCTestCase {
  private let capturedAt = Date(timeIntervalSince1970: 1_000)

  func testRayStraightAtHeadSphereReturnsHead() {
    XCTAssertEqual(
      BodyTargetingGeometry.aimZone(
        joints: joints(headY: 1, neckY: 0.7),
        ray: ray(y: 1)
      ),
      .head
    )
  }

  func testRayAtMidTorsoReturnsTorso() {
    XCTAssertEqual(
      BodyTargetingGeometry.aimZone(
        joints: joints(headY: 1, neckY: 0.7),
        ray: ray(y: 0.35)
      ),
      .torso
    )
  }

  func testRayOneMeterToTheSideMisses() {
    XCTAssertNil(
      BodyTargetingGeometry.aimZone(
        joints: joints(headY: 1, neckY: 0.7),
        ray: TargetingCameraRay(
          origin: TargetingVector3(x: 1, y: 0, z: 0),
          direction: TargetingVector3(x: 0, y: 0, z: -1),
          capturedAt: capturedAt
        )
      )
    )
  }

  func testRayAtLegsOrOuterBodyReturnsLimbs() {
    XCTAssertEqual(
      BodyTargetingGeometry.aimZone(joints: joints(headY: 1, neckY: 0.7), ray: ray(y: -0.5)),
      .limbs
    )
    XCTAssertEqual(
      BodyTargetingGeometry.aimZone(
        joints: joints(headY: 1, neckY: 0.7),
        ray: TargetingCameraRay(
          origin: TargetingVector3(x: 0.3, y: 0.4, z: 0),
          direction: TargetingVector3(x: 0, y: 0, z: -1),
          capturedAt: capturedAt
        )
      ),
      .limbs
    )
  }

  func testDegenerateCapsuleFallsBackToSphere() {
    let point = TargetingVector3(x: 0, y: 0.5, z: -2)
    XCTAssertTrue(
      BodyTargetingGeometry.rayIntersectsCapsule(
        ray(y: 0.5),
        start: point,
        end: point,
        radius: 0.18
      )
    )
  }

  func testHeadTakesPrecedenceWhenBothZonesIntersect() {
    XCTAssertEqual(
      BodyTargetingGeometry.aimZone(
        joints: joints(headY: 0.8, neckY: 0.7),
        ray: ray(y: 0.8)
      ),
      .head
    )
  }

  func testIncompleteARAnchorFallsThroughToVisionUntilItHasMeasuredBodyGeometry() {
    let root = TargetingVector3(x: 0, y: 0, z: -2)
    var points = ["root": root]
    func observation() -> TargetingObservation? {
      BodyTargetingGeometry.observation(joints: points, isTracked: true, ray: ray(y: 0),
        project: { _ in nil }, capturedAt: capturedAt)
    }

    XCTAssertNil(observation())
    points["spine_7_joint"] = .init(x: 0, y: 0.5, z: -2)
    points["left_arm_joint"] = .init(x: -0.2, y: 0.6, z: -2)
    points["left_forearm_joint"] = .init(x: -0.3, y: 0.4, z: -2)
    XCTAssertNil(observation(), "A usable limb alone must not suppress Vision")
    points["neck_1_joint"] = root
    points["right_arm_joint"] = .init(x: -0.18, y: 0.6, z: -2)
    points["head"] = .init(x: .nan, y: 1, z: -2)
    XCTAssertNil(observation(), "Degenerate segments and an invalid head cannot grant precedence")

    points["head"] = nil
    points["neck_1_joint"] = nil
    points["right_arm_joint"] = .init(x: 0.2, y: 0.6, z: -2)
    XCTAssertNotNil(observation())
    points = ["root": root, "neck_1_joint": .init(x: 0, y: 0.6, z: -2)]
    XCTAssertNotNil(observation())
    XCTAssertNil(observation()?.skeleton?.position(of: "head"))
    points = ["root": root, "head": .init(x: 0, y: 1, z: -2)]
    XCTAssertNotNil(observation())
  }

  func testVisionInvertsRearCameraRotationBeforeApplyingIntrinsics() {
    let oriented: [(VisionSightingProjection.Orientation, Double, Double, Double)] = [
      (.landscapeRight, 0.25, 0.8, 2), (.landscapeLeft, 0.75, 0.2, 2),
      (.portrait, 0.8, 0.75, 0.5), (.upsideDown, 0.2, 0.25, 0.5),
    ]
    for (orientation, x, y, aspect) in oriented {
      let raw = orientation.sensorPoint(.init(x: x, y: y, confidence: 1))
      XCTAssertEqual(raw.x, 0.25, accuracy: 1e-6)
      XCTAssertEqual(raw.y, 0.2, accuracy: 1e-6)
      XCTAssertEqual(projection(orientation).imageAspect, aspect)
    }
  }

  func testVisionSeatedPoseUsesCaptureTransformAndOnlyMeasuredJoints() throws {
    var transform = matrix_identity_float4x4
    transform.columns.3 = SIMD4(1, 2, 3, 1)
    let camera = projection(.landscapeRight, transform: transform)
    let skeleton = try XCTUnwrap(camera.skeleton(for: upperBody(), confidence: 0.91, capturedAt: capturedAt))
    XCTAssertEqual(skeleton.capturedAt, capturedAt)
    XCTAssertNil(skeleton.position(of: "root"))
    XCTAssertNil(skeleton.position(of: "leftHand"))
    XCTAssertNil(skeleton.position(of: "leftFoot"))
    let left = try XCTUnwrap(skeleton.position(of: "left_arm_joint"))
    let right = try XCTUnwrap(skeleton.position(of: "right_arm_joint"))
    XCTAssertEqual(left.x, 0.78, accuracy: 1e-5)
    XCTAssertEqual(right.x, 1.22, accuracy: 1e-5)
    XCTAssertEqual(left.y, 2, accuracy: 1e-5)
    XCTAssertEqual(left.z, 0.8, accuracy: 1e-5)
    let head = try XCTUnwrap(skeleton.position(of: "head"))
    XCTAssertEqual(head.y, 2.22, accuracy: 1e-5)
    XCTAssertEqual(head.z, left.z)
    let shooter = TargetingVector3(x: 1, y: 2, z: 3)
    let hit = TargetingCameraRay(origin: shooter, direction: .init(x: 0, y: 0, z: -1), capturedAt: capturedAt)
    let miss = TargetingCameraRay(origin: shooter, direction: .init(x: 0.6, y: 0, z: -0.8), capturedAt: capturedAt)
    XCTAssertTrue(BodyTargetingGeometry.rayIntersectsCapsule(hit, start: left, end: right, radius: 0.07))
    XCTAssertFalse(BodyTargetingGeometry.rayIntersectsCapsule(miss, start: left, end: right, radius: 0.07))
    XCTAssertTrue(skeleton.bones.allSatisfy {
      skeleton.position(of: $0.from) != nil && skeleton.position(of: $0.to) != nil
    })
  }

  func testVisionRejectsWeakBodiesShouldersAndDegenerateProjection() {
    let camera = projection(.landscapeRight)
    XCTAssertNil(camera.skeleton(for: upperBody(), confidence: 0.79, capturedAt: capturedAt))
    for x in [Double.nan, -0.1, 0.55] {
      XCTAssertNil(camera.skeleton(for: upperBody(leftX: x), confidence: 1, capturedAt: capturedAt))
    }
    XCTAssertNil(camera.skeleton(for: upperBody(shoulderConfidence: 0.44), confidence: 1, capturedAt: capturedAt))
    var invalid = matrix_identity_float4x4
    invalid.columns.0.x = .nan
    XCTAssertNil(projection(.portrait, transform: invalid)
      .skeleton(for: upperBody(), confidence: 1, capturedAt: capturedAt))
  }

  func testVisionRequiresTheSameThirdLandmarkAndRejectsSwappedShoulders() {
    let camera = projection(.landscapeRight)
    let pose = upperBody()
    func without(_ key: String) -> TargetingPose2D {
      .init(joints: pose.joints.filter { $0.key != key }, bones: pose.bones, imageAspect: pose.imageAspect)
    }
    XCTAssertNil(camera.agreement(between: without("nose"), and: without("neck"), previousProjection: camera))
    XCTAssertNil(camera.agreement(between: without("leftShoulder"), and: pose, previousProjection: camera))
    var swapped = pose.joints
    swapped["rightShoulder"] = pose.joints["leftShoulder"]
    swapped["leftShoulder"] = pose.joints["rightShoulder"]
    let reversed = TargetingPose2D(joints: swapped, bones: pose.bones, imageAspect: pose.imageAspect)
    XCTAssertEqual(camera.agreement(between: pose, and: reversed, previousProjection: camera)?.confidence, 0)
  }

  func testVisionCompensatesForCameraPanButRejectsRealSubjectMovement() {
    var machine = TargetingStateMachine(now: capturedAt)
    machine.sessionStarted(at: capturedAt)
    func observe(_ time: Double, _ pose: TargetingPose2D, _ camera: VisionSightingProjection) {
      let now = capturedAt.addingTimeInterval(time)
      machine.ingestVision(.init(capturedAt: now, bodyConfidence: 0.67, torsoConfidence: nil,
        bodyBounds: .init(minX: 0.3, minY: 0.4, width: 0.4, height: 0.2), torsoBounds: nil,
        pose2D: pose), projection: camera, evaluatedAt: now)
    }
    let initial = projection(.landscapeRight)
    let yaw = 0.09
    let transform = simd_float4x4(simd_quatf(angle: Float(yaw), axis: SIMD3(0, 1, 0)))
    let panned = projection(.landscapeRight, transform: transform)
    let pose = upperBody()
    // A fixed subject seen after yawing the camera. This fixture has fx = fy
    // equal to the image height and a centered principal point.
    let points = pose.joints.mapValues { point -> NormalizedTargetingPoint in
      let u = 2 * (point.x - 0.5)
      let depth = cos(yaw) - sin(yaw) * u
      return .init(x: 0.5 + (cos(yaw) * u + sin(yaw)) / (2 * depth),
        y: 0.5 + (point.y - 0.5) / depth, confidence: point.confidence)
    }
    let shifted = TargetingPose2D(joints: points, bones: pose.bones, imageAspect: pose.imageAspect)

    observe(0, pose, initial)
    XCTAssertNil(machine.snapshot.skeleton)
    observe(0.06, shifted, panned)
    XCTAssertNotNil(machine.snapshot.skeleton)
    XCTAssertEqual(machine.snapshot.confidence, 1, accuracy: 1e-5)
    observe(0.12, pose, initial)
    XCTAssertNotNil(machine.snapshot.skeleton)
    observe(0.18, pose, panned)
    XCTAssertNil(machine.snapshot.skeleton, "A subject following the pan moved in world space")
    observe(0.24, pose, panned)
    XCTAssertNotNil(machine.snapshot.skeleton)
    observe(0.30, pose, projection(.landscapeLeft, transform: transform))
    XCTAssertNil(machine.snapshot.skeleton, "An interface rotation starts a new observation pair")
  }

  func testStableNeckPreservesShouldersWithoutProjectingAnUnsteadyHead() throws {
    let camera = projection(.landscapeRight)
    var machine = TargetingStateMachine(now: capturedAt)
    machine.sessionStarted(at: capturedAt)
    func observe(_ time: Double, noseX: Double, neckX: Double) {
      let now = capturedAt.addingTimeInterval(time)
      var joints = upperBody().joints
      joints["nose"] = .init(x: noseX, y: 0.6, confidence: 0.9)
      joints["neck"] = .init(x: neckX, y: 0.5, confidence: 0.9)
      let pose = TargetingPose2D(joints: joints, bones: TargetingPose2D.visionBones, imageAspect: 2)
      machine.ingestVision(.init(capturedAt: now, bodyConfidence: 0.8, torsoConfidence: nil,
        bodyBounds: .init(minX: 0.3, minY: 0.4, width: 0.25, height: 0.2), torsoBounds: nil,
        pose2D: pose), projection: camera, evaluatedAt: now)
    }

    observe(0, noseX: 0.5, neckX: 0.5)
    observe(0.06, noseX: 0.53, neckX: 0.51)
    let body = try XCTUnwrap(machine.snapshot.skeleton)
    XCTAssertEqual(machine.snapshot.confidence, 0.9, accuracy: 0.001)
    XCTAssertNotNil(body.position(of: "left_arm_joint"))
    XCTAssertNotNil(body.position(of: "right_arm_joint"))
    XCTAssertNotNil(body.position(of: "neck_1_joint"))
    XCTAssertNil(body.position(of: "head"))
    XCTAssertFalse(body.bones.contains { $0.from == "head" || $0.to == "head" })
    observe(0.12, noseX: 0.53, neckX: 0.51)
    XCTAssertNotNil(machine.snapshot.skeleton?.position(of: "head"))
    observe(0.18, noseX: 0.50, neckX: 0.48)
    XCTAssertNil(machine.snapshot.skeleton)
  }

  func testWeakUnrelatedJointsDoNotDiscardTheFirstUpperBodySample() {
    let camera = projection(.landscapeRight)
    var machine = TargetingStateMachine(now: capturedAt)
    machine.sessionStarted(at: capturedAt)
    func observe(_ time: Double, neck: Double = 0.50) {
      let now = capturedAt.addingTimeInterval(time)
      let pose = TargetingPose2D(joints: [
        "leftShoulder": .init(x: 0.45, y: 0.5, confidence: 0.52),
        "rightShoulder": .init(x: 0.55, y: 0.5, confidence: 0.49),
        "neck": .init(x: 0.5, y: 0.5, confidence: neck),
        "leftWrist": .init(x: 0.3, y: 0.4, confidence: 0.22),
        "rightWrist": .init(x: 0.7, y: 0.4, confidence: 0.25),
      ], bones: TargetingPose2D.visionBones, imageAspect: 2)
      let mean = pose.joints.values.map(\.confidence).reduce(0, +) / Double(pose.joints.count)
      XCTAssertLessThan(mean, TargetingThresholds.phaseZero.bodyConfidence)
      machine.ingestVision(.init(capturedAt: now, bodyConfidence: mean, torsoConfidence: nil,
        bodyBounds: .init(minX: 0.3, minY: 0.4, width: 0.4, height: 0.1), torsoBounds: nil,
        pose2D: pose), projection: camera, evaluatedAt: now)
    }

    observe(0)
    XCTAssertNotNil(machine.snapshot.pose2D)
    XCTAssertNil(machine.snapshot.skeleton)
    XCTAssertEqual(machine.snapshot.confidence, 0.49)
    observe(0.06)
    XCTAssertNotNil(machine.snapshot.skeleton)
    XCTAssertNil(machine.snapshot.aimClaim, "Weak whole-pose bounds cannot grant a classic limb hit")
    XCTAssertNil(machine.snapshot.skeleton?.position(of: "leftHand"))
    observe(0.12, neck: 0.44)
    XCTAssertNil(machine.snapshot.pose2D)
    XCTAssertNil(machine.snapshot.skeleton)
    observe(0.18)
    XCTAssertNil(machine.snapshot.skeleton)
  }

  func testVisionUsesConsecutiveMeasuredShouldersWithoutCarryingJointsForward() throws {
    let camera = projection(.landscapeRight)
    var machine = TargetingStateMachine(now: capturedAt)
    machine.sessionStarted(at: capturedAt)
    func observe(_ time: Double, x: Double = 0.45, shoulder: Double = 0.71, nose: Double = 0.82) {
      let now = capturedAt.addingTimeInterval(time)
      let pose = TargetingPose2D(joints: [
        "leftShoulder": .init(x: x, y: 0.5, confidence: shoulder),
        "rightShoulder": .init(x: 0.55, y: 0.5, confidence: 0.74),
        "neck": .init(x: 0.5, y: 0.5, confidence: 0.67),
        "nose": .init(x: 0.5, y: 0.6, confidence: nose),
        "leftWrist": .init(x: 0.3, y: 0.4, confidence: 0.24)
      ], bones: TargetingPose2D.visionBones, imageAspect: 2)
      machine.ingestVision(.init(capturedAt: now, bodyConfidence: 0.67, torsoConfidence: nil,
        bodyBounds: .init(minX: 0.3, minY: 0.4, width: 0.25, height: 0.2), torsoBounds: nil,
        pose2D: pose), projection: camera, evaluatedAt: now)
    }
    observe(0)
    XCTAssertNil(machine.snapshot.skeleton)
    observe(0.06, x: 0.44)
    XCTAssertEqual(machine.snapshot.confidence, 0.9, accuracy: 0.001)
    let body = try XCTUnwrap(machine.snapshot.skeleton)
    XCTAssertEqual(body.capturedAt, capturedAt.addingTimeInterval(0.06))
    XCTAssertNotNil(body.position(of: "head"))
    XCTAssertNil(body.position(of: "leftHand"))
    observe(0.12, nose: 0.59)
    XCTAssertNotNil(machine.snapshot.skeleton)
    XCTAssertNil(machine.snapshot.skeleton?.position(of: "head"))
    observe(0.18, shoulder: 0.44)
    XCTAssertNil(machine.snapshot.skeleton)
    observe(0.24)
    XCTAssertNil(machine.snapshot.skeleton)
    observe(0.30, x: 0.40)
    XCTAssertNil(machine.snapshot.skeleton)
    observe(0.45, x: 0.40)
    XCTAssertNil(machine.snapshot.skeleton)
    observe(0.51, x: 0.40)
    XCTAssertNotNil(machine.snapshot.skeleton)
    let empty = capturedAt.addingTimeInterval(0.53)
    machine.noBodyObserved(capturedAt: empty, evaluatedAt: empty)
    XCTAssertNil(machine.snapshot.skeleton)
    observe(0.57, x: 0.40)
    XCTAssertNil(machine.snapshot.skeleton)
    machine.sessionBecameUnavailable(at: capturedAt.addingTimeInterval(0.58))
    observe(0.63, x: 0.40)
    XCTAssertNil(machine.snapshot.skeleton)
  }

  private func projection(_ orientation: VisionSightingProjection.Orientation,
                          transform: simd_float4x4 = matrix_identity_float4x4) -> VisionSightingProjection {
    VisionSightingProjection(orientation: orientation, resolution: CGSize(width: 1000, height: 500),
      intrinsics: simd_float3x3(columns: (SIMD3(500, 0, 0), SIMD3(0, 500, 0), SIMD3(500, 250, 1))),
      cameraToWorld: transform)
  }

  private func upperBody(leftX: Double = 0.45, shoulderConfidence: Double = 1) -> TargetingPose2D {
    TargetingPose2D(joints: [
      "leftShoulder": .init(x: leftX, y: 0.5, confidence: shoulderConfidence),
      "rightShoulder": .init(x: 0.55, y: 0.5, confidence: 1),
      "neck": .init(x: 0.5, y: 0.5, confidence: 1),
      "nose": .init(x: 0.5, y: 0.6, confidence: 1),
      "leftWrist": .init(x: 0.3, y: 0.4, confidence: 0.4),
    ], bones: TargetingPose2D.visionBones, imageAspect: 2)
  }

  private func joints(headY: Double, neckY: Double) -> [String: TargetingVector3] {
    [
      "head": TargetingVector3(x: 0, y: headY, z: -2),
      "neck_1_joint": TargetingVector3(x: 0, y: neckY, z: -2),
      "root": TargetingVector3(x: 0, y: 0, z: -2),
    ]
  }

  private func ray(y: Double) -> TargetingCameraRay {
    TargetingCameraRay(
      origin: TargetingVector3(x: 0, y: y, z: 0),
      direction: TargetingVector3(x: 0, y: 0, z: -1),
      capturedAt: capturedAt
    )
  }
}
