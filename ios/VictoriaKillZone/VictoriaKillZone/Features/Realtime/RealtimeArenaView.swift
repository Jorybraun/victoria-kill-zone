import SwiftUI

#if os(iOS)
import UIKit
#endif

/// Camera-first match surface. The controller owns rules/networking; rendering
/// receives accepted world state and never decides health or target identity.
struct RealtimeArenaView: View {
  @ObservedObject var controller: RealtimeArenaController
  let onLeave: () -> Void
  @Environment(\.scenePhase) private var scenePhase
  @Environment(\.accessibilityReduceMotion) private var reduceMotion
  @Environment(\.dynamicTypeSize) private var dynamicTypeSize
  @Environment(\.openURL) private var openURL
  @StateObject private var fx = LaserFXEngine()
  @State private var lastShot = Date.distantPast
  @State private var hitUntil = Date.distantPast
  @State private var damageUntil = Date.distantPast
  @State private var confirmedTargetID: String?
  @State private var confirmedZone: TargetingHitZone?
  @State private var menuPresented = false
  @State private var reportPresented = false

  var body: some View {
    ZStack {
      camera.ignoresSafeArea()
      if controller.stage == .running || controller.resyncingInPlay {
        sidearm
        reticle.allowsHitTesting(false)
      }
      if controller.stage == .finished {
        Color(red: 0.025, green: 0.054, blue: 0.11).opacity(0.93).ignoresSafeArea()
      }
      if controller.stage != .finished && controller.now < damageUntil {
        damageFlash
      }
      hud.disabled(menuPresented)
    }
    .foregroundStyle(VKZPalette.text)
    .background(VKZPalette.background)
    .sheet(isPresented: $menuPresented) {
      matchMenu
        #if os(iOS)
        .presentationDetents([.medium, .large])
        .presentationDragIndicator(.visible)
        #endif
    }
    .sheet(isPresented: $reportPresented) {
      ReportProblemView(acquireTicket: {try await controller.combat.acquireAccessTicket()},
        loadLog: {controller.diagnosticEvents()},
        serverRelease: {controller.combat.serverRelease},
        firstServerRelease: {controller.combat.firstServerRelease},
        authorityEpochs: {controller.combat.authorityEpochHistory},
        onDismiss: {reportPresented = false})
    }
    .onChange(of: menuPresented) {_, _ in controller.setTriggerHeld(false)}
    .onChange(of: controller.stage) {_, stage in
      if stage != .running && !controller.holdingThroughClockSync {controller.setTriggerHeld(false)}
      if stage == .finished {
        menuPresented = false
        clearPresentation()
      }
    }
    .task {controller.setSceneActive(scenePhase != .background); await controller.start()}
    .onChange(of: scenePhase) {_, phase in
      controller.setSceneActive(phase != .background)
      if phase != .active {controller.setTriggerHeld(false); clearPresentation()}
    }
    .onDisappear {
      controller.setSceneActive(false); clearPresentation()
      Task {await controller.stop()}
    }
    .onReceive(controller.$now) {_ in
      guard controller.worldReady, controller.snapshot?.phase == .running,
        let snapshot = controller.snapshot, let time = controller.matchTimeMs else {fx.clearRealtime(); return}
      fx.updateRealtime(snapshot: snapshot, matchTimeMs: time)
      updateConfirmedSkeleton()
    }
    .onReceive(controller.$associatedBody) {body in
      guard let target = confirmedTargetID, body?.association.playerID == target else {
        fx.updateSkeleton(nil, zone: nil); return
      }
      fx.updateSkeleton(body?.skeleton, zone: confirmedZone)
    }
    .onChange(of: controller.localShotSequence) {_, _ in
      guard scenePhase == .active else {return}
      lastShot = Date()
      fx.fireSidearm()
    }
    .onChange(of: reloadCue) {_, cue in
      if scenePhase == .active, let cue {fx.reloadSidearm(seated: cue)}
    }
    .onChange(of: controller.actionFeedback) {_, feedback in
      #if os(iOS)
      if scenePhase == .active, let feedback {
        UIAccessibility.post(notification: .announcement, argument: feedback)
      }
      #endif
    }
    .onReceive(controller.$confirmedHits) {hits in
      guard scenePhase == .active else {return}
      for hit in hits {
        if hit.incoming {
          damageUntil = Date().addingTimeInterval(0.36)
          fx.renderIncomingLaser(from: nil, hit: true, renderTracer: false)
        } else {
          hitUntil = Date().addingTimeInterval(0.28)
          confirmedTargetID = hit.targetPlayerID; confirmedZone = hit.zone
          // A generic confirmation is still shown when the original target is
          // no longer the currently observed and confidently identified person.
          let skeleton = RealtimeAssociationPolicy.hitSkeleton(targetPlayerID: hit.targetPlayerID,
            association: controller.associatedBody?.association, skeleton: hit.skeleton, now: Date())
          fx.confirmHit(skeleton: skeleton, zone: hit.zone)
        }
      }
    }
  }

