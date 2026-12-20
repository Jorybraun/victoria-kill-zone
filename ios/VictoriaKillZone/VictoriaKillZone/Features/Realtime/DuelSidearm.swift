import SwiftUI
import SceneKit

/// The shot is local feedback. Only the authoritative reload window moves
/// the magazine, even if a reconnect delivers the window halfway through.
struct DuelWeaponPose: Equatable {
  let kick, lift, magazine, support, slide, flash: Float

  init(shotAge: TimeInterval, empty: Bool, reload: Double?, reduceMotion: Bool) {
    func ramp(_ x: Double, _ a: Double, _ b: Double) -> Float {
      let t = Float(min(1, max(0, (x - a) / (b - a))))
      return t * t * (3 - 2 * t)
    }
    let t = reload ?? 0
    let recoil = ramp(shotAge, 0, 0.025) * (1 - ramp(shotAge, 0.025, 0.19))
    kick = reduceMotion ? 0 : recoil
    flash = reduceMotion || shotAge < 0 ? 0 : 1 - ramp(shotAge, 0.018, 0.078)
    lift = reduceMotion ? 0 : ramp(t, 0, 0.24) * (1 - ramp(t, 0.76, 1))
    magazine = lift * ramp(t, 0.21, 0.42) * (1 - ramp(t, 0.48, 0.69))
    support = lift * ramp(t, 0.35, 0.53) * (1 - ramp(t, 0.73, 0.89))
    let rack = ramp(t, 0.69, 0.76) * (1 - ramp(t, 0.76, 0.83))
    slide = empty ? 1 - ramp(t, 0.76, 0.83) : max(kick, reduceMotion ? 0 : rack)
  }
}

#if os(iOS)
/// A separate transparent camera keeps the near model fixed in screen space
/// through AR tracking changes. No world anchors or hit tests use this scene.
struct DuelSidearm: UIViewRepresentable {
  let pose: DuelWeaponPose
  func makeCoordinator() -> SidearmRig { SidearmRig() }
  func makeUIView(context: Context) -> SCNView {
    let view = SCNView(frame: .zero)
    view.isOpaque = false
    view.backgroundColor = .clear
    view.scene = context.coordinator.scene
    view.pointOfView = context.coordinator.camera
    view.antialiasingMode = .multisampling2X
    view.isUserInteractionEnabled = false
    view.rendersContinuously = false
    return view
  }
  func updateUIView(_ view: SCNView, context: Context) {
    context.coordinator.apply(pose)
  }
}
#endif

@MainActor
final class SidearmRig {
  let scene = SCNScene()
  let camera = SCNNode()
  private let hand = SCNNode(), upper = SCNNode(), magazine = SCNNode(), support = SCNNode()
  private let flare = SCNNode(), burst = SCNNode()
  private var previous: DuelWeaponPose?
  private typealias V = SIMD3<Float>

