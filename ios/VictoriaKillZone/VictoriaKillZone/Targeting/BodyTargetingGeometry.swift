import Foundation
import simd

enum BodyTargetingGeometry {
  /// Only measured joints that can form a head or torso collider should
  /// take precedence over Vision. A tracked root or a limb alone cannot.
  private static func hasBodyGeometry(_ joints: [String: TargetingVector3]) -> Bool {
    func measured(_ name: String) -> TargetingVector3? {
      guard let point = joints[name],
        [point.x, point.y, point.z].allSatisfy({ $0.isFinite && abs($0) <= 1_000 })
      else { return nil }
      return point
    }
    func segment(_ from: String, _ to: String, length: ClosedRange<Double>) -> Bool {
      guard let a = measured(from), let b = measured(to) else { return false }
      let delta = b - a
      return length.contains(sqrt(delta.dot(delta)))
    }
    return measured("head") != nil
      || segment("root", "neck_1_joint", length: 0.02...3)
      || segment("left_arm_joint", "right_arm_joint", length: 0.12...0.75)
  }

  static func observation(
    joints: [String: TargetingVector3],
    isTracked: Bool,
    ray: TargetingCameraRay,
    project: (TargetingVector3) -> NormalizedTargetingPoint?,
    capturedAt: Date
  ) -> TargetingObservation? {
    guard let root = joints["root"], hasBodyGeometry(joints) else { return nil }
    let neck = joints["neck_1_joint"]
    let head = joints["head"] ?? neck.map {
      TargetingVector3(x: $0.x, y: $0.y + 0.15, z: $0.z)
    }
    let projectedHead = head.flatMap(project)
    let projectedRoot = project(root)
    let projectedNeck = neck.flatMap(project)
    let projectedBody = [projectedHead, projectedRoot].compactMap { $0 }
    let bodyBounds = rectangle(from: projectedBody, padding: 0.15)

    let headRegion: NormalizedTargetingEllipse?
    if let head, let center = projectedHead {
      let horizontal = project(head + TargetingVector3(x: 0.12, y: 0, z: 0))
      let vertical = project(head + TargetingVector3(x: 0, y: 0.12, z: 0))
      let radiusX = horizontal.map { abs($0.x - center.x) } ?? 0
      let radiusY = vertical.map { abs($0.y - center.y) } ?? 0
      headRegion = NormalizedTargetingEllipse(
        centerX: center.x,
        centerY: center.y,
        radiusX: radiusX,
        radiusY: radiusY
      )
    } else {
      headRegion = nil
    }

    let torsoProjection = torsoPoints(root: root, neck: neck, project: project)
    let torsoBounds = neck.map { _ in rectangle(from: torsoProjection, padding: 0) }
    let torsoRegion = torsoBounds.map { bounds in
      NormalizedTargetingPolygon(points: [
        NormalizedTargetingPoint(
          x: bounds.minX,
          y: bounds.minY,
          confidence: torsoProjection.map(\.confidence).min() ?? 0
        ),
        NormalizedTargetingPoint(
          x: bounds.minX + bounds.width,
          y: bounds.minY,
          confidence: torsoProjection.map(\.confidence).min() ?? 0
        ),
        NormalizedTargetingPoint(
          x: bounds.minX + bounds.width,
          y: bounds.minY + bounds.height,
          confidence: torsoProjection.map(\.confidence).min() ?? 0
        ),
        NormalizedTargetingPoint(
          x: bounds.minX,
          y: bounds.minY + bounds.height,
          confidence: torsoProjection.map(\.confidence).min() ?? 0
        ),
      ])
    }

    let boneNames = [
      ("head", "neck_1_joint"), ("neck_1_joint", "spine_7_joint"),
      ("spine_7_joint", "root"), ("neck_1_joint", "leftShoulder"),
      ("leftShoulder", "left_arm_joint"), ("left_arm_joint", "left_forearm_joint"),
      ("left_forearm_joint", "leftHand"), ("neck_1_joint", "rightShoulder"),
      ("rightShoulder", "right_arm_joint"), ("right_arm_joint", "right_forearm_joint"),
      ("right_forearm_joint", "rightHand"), ("root", "left_upLeg_joint"),
      ("left_upLeg_joint", "left_leg_joint"), ("left_leg_joint", "leftFoot"),
      ("root", "right_upLeg_joint"), ("right_upLeg_joint", "right_leg_joint"),
      ("right_leg_joint", "rightFoot"),
    ]
    let skeleton = TargetingSkeleton(
      joints: joints.map { TargetingSkeletonJoint(name: $0.key, position: $0.value) }
        .sorted { $0.name < $1.name },
      bones: boneNames.map { TargetingSkeletonBone(from: $0.0, to: $0.1) },
      capturedAt: capturedAt
    )

    return TargetingObservation(
      capturedAt: capturedAt,
      bodyConfidence: isTracked ? 0.9 : 0.5,
      headConfidence: joints["head"].map { _ in 0.9 },
      torsoConfidence: 0.9,
      bodyBounds: bodyBounds,
      torsoBounds: torsoBounds,
      headRegion: headRegion,
      torsoRegion: torsoRegion,
      aimZone3D: aimZone(joints: joints, ray: ray),
      skeleton: skeleton
    )
  }