  private var hud: some View {
    VStack(spacing: 8) {
      if controller.stage != .finished {telemetry}
      Spacer(minLength: 12)
      if controller.stage == .running || controller.resyncingInPlay {
        actionFeedback
        combatControls
      } else {
        ScrollView {
          VStack(spacing: 8) {
            if controller.stage != .finished {actionFeedback}
            if controller.stage == .finished {finishedPanel}
            else {preparationPanel}
          }
        }
        .frame(maxHeight: dynamicTypeSize.isAccessibilitySize ? .infinity : 420)
      }
    }
    .padding(12)
  }

  @ViewBuilder private var actionFeedback: some View {
    if let feedback = controller.resyncingInPlay ? "Synchronizing match…" : controller.actionFeedback ?? controller.aimHint {
      Label(feedback, systemImage: "info.circle.fill")
        .font(.caption.weight(.semibold)).foregroundStyle(VKZPalette.pending)
        .fixedSize(horizontal: false, vertical: true)
        .padding(.horizontal, 12).padding(.vertical, 8)
        .background(.black.opacity(0.84), in: RoundedRectangle(cornerRadius: 12))
        .accessibilityElement(children: .combine)
    }
  }

  @ViewBuilder private var camera: some View {
    #if os(iOS) && canImport(ARKit) && canImport(AVFoundation) && canImport(Vision)
    if let live = controller.targeting as? ARVisionTargetingSession {ARCameraPreview(targeting: live, fxEngine: fx)}
    else {VKZPalette.background}
    #else
    VKZPalette.background
    #endif
  }

  private var time: Double {controller.matchTimeMs ?? controller.snapshot?.matchTimeMs ?? 0}
  private var opponent: CombatWire.Player? {
    controller.snapshot?.players.first { $0.id != controller.session.playerId }
  }
  private var reloadFraction: Double? {
    guard let end = controller.localPlayer?.reloadEndsAtMs,
      let duration = controller.snapshot?.rules.weapon.reloadMs else {return nil}
    return RealtimeArenaPresentation.reloadProgress(until: end, duration: duration, now: time)
  }
  private var reloadCue: Bool? {
    guard controller.stage == .running, let fraction = reloadFraction else {return nil}
    return fraction >= 0.69
  }

  @ViewBuilder private var sidearm: some View {
    #if os(iOS)
    let moving = (reloadFraction ?? 1) < 1 || controller.now.timeIntervalSince(lastShot) < 0.22
    TimelineView(.animation(minimumInterval: 1.0 / 60, paused: reduceMotion || !moving)) { tick in
      DuelSidearm(pose: DuelWeaponPose(shotAge: tick.date.timeIntervalSince(lastShot),
        empty: controller.localPlayer?.ammo == 0, reload: reloadFraction, reduceMotion: reduceMotion))
    }
    .ignoresSafeArea().allowsHitTesting(false).accessibilityHidden(true)
    #endif
  }

  private var damageFlash: some View {
    let opacity = min(1, damageUntil.timeIntervalSince(controller.now) / 0.36)
    return GeometryReader { bounds in
      let down = controller.localPlayer?.health == 0
      RadialGradient(colors: [.red.opacity(down ? 0.48 : 0), .red.opacity(0.16), .red.opacity(0.97)],
        center: .center, startRadius: 0, endRadius: 0.53 * max(bounds.size.width, bounds.size.height))
        .opacity(reduceMotion ? 0.34 : opacity)
    }
    .ignoresSafeArea().allowsHitTesting(false).accessibilityHidden(true)
  }