  private static func finish(_ value: CGFloat, gloss: CGFloat, shine: CGFloat = 0.32,
                             weave: Bool = false) -> SCNMaterial {
    let m = SCNMaterial()
    m.lightingModel = .blinn
    m.diffuse.contents = CGColor(red: value * 0.92, green: value * 0.96, blue: value, alpha: 1)
    if weave {
      // Seeded crosshatch for the glove panels. Generate once per finish.
      var pixels = [UInt8]()
      var seed: UInt32 = 51
      for y in 0..<128 {
        for x in 0..<128 {
          seed = seed &* 1664525 &+ 1013904223
          let stitch = (x + y) % 6 < 3 ? 0.83 : 1.17
          let grain = Double(seed >> 24) / 255 - 0.5
          let gray = UInt8(clamping: Int(Double(value) * 255 * (stitch + grain * 0.55)))
          pixels.append(contentsOf: [gray, gray, gray &+ 2, 255])
        }
      }
      if let data = CGDataProvider(data: Data(pixels) as CFData),
        let image = CGImage(width: 128, height: 128, bitsPerComponent: 8, bitsPerPixel: 32,
          bytesPerRow: 512, space: CGColorSpaceCreateDeviceRGB(),
          bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.last.rawValue), provider: data,
          decode: nil, shouldInterpolate: true, intent: .defaultIntent) {
        m.diffuse.contents = image
      }
    }
    m.specular.contents = CGColor(gray: gloss, alpha: 1)
    m.shininess = shine
    return m
  }
  private let graphite = finish(0.145, gloss: 0.42)
  private let bevel = finish(0.23, gloss: 0.5)
  private let steel = finish(0.46, gloss: 0.8)
  private let rubber = finish(0.065, gloss: 0.085)
  private let leather = finish(0.125, gloss: 0.23, shine: 0.16, weave: true)
  private let fabric = finish(0.19, gloss: 0.08, shine: 0.1, weave: true)

  init() {
    camera.camera = SCNCamera()
    camera.camera?.fieldOfView = 54
    camera.camera?.projectionDirection = .vertical
    camera.camera?.zNear = 0.03
    scene.rootNode.addChildNode(camera)
    scene.rootNode.addChildNode(hand)
    light(.ambient, 460, .zero)
    light(.directional, 940, V(-0.8, -0.55, 0))
    light(.directional, 1250, V(-0.55, 2.45, 0))
    buildFrame()
    buildSlide()
    buildGloves()
    // Batch rigid parts once. The four branches have independent animation.
    for node in [hand, upper, magazine, support] {
      let mesh = node.flattenedClone()
      node.childNodes.forEach { $0.removeFromParentNode() }
      node.addChildNode(mesh)
    }
    for node in [upper, magazine, support, flare] { hand.addChildNode(node) }
    buildFlash()
  }

  private func light(_ type: SCNLight.LightType, _ intensity: CGFloat, _ rotation: V) {
    let node = SCNNode()
    node.light = SCNLight()
    node.light?.type = type
    node.light?.intensity = intensity
    node.simdEulerAngles = rotation
    scene.rootNode.addChildNode(node)
  }

  @discardableResult
  private func part(_ parent: SCNNode, _ finish: SCNMaterial, _ position: V, _ size: V,
                    _ radius: CGFloat, _ rotation: V = .zero) -> SCNNode {
    let shape = SCNBox(width: CGFloat(size.x), height: CGFloat(size.y),
                       length: CGFloat(size.z), chamferRadius: radius)
    shape.chamferSegmentCount = radius > 0.035 ? 5 : 2
    shape.firstMaterial = finish
    let node = SCNNode(geometry: shape)
    node.simdPosition = position
    node.simdEulerAngles = rotation
    parent.addChildNode(node)
    return node
  }

  private func buildFrame() {
    part(hand, graphite, V(0,-0.048,-0.34), V(0.215,0.115,1.01), 0.025)
    part(hand, rubber, V(0,-0.12,-0.65), V(0.18,0.055,0.36), 0.014)
    for i in 0..<4 {
      part(hand, graphite, V(0,-0.146,-0.74 + Float(i)*0.07), V(0.19,0.02,0.035), 0.006)
    }
    let barrel = SCNCylinder(radius: 0.065, height: 0.86)
    barrel.firstMaterial = steel
    let tube = SCNNode(geometry: barrel)
    tube.simdPosition = V(0,0.094,-0.445)
    tube.simdEulerAngles.x = .pi / 2
    hand.addChildNode(tube)
    // Trigger guard, frame pins, textured grip and magazine well.
    part(hand, graphite, V(0,-0.20,-0.45), V(0.115,0.24,0.044), 0.02, V(-0.16,0,0))
    part(hand, graphite, V(0,-0.306,-0.29), V(0.115,0.047,0.33), 0.02)
    part(hand, steel, V(0,-0.16,-0.27), V(0.05,0.13,0.04), 0.016, V(0.32,0,0))
    part(hand, rubber, V(0,-0.39,0), V(0.214,0.68,0.32), 0.052, V(-0.19,0,0))
    part(hand, graphite, V(0,-0.71,0.062), V(0.23,0.068,0.34), 0.027)
    part(hand, bevel, V(-0.111,-0.04,-0.12), V(0.034,0.047,0.19), 0.012)
    for i in 0..<8 {
      part(hand, graphite, V(-0.13,-0.04,-0.18+Float(i)*0.018), V(0.008,0.035,0.008), 0.002)
    }
    part(magazine, steel, V(0,-0.52,0.024), V(0.157,0.49,0.235), 0.02, V(-0.19,0,0))
    part(magazine, graphite, V(0,-0.775,0.072), V(0.227,0.061,0.342), 0.017)
  }

  private func buildSlide() {
    part(upper, rubber, V(0,0.014,-0.37), V(0.214,0.034,0.98), 0.009)
    part(upper, graphite, V(0,0.104,-0.37), V(0.224,0.18,0.987), 0.025)
    part(upper, bevel, V(0,0.181,-0.37), V(0.171,0.042,0.956), 0.018)
    part(upper, rubber, V(0,0.198,-0.33), V(0.15,0.018,0.23), 0.009)
    part(upper, steel, V(0.007,0.201,-0.34), V(0.127,0.019,0.183), 0.006)
    part(upper, rubber, V(0,0.104,0.125), V(0.149,0.144,0.014), 0.007)
    for i in 0..<6 {
      part(upper, graphite, V(0,0.055+Float(i)*0.017,0.134), V(0.124,0.007,0.007), 0.002)
    }
    let dot = Self.finish(0.9, gloss: 0)
    dot.emission.contents = CGColor(gray: 0.8, alpha: 1)
    for side: Float in [-1,1] {
      for first: Float in [-0.79,-0.128] {
        for i in 0..<7 {
          let z = first + 0.028 * Float(i)
          part(upper, rubber, V(0.112*side,0.10,z), V(0.008,0.145,0.015), 0.003, V(0.21,0,0))
        }
      }
      part(upper, rubber, V(side*0.066,0.223,0.06), V(0.068,0.076,0.084), 0.009)
      part(upper, dot, V(side*0.057,0.235,0.104), V(0.018,0.018,0.006), 0.003)
    }
    part(upper, rubber, V(0,0.223,-0.787), V(0.038,0.064,0.071), 0.008)
    part(upper, dot, V(0,0.236,-0.749), V(0.015,0.024,0.006), 0.003)
  }

  private func buildGloves() {
    // Right wrist, cuff and articulated fingers wrapped around the grip.
    let angle = V(-0.74,0,0.38)
    part(hand, rubber, V(0.29,-0.79,0.51), V(0.48,1.13,0.50), 0.20, angle)
    part(hand, fabric, V(0.20,-0.55,0.31), V(0.51,0.16,0.49), 0.079, angle)
    part(hand, leather, V(0.125,-0.35,0.16), V(0.413,0.51,0.385), 0.165, angle)
    part(hand, rubber, V(0.23,-0.32,0.27), V(0.24,0.28,0.17), 0.075, angle)
    for i in 0..<4 {
      let h = Float(i) * 0.038
      part(hand, fabric, V(0.17+h*0.4,-0.30-h,0.353+h*0.68), V(0.18,0.019,0.024), 0.009, angle)
    }
    for i in 0..<4 {
      let y = -0.225 - Float(i)*0.121
      let z: Float = i == 0 ? -0.317 : -0.221 + Float(i)*0.023
      part(hand, leather, V(0.192,y,z/2), V(0.122,0.132,0.33), 0.06, V(0,0.19,0))
      part(hand, fabric, V(0.045,y,z), V(0.326,0.122,0.129), 0.056)
      part(hand, leather, V(-0.128,y,z+0.041), V(0.131,0.119,0.18), 0.055, V(0,-0.58,0))
    }
    part(hand, leather, V(-0.062,-0.222,0.177), V(0.185,0.20,0.33), 0.091, V(-0.38,0.63,0))
    part(hand, fabric, V(-0.149,-0.162,-0.028), V(0.129,0.148,0.27), 0.061, V(0.04,0.08,0))
    part(hand, rubber, V(-0.191,-0.131,-0.048), V(0.062,0.094,0.142), 0.03)
    // Support hand moves independently of the mag during withdrawal.
    part(support, leather, V(-0.17,-0.97,0.061), V(0.33,0.44,0.46), 0.155)
    part(support, rubber, V(-0.41,-1.34,0.22), V(0.403,0.96,0.415), 0.17, V(-0.39,0,-0.58))
    part(support, fabric, V(-0.286,-1.158,0.145), V(0.44,0.15,0.45), 0.074, V(-0.39,0,-0.58))
    for i in 0..<4 {
      let y = -0.786 - Float(i)*0.109
      part(support, fabric, V(-0.04,y,-0.084), V(0.357,0.119,0.145), 0.055)
      part(support, leather, V(0.121,y,0.015), V(0.12,0.117,0.229), 0.055)
    }
    part(support, leather, V(-0.038,-0.816,0.231), V(0.34,0.151,0.151), 0.074, V(0,0.18,0.49))
  }

  private func buildFlash() {
    flare.simdPosition = V(0,0.091,-0.9)
    let flame = Self.finish(0, gloss: 0)
    flame.emission.contents = CGColor(red: 1, green: 0.48, blue: 0.06, alpha: 1)
    flame.blendMode = .add
    flame.writesToDepthBuffer = false
    for (i, length) in [0.31, 0.18, 0.23, 0.115, 0.26, 0.156, 0.21].enumerated() {
      let ray = SCNCone(topRadius: 0, bottomRadius: 0.052, height: CGFloat(length))
      ray.radialSegmentCount = 6
      ray.firstMaterial = flame
      let node = SCNNode(geometry: ray)
      node.simdEulerAngles = V(-0.65,0,Float(i)*0.898)
      node.simdPosition = node.simdOrientation.act(V(0,Float(length)*0.5,0))
      flare.addChildNode(node)
    }
    burst.light = SCNLight()
    burst.light?.type = .omni
    burst.light?.color = CGColor(red: 1, green: 0.53, blue: 0.22, alpha: 1)
    burst.light?.attenuationEndDistance = 1.25
    flare.addChildNode(burst)
  }

  func apply(_ pose: DuelWeaponPose) {
    guard pose != previous else { return }
    previous = pose
    SCNTransaction.begin()
    SCNTransaction.disableActions = true
    let t = pose.lift, k = pose.kick
    hand.simdPosition = V(0.32 - 0.04*t, -0.51 + 0.47*t + 0.048*k, -1.61 - 0.21*t + 0.09*k)
    hand.simdEulerAngles = V(0.139 + 0.16*k + 0.055*t, 0.19 + 0.85*t, -0.035 - 0.42*t - 0.035*k)
    upper.simdPosition.z = 0.156 * pose.slide
    magazine.simdPosition = V(-0.075, -0.93, 0.18) * pose.magazine
    support.isHidden = pose.support == 0
    support.simdPosition = magazine.simdPosition + V(-0.39,-0.89,0.08) * (1 - pose.support)
    flare.isHidden = pose.flash == 0
    flare.simdScale = V(repeating: max(0.01, pose.flash))
    burst.light?.intensity = CGFloat(pose.flash) * 340
    SCNTransaction.commit()
  }
}