  static func aimZone(
    joints: [String: TargetingVector3],
    ray: TargetingCameraRay
  ) -> TargetingHitZone? {
    guard let root = joints["root"] else { return nil }
    let neck = joints["neck_1_joint"]
    let head = joints["head"] ?? neck.map {
      TargetingVector3(x: $0.x, y: $0.y + 0.15, z: $0.z)
    }
    if let head, rayIntersectsSphere(ray, center: head, radius: 0.12) {
      return .head
    }
    if let neck, rayIntersectsCapsule(ray, start: root, end: neck, radius: 0.18) {
      return .torso
    }
    let top = head ?? neck ?? root
    let feet = TargetingVector3(x: root.x, y: root.y - 0.85, z: root.z)
    if rayIntersectsCapsule(ray, start: feet, end: top, radius: 0.45) {
      return .limbs
    }
    return nil
  }

  static func rayIntersectsSphere(
    _ ray: TargetingCameraRay,
    center: TargetingVector3,
    radius: Double
  ) -> Bool {
    let offset = ray.origin - center
    let a = ray.direction.dot(ray.direction)
    guard a > .ulpOfOne else { return false }
    let b = 2 * offset.dot(ray.direction)
    let c = offset.dot(offset) - radius * radius
    let discriminant = b * b - 4 * a * c
    guard discriminant >= 0 else { return false }
    let root = sqrt(discriminant)
    let near = (-b - root) / (2 * a)
    let far = (-b + root) / (2 * a)
    return max(near, far) >= 0
  }

  static func rayIntersectsCapsule(
    _ ray: TargetingCameraRay,
    start: TargetingVector3,
    end: TargetingVector3,
    radius: Double
  ) -> Bool {
    let segment = end - start
    let lengthSquared = segment.dot(segment)
    guard lengthSquared > .ulpOfOne else {
      return rayIntersectsSphere(ray, center: start, radius: radius)
    }
    let directionSegment = ray.direction.dot(segment)
    let originSegment = (ray.origin - start).dot(segment)
    let directionOrigin = ray.direction.dot(ray.origin - start)
    let denominator = lengthSquared - directionSegment * directionSegment
    let rayDistance: Double
    let segmentFraction: Double
    if abs(denominator) < .ulpOfOne {
      rayDistance = max(0, -directionOrigin)
      segmentFraction = min(1, max(0, originSegment / lengthSquared))
    } else {
      let rawRayDistance =
        (directionSegment * originSegment - directionOrigin * lengthSquared) / denominator
      rayDistance = max(0, rawRayDistance)
      let rawFraction =
        (originSegment - directionSegment * directionOrigin) / denominator
      segmentFraction = min(1, max(0, rawFraction))
    }
    let rayPoint = ray.origin + ray.direction * rayDistance
    let segmentPoint = start + segment * segmentFraction
    let delta = rayPoint - segmentPoint
    return delta.dot(delta) <= radius * radius
  }

  private static func torsoPoints(
    root: TargetingVector3,
    neck: TargetingVector3?,
    project: (TargetingVector3) -> NormalizedTargetingPoint?
  ) -> [NormalizedTargetingPoint] {
    guard let neck else { return [] }
    let offsets = [
      TargetingVector3(x: -0.18, y: -0.18, z: 0),
      TargetingVector3(x: 0.18, y: -0.18, z: 0),
      TargetingVector3(x: -0.18, y: 0.18, z: 0),
      TargetingVector3(x: 0.18, y: 0.18, z: 0),
    ]
    return ([root, neck] + offsets.flatMap { [root + $0, neck + $0] })
      .compactMap(project)
  }