  private var telemetry: some View {
    ZStack {
      if controller.stage == .running || controller.stage == .respawning {
        HStack(spacing: 11) {
          Text("\(controller.localPlayer?.kills ?? 0)").foregroundStyle(.mint)
          Text(roundTime).accessibilityLabel("Round time remaining, \(roundTime)")
          Text("\(opponent?.kills ?? 0)").foregroundStyle(.orange)
        }
        .font(.system(.subheadline, design: .rounded, weight: .bold)).monospacedDigit()
        .padding(.horizontal, 14).padding(.vertical, 7)
        .background(.black.opacity(0.48), in: Capsule())
      }
      HStack {
        if controller.stage == .running {
          let active = (controller.localPlayer?.shield.activeUntilMs ?? 0) > time
          Button(action: controller.toggleShield) {
            Image(systemName: active ? "shield.fill" : "shield.lefthalf.filled")
              .foregroundStyle(active ? VKZPalette.telemetry : .white)
              .frame(width: 44, height: 44).background(.black.opacity(0.36), in: Circle())
          }
          .disabled(!controller.eligibility.shield)
          .accessibilityLabel(active ? "Lower shield" : "Shield").accessibilityValue(shieldDetail(at: time))
        }
        Spacer()
        Button(action: openMenu) {
          Image(systemName: "ellipsis").font(.headline).frame(width: 44, height: 44)
            .background(.black.opacity(0.36), in: Circle())
        }
        .accessibilityLabel("Match menu").accessibilityHint("Players, status, help and leave match")
      }
      .buttonStyle(.plain)
    }
    .dynamicTypeSize(...DynamicTypeSize.xxxLarge)
  }

  private var reticle: some View {
    ZStack {
      Circle().fill(controller.associatedBody == nil ? Color.white : .mint).frame(width: 6, height: 6)
      ForEach(0..<4) { index in
        Capsule().fill(controller.associatedBody == nil ? Color.white : .mint).frame(width: 2, height: 7)
          .offset(y: controller.now < hitUntil ? -12 : -8)
          .rotationEffect(.degrees(Double(index * 90 + (controller.now < hitUntil ? 45 : 0))))
      }
    }
    .shadow(color: .black, radius: 1)
    .frame(maxWidth: .infinity, maxHeight: .infinity)
    .ignoresSafeArea().accessibilityHidden(true)
  }

  private var combatControls: some View {
    let eligibility = controller.eligibility
    let hp = controller.localPlayer?.health ?? 0
    let capacity = controller.snapshot?.rules.weapon.magazine ?? 8
    let ammo = controller.displayAmmo
    let progress = reloadFraction
    let protection = RealtimeArenaPresentation.protectionDetail(until: controller.localPlayer?.protectedUntilMs, now: time)
    return HStack(alignment: .center, spacing: 8) {
      meter(value: hp, maximum: 100, segments: 1, label: "Health", low: hp <= 34)
      Button(action: controller.reload) {
        ZStack {
          Circle().fill(.black.opacity(0.23)).overlay(Circle().stroke(.white.opacity(0.82), lineWidth: 1.5))
          Image(systemName: "arrow.clockwise").font(.title3.bold())
          if let progress {
            Circle().trim(from: 0, to: progress).stroke(.white, lineWidth: 4).rotationEffect(.degrees(-90))
          }
        }
        .frame(width: 64, height: 64).contentShape(Circle())
      }
      .buttonStyle(.plain).disabled(!eligibility.reload || menuPresented)
      .accessibilityLabel(progress == nil ? "Reload weapon" : "Reloading")
      .accessibilityValue(progress.map { "\(Int($0 * 100)) percent" } ?? "")
      Spacer(minLength: 0)
      if let status = protection ?? (ammo == 0 && progress == nil ? "RELOAD" : nil) {
        Text(status).font(.caption.bold()).padding(7).background(.black.opacity(0.6), in: Capsule())
      }
      Spacer(minLength: 0)
      ZStack {
        Circle().fill(.black.opacity(controller.triggerHeld ? 0.6 : 0.24))
        Circle().stroke(.white.opacity(0.9), lineWidth: 1.5)
        Image(systemName: "scope").font(.title2).accessibilityHidden(true)
        #if os(iOS)
        RealtimeFireControl(controller: controller, enabled: !menuPresented && (!controller.resyncingInPlay || controller.triggerHeld))
          .frame(width: 78, height: 78)
        #else
        Button(action: controller.fireOnce) {Circle().fill(.clear).contentShape(Circle())}
          .buttonStyle(.plain).disabled(menuPresented || !eligibility.fire).accessibilityLabel("Fire weapon")
        #endif
      }
      .frame(width: 78, height: 78)
      .opacity(eligibility.canHoldFire || controller.triggerHeld ? 1 : 0.55)
      meter(value: ammo, maximum: capacity, segments: capacity, label: "Ammunition", low: ammo <= 2)
    }
    .padding(.bottom, 10)
    .dynamicTypeSize(...DynamicTypeSize.xxxLarge)
  }

