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
    XCTAssertNil(camera.skeleton(for: upperBody(shoulderConfidence: 0.79), confidence: 1, capturedAt: capturedAt))
    var invalid = matrix_identity_float4x4
    invalid.columns.0.x = .nan
    XCTAssertNil(projection(.portrait, transform: invalid)
      .skeleton(for: upperBody(), confidence: 1, capturedAt: capturedAt))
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