  private static func rectangle(
    from points: [NormalizedTargetingPoint],
    padding: Double
  ) -> NormalizedTargetingRect {
    guard let minX = points.map(\.x).min(), let maxX = points.map(\.x).max(),
      let minY = points.map(\.y).min(), let maxY = points.map(\.y).max()
    else {
      return NormalizedTargetingRect(minX: 0, minY: 0, width: 1, height: 1)
    }
    let lowerX = max(0, minX - padding)
    let lowerY = max(0, minY - padding)
    let upperX = min(1, maxX + padding)
    let upperY = min(1, maxY + padding)
    return NormalizedTargetingRect(
      minX: lowerX,
      minY: lowerY,
      width: max(0, upperX - lowerX),
      height: max(0, upperY - lowerY)
    )
  }
}

/// A Vision sighting has no metric depth. Place its rays on one plane, scaled
/// to the observed shoulder span so the existing fixed-radius colliders keep
/// their apparent proportions. Never use these coordinates as a range estimate.
struct VisionSightingProjection: Sendable {
  enum Orientation: Equatable, Sendable {
    case portrait, upsideDown, landscapeLeft, landscapeRight

    /// Invert Vision's oriented, lower-left image into the original rear-camera
    /// sensor's top-left coordinates before applying the sensor intrinsics.
    func sensorPoint(_ point: NormalizedTargetingPoint) -> SIMD2<Double> {
      switch self {
      case .landscapeRight: return SIMD2(point.x, 1 - point.y)
      case .landscapeLeft: return SIMD2(1 - point.x, point.y)
      case .portrait: return SIMD2(1 - point.y, 1 - point.x)
      case .upsideDown: return SIMD2(point.y, point.x)
      }
    }
  }

  let orientation: Orientation
  let resolution: CGSize
  let intrinsics: simd_float3x3
  let cameraToWorld: simd_float4x4

  var imageAspect: Double {
    guard resolution.width > 0, resolution.height > 0 else { return 1 }
    let ratio = Double(resolution.width / resolution.height)
    switch orientation {
    case .portrait, .upsideDown: return 1 / ratio
    case .landscapeLeft, .landscapeRight: return ratio
    }
  }

  private func raySlope(for point: NormalizedTargetingPoint, head: Bool = false) -> SIMD2<Double>? {
    let thresholds = TargetingThresholds.phaseZero
    let minimum = head ? thresholds.headConfidence : thresholds.torsoConfidence
    guard (minimum...1).contains(point.confidence), (0...1).contains(point.x),
      (0...1).contains(point.y), resolution.width > 0, resolution.height > 0
    else { return nil }
    let sensor = orientation.sensorPoint(point)
    let fx = Double(intrinsics.columns.0.x), fy = Double(intrinsics.columns.1.y)
    let cx = Double(intrinsics.columns.2.x), cy = Double(intrinsics.columns.2.y)
    guard fx > 0, fy > 0, fx.isFinite, fy.isFinite,
      (0...Double(resolution.width)).contains(cx), (0...Double(resolution.height)).contains(cy)
    else { return nil }
    return SIMD2((sensor.x * Double(resolution.width) - cx) / fx, (cy - sensor.y * Double(resolution.height)) / fy)
  }

  /// A weak wrist or ankle should not discard the first sample of a visible
  /// upper body. Use the weakest measurement in a complete shoulder pair
  /// plus a qualifying nose or neck. This alone never grants a sighting.
  func upperBodyConfidence(for pose: TargetingPose2D) -> Double? {
    func confidence(_ key: String) -> Double? {
      guard let point = pose.joints[key], raySlope(for: point, head: key == "nose") != nil
      else { return nil }
      return point.confidence
    }
    guard let left = confidence("leftShoulder"), let right = confidence("rightShoulder"),
      let third = ["neck", "nose"].compactMap(confidence).max()
    else { return nil }
    return min(left, right, third)
  }

  private static let minimumAgreement = 0.8

  private var rotation: simd_double3x3 {
    func axis(_ column: SIMD4<Float>) -> SIMD3<Double> {
      SIMD3(Double(column.x), Double(column.y), Double(column.z))
    }
    let columns = cameraToWorld.columns
    return simd_double3x3(columns: (axis(columns.0), axis(columns.1), axis(columns.2)))
  }