  private func meter(value: Int, maximum: Int, segments: Int, label: String, low: Bool) -> some View {
    let count = min(32, max(1, segments))
    let fraction = min(1, max(0, CGFloat(value) / CGFloat(max(1, maximum))))
    return VStack(spacing: 6) {
      Text("\(value)").font(.caption.bold().monospacedDigit())
      ZStack(alignment: .bottom) {
        Color.black.opacity(0.48)
        (low ? Color.red : .white).frame(height: 88 * fraction)
      }
      .frame(width: 5, height: 88)
      .mask {
        VStack(spacing: 1) {
          ForEach(0..<count, id: \.self) {_ in RoundedRectangle(cornerRadius: 1)}
        }
      }
    }
    .frame(width: 32).shadow(color: .black.opacity(0.7), radius: 2)
    .accessibilityElement(children: .ignore).accessibilityLabel(label).accessibilityValue("\(value) of \(maximum)")
  }

  private func openMenu() {controller.setTriggerHeld(false); menuPresented = true}

  private var matchMenu: some View {
    let time = controller.matchTimeMs ?? controller.snapshot?.matchTimeMs ?? 0
    return VStack(spacing: 0) {
      HStack {
        Text("Match menu").font(.title2.bold())
        Spacer()
        Button {menuPresented = false} label: {
          Image(systemName: "xmark").font(.headline).frame(width: 44, height: 44)
        }
        .buttonStyle(.plain).accessibilityLabel("Close match menu")
      }
      .padding(.horizontal, 20).padding(.top, 16)
      ScrollView {
        VStack(alignment: .leading, spacing: 18) {
          Text("The match continues while this menu is open.")
            .font(.subheadline).foregroundStyle(VKZPalette.textMuted)
          Text(stageTitle).font(.headline)
          RealtimeRosterStrip(players: controller.snapshot?.players ?? [], localPlayerID: controller.session.playerId)
          VStack(alignment: .leading, spacing: 6) {
            Text(RealtimeArenaPresentation.weaponName(controller.snapshot?.rules.weapon.id)).font(.headline)
            Text(controller.eligibility.reason).font(.subheadline).foregroundStyle(VKZPalette.pending)
            Text("Aim at your opponent. The dot turns green when the camera sees a player. Hold the right circle to fire. Tap the left circle to reload.")
              .font(.subheadline).foregroundStyle(VKZPalette.textMuted)
          }
          VStack(alignment: .leading, spacing: 6) {
            Label("Shield · \(shieldDetail(at: time))", systemImage: "shield.lefthalf.filled")
          }
          .font(.subheadline).foregroundStyle(VKZPalette.telemetry)
          if controller.stage != .running {Text(guidance).font(.subheadline).foregroundStyle(VKZPalette.textMuted)}
          VStack(alignment: .leading, spacing: 6) {
            Button("Report a problem") {reportPresented = true}.frame(minHeight: 44)
          }
          Button(role: .destructive, action: leave) {
            Text(controller.stage == .finished ? "Return home" : "Leave match")
              .frame(maxWidth: .infinity, minHeight: 44)
          }
          .buttonStyle(.plain)
        }
        .padding(20)
      }
    }
    .foregroundStyle(VKZPalette.text).background(VKZPalette.background)
  }

  private var preparationPanel: some View {
    VStack(alignment: .leading, spacing: 12) {
      HStack {
        Image(systemName: controller.stage == .respawning ? "heart.slash" : "viewfinder").font(.title2).foregroundStyle(VKZPalette.pending)
        Text(stageTitle).font(.title3.bold())
        Spacer(minLength: 0)
        if [.connecting, .reconnecting].contains(controller.stage) {
          ProgressView().tint(.white)
        }
      }
      Text(guidance).font(.subheadline).foregroundStyle(VKZPalette.textMuted).fixedSize(horizontal: false, vertical: true)
      if controller.stage == .respawning {
        Text("\(seconds(until: controller.localPlayer?.respawnAtMs ?? 0))").font(.system(.largeTitle, design: .rounded, weight: .black)).monospacedDigit()
      }
      if controller.eligibility.begin || controller.startPending {
        Button(action: controller.beginRound) {
          HStack(spacing: 8) {
            ProgressView().tint(VKZPalette.background)
            Text("Starting match…")
          }
        }
        .buttonStyle(VKZPrimaryButtonStyle()).disabled(true)
        .accessibilityLabel("Starting match")
      }
      if controller.connectionIssue != nil || controller.stage == .reconnecting || (controller.stage == .paused && !controller.combat.clockReady) {
        Button("Retry connection", action: controller.retryConnection).buttonStyle(VKZSecondaryButtonStyle())
      }
      if controller.stage == .unavailable && controller.canRetryCamera {
        Button(RealtimeArenaPresentation.Sighting.retryTrackingTitle, action: controller.retryCamera)
          .buttonStyle(VKZSecondaryButtonStyle())
      }
      #if os(iOS)
      if controller.canOpenCameraSettings && !controller.incompatibleRules {
        Button("Open Settings") {if let url = URL(string: UIApplication.openSettingsURLString) {openURL(url)}}
          .font(.subheadline.bold()).frame(minHeight: 44)
      }
      #endif
    }
    .padding(18).background(.black.opacity(0.84), in: RoundedRectangle(cornerRadius: 24))
  }

  private var finishedPanel: some View {
    let final = controller.finalMatch
    let me = final?.players.first { $0.id == controller.session.playerId }
    let them = final?.players.first { $0.id != controller.session.playerId }
    let mine = me?.kills ?? controller.localPlayer?.kills
    let theirs = them?.kills ?? opponent?.kills
    return VStack(spacing: 12) {
      Text(RealtimeArenaPresentation.result(local: mine, opponent: theirs, final: final))
        .font(.system(size: 42, weight: .black, design: .rounded)).tracking(4)
      HStack(spacing: 18) {
        score(mine, name: me?.displayName ?? controller.localPlayer?.displayName, color: .mint)
        Text("VS").font(.caption.bold()).foregroundStyle(.secondary)
        score(theirs, name: them?.displayName ?? opponent?.displayName, color: .orange)
      }
      Button("Return home", action: leave).buttonStyle(VKZPrimaryButtonStyle())
    }
    .frame(maxWidth: 390)
    .frame(maxWidth: .infinity)
  }

  private func score(_ kills: Int?, name: String?, color: Color) -> some View {
    VStack(spacing: 4) {
      Text(kills.map {String($0)} ?? "–").font(.system(size: 36, weight: .heavy)).foregroundStyle(color)
      Text(name ?? "Player").font(.subheadline.bold()).lineLimit(1)
    }
    .frame(maxWidth: .infinity).accessibilityElement(children: .combine)
  }

  private var guidance: String {
    if let issue = controller.connectionIssue {return issue}
    if let message = controller.message {return message}
    if controller.waitingForCamera {return "Allow camera access and point the rear camera at a well-lit area."}
    if controller.combat.timingDelayed {
      return "The game is connected, but timing is unstable. Try stronger Wi-Fi or mobile data. Play resumes automatically."
    }
    return RealtimeArenaPresentation.Sighting.guidance(stage: controller.stage,
      clockReady: controller.combat.clockReady,
      roundHasStarted: controller.snapshot?.roundStartedAtMs != nil)
  }
  private var stageTitle: String {
    if controller.connectionIssue != nil {return "Connection needs attention"}
    if controller.waitingForCamera {return "Starting camera"}
    if controller.combat.timingDelayed {return "Waiting for stable timing"}
    if controller.stage == .paused && !controller.combat.clockReady {return "Synchronizing match"}
    return RealtimeArenaPresentation.Sighting.title(stage: controller.stage,
      clockReady: controller.combat.clockReady)
  }
  private var roundTime: String {
    guard let ms = RealtimeActionEligibility.remainingRoundMs(snapshot: controller.snapshot, now: controller.matchTimeMs ?? controller.snapshot?.matchTimeMs) else {return "—:—"}
    let total = Int(ceil(ms / 1000)); return String(format: "%02d:%02d", total / 60, total % 60)
  }
  private func seconds(until: Double) -> Int {max(0, Int(ceil((until - (controller.matchTimeMs ?? controller.snapshot?.matchTimeMs ?? 0)) / 1000)))}
  private func cooldownText(until: Double, at time: Double) -> String {until > time ? "Ready in \(max(1, Int(ceil((until - time) / 1000))))s" : "Ready"}
  private func shieldDetail(at time: Double) -> String {
    guard let shield = controller.localPlayer?.shield else {return "Waiting"}
    if (shield.activeUntilMs ?? 0) > time {return "\(Int(shield.energy)) energy · \(seconds(until: shield.activeUntilMs ?? 0))s"}
    return cooldownText(until: shield.cooldownUntilMs, at: time)
  }
  private func updateConfirmedSkeleton() {
    guard controller.worldReady else {fx.updateSkeleton(nil, zone: nil); return}
    fx.updateSkeleton(RealtimeAssociationPolicy.hitSkeleton(targetPlayerID: confirmedTargetID,
      association: controller.associatedBody?.association, skeleton: controller.associatedBody?.skeleton, now: Date()), zone: confirmedZone)
  }
  private func clearPresentation() {lastShot = .distantPast; hitUntil = .distantPast; damageUntil = .distantPast; confirmedTargetID = nil; fx.clearTransientEffects()}
  private func leave() {controller.setTriggerHeld(false); clearPresentation(); onLeave()}
}