  /// Score both shoulder pairs with each shared landmark independently.
  /// Only project a nose or neck that passed its own motion check.
  func agreement(between previous: TargetingPose2D, and current: TargetingPose2D,
                 previousProjection: VisionSightingProjection)
    -> (confidence: Double, pose: TargetingPose2D)?
  {
    guard previousProjection.orientation == orientation else { return nil }
    // Bring previous rays into the current camera basis. Rotation needs no
    // depth estimate. Translation and actual subject motion still count as drift.
    let previousToCurrent = simd_transpose(rotation) * previousProjection.rotation
    func location(_ key: String, previousFrame: Bool = false) -> SIMD2<Double>? {
      let pose = previousFrame ? previous : current
      let projection = previousFrame ? previousProjection : self
      guard let point = pose.joints[key],
        let slope = projection.raySlope(for: point, head: key == "nose")
      else { return nil }
      guard previousFrame else { return slope }
      let ray = previousToCurrent * SIMD3(slope.x, slope.y, -1)
      guard ray.x.isFinite, ray.y.isFinite, ray.z.isFinite, ray.z < -1e-6 else { return nil }
      return SIMD2(ray.x, ray.y) / -ray.z
    }
    guard let left = location("leftShoulder"),
      let right = location("rightShoulder"),
      let oldLeft = location("leftShoulder", previousFrame: true),
      let oldRight = location("rightShoulder", previousFrame: true)
    else { return nil }
    let span = min(simd_distance(left, right), simd_distance(oldLeft, oldRight))
    guard span.isFinite, span > 0 else { return nil }
    let shoulderDrift = max(simd_distance(left, oldLeft), simd_distance(right, oldRight))
    var joints = current.joints
    var best: Double?
    for key in ["nose", "neck"] {
      guard let point = location(key), let oldPoint = location(key, previousFrame: true)
      else {
        joints.removeValue(forKey: key)
        continue
      }
      let drift = max(shoulderDrift, simd_distance(point, oldPoint))
      let score = max(0, 1 - drift / span)
      if score < Self.minimumAgreement { joints.removeValue(forKey: key) }
      best = max(best ?? 0, score)
    }
    guard let best else { return nil }
    return (best, TargetingPose2D(joints: joints, bones: current.bones, imageAspect: current.imageAspect))
  }

  func skeleton(for pose: TargetingPose2D, confidence: Double, capturedAt: Date) -> TargetingSkeleton? {
    guard (Self.minimumAgreement...1).contains(confidence),
      let leftPoint = pose.joints["leftShoulder"], let left = raySlope(for: leftPoint),
      let rightPoint = pose.joints["rightShoulder"], let right = raySlope(for: rightPoint)
    else { return nil }
    let width = simd_distance(left, right)
    guard width.isFinite, width > 0 else { return nil }
    // Keep the existing torso radius inside the measured shoulder span.
    let depth = 0.44 / width
    guard (0.5...25).contains(depth) else { return nil }

    // Only direct measurements. No implied hips, head or legs for a partial pose.
    let names = [
      "nose": "head", "neck": "neck_1_joint", "root": "root",
      "leftShoulder": "left_arm_joint", "rightShoulder": "right_arm_joint",
      "leftElbow": "left_forearm_joint", "rightElbow": "right_forearm_joint",
      "leftWrist": "leftHand", "rightWrist": "rightHand",
      "leftHip": "left_upLeg_joint", "rightHip": "right_upLeg_joint",
      "leftKnee": "left_leg_joint", "rightKnee": "right_leg_joint",
      "leftAnkle": "leftFoot", "rightAnkle": "rightFoot",
    ]
    var joints: [TargetingSkeletonJoint] = []
    var measured: Set<String> = []
    for (source, name) in names {
      guard let measuredPoint = pose.joints[source],
        let slope = raySlope(for: measuredPoint, head: source == "nose") else { continue }
      let point = cameraToWorld * SIMD4<Float>(
        Float(slope.x * depth), Float(slope.y * depth), -Float(depth), 1)
      guard point.x.isFinite, point.y.isFinite, point.z.isFinite, point.w == 1 else { return nil }
      joints.append(.init(name: name,
        position: .init(x: Double(point.x), y: Double(point.y), z: Double(point.z))))
      measured.insert(source)
    }
    guard joints.count >= 3 else { return nil }
    let bones = pose.bones.compactMap { bone -> TargetingSkeletonBone? in
      guard measured.contains(bone.from), measured.contains(bone.to),
        let from = names[bone.from], let to = names[bone.to] else { return nil }
      return .init(from: from, to: to)
    }
    return TargetingSkeleton(joints: joints.sorted { $0.name < $1.name }, bones: bones, capturedAt: capturedAt)
  }
}