#if os(iOS)
/// Deliver both edges even if a short tap begins and ends in one render frame.
/// Only touch-down fires. Releasing a hold must never queue an extra shot.
struct RealtimeFireControl: UIViewRepresentable {
  let controller: RealtimeArenaController
  let enabled: Bool

  final class Trigger: UIControl {
    weak var controller: RealtimeArenaController?

    @objc func press() {
      guard isEnabled else {return}
      controller?.setTriggerHeld(true)
    }

    @objc func releaseTrigger() {controller?.setTriggerHeld(false)}

    override func accessibilityActivate() -> Bool {
      guard isEnabled, let controller, controller.eligibility.fire else {return false}
      controller.fireOnce()
      return true
    }
  }

  func makeUIView(context: Context) -> Trigger {
    makeTrigger()
  }

  func makeTrigger() -> Trigger {
    let button = Trigger()
    button.controller = controller
    button.isEnabled = enabled
    button.isAccessibilityElement = true
    button.accessibilityLabel = "Fire weapon"
    button.accessibilityHint = "Double tap to fire once. Hold with direct touch for rapid fire."
    button.accessibilityTraits = .button
    button.addTarget(button, action: #selector(Trigger.press), for: .touchDown)
    button.addTarget(button, action: #selector(Trigger.releaseTrigger),
      for: [.touchUpInside, .touchUpOutside, .touchDragExit, .touchCancel])
    return button
  }

  func updateUIView(_ button: Trigger, context: Context) {
    button.controller = controller
    button.isEnabled = enabled
    button.accessibilityTraits = enabled && controller.eligibility.fire ? .button : [.button, .notEnabled]
  }
}
#endif

private struct RealtimeRosterStrip: View {
  @Environment(\.dynamicTypeSize) private var dynamicTypeSize
  let players: [CombatWire.Player]
  let localPlayerID: String
  var body: some View {
    LazyVGrid(columns: Array(repeating: GridItem(.flexible()), count: dynamicTypeSize.isAccessibilitySize ? 1 : 2), spacing: 7) {
      ForEach(players) {player in
        VStack(alignment: .leading, spacing: 5) {
          HStack(spacing: 5) {
            Image(systemName: player.connected ? "checkmark.circle.fill" : "circle.dashed")
              .foregroundStyle(player.connected ? VKZPalette.ready : VKZPalette.pending)
            Text(player.displayName + (player.id == localPlayerID ? " · YOU" : "")).font(.caption.bold()).fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
            Text("\(player.kills)/\(player.deaths)").font(.caption2.monospacedDigit())
          }
          ProgressView(value: Double(player.health), total: 100).tint(player.health <= 34 ? VKZPalette.danger : VKZPalette.ready)
          Text(RealtimeArenaPresentation.Sighting.rosterStatus(connected: player.connected, health: player.health))
            .font(.caption2).foregroundStyle(VKZPalette.textMuted)
        }
        .padding(9).background(.black.opacity(0.6), in: RoundedRectangle(cornerRadius: 12))
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("\(player.displayName), \(player.health) health, \(player.kills) kills, \(player.deaths) deaths, \(RealtimeArenaPresentation.Sighting.rosterAccessibilityStatus(connected: player.connected))")
      }
    }
  }
}
