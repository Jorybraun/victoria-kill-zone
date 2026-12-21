import Foundation

/// NTP-style four-timestamp estimate. Inputs use monotonic local milliseconds;
/// wall clock changes cannot move bullets. Authority recovery resets the estimate.
struct CombatClock: Sendable {
  struct Sample: Sendable {var offset: Double; var uncertainty: Double; var localReceived: Double}
  private var samples: [Sample] = []
  private(set) var uncertaintyMs: Double = .infinity
  private(set) var offsetMs: Double?
  private(set) var lastSampleAtMs: Double?

  mutating func reset() {self = CombatClock()}

  @discardableResult
  mutating func observe(localSentMs: Double, serverReceivedMs: Double, serverSentMs: Double,
                        localReceivedMs: Double, sighting: Bool = false, maintaining: Bool = false) -> Bool {
    guard [localSentMs,serverReceivedMs,serverSentMs,localReceivedMs].allSatisfy({$0.isFinite && $0 >= 0}),
      localReceivedMs >= localSentMs, serverSentMs >= serverReceivedMs else {return false}
    let rtt = (localReceivedMs - localSentMs) - (serverSentMs - serverReceivedMs)
    guard rtt >= 0, rtt <= 5000 else {return false}
    let offset = ((serverReceivedMs - localSentMs) + (serverSentMs - localReceivedMs)) / 2
    // The Worker interpolates its clock only as far as the next 50 ms tick.
    // A late tick can produce one low server timestamp on both phones even
    // when its ping was fast. Never let that sample replace a calibrated
    // clock or refresh its age. Sustained shifts require new evidence.
    if sighting, maintaining, samples.count >= 5, let offsetMs, let lastSampleAtMs,
      (0...1500).contains(localReceivedMs - lastSampleAtMs),
      offsetMs - offset > 20, offsetMs - offset <= 50 {
      return false
    }
    samples.removeAll {localReceivedMs - $0.localReceived > 10_000}
    samples.append(Sample(offset:offset,uncertainty:rtt / 2,localReceived:localReceivedMs))
    if samples.count > 16 {samples.removeFirst(samples.count - 16)}
    guard var best = samples.min(by:{$0.uncertainty < $1.uncertainty}) else {return false}
    // A late tick can also be the fastest handshake reply. If three recent
    // samples agree that it was behind, use their fastest measured offset.
    if sighting, samples.count >= 5 {
      let window = samples.suffix(5).filter {$0.uncertainty <= 60}
      let supported = window.filter { candidate in
        window.filter {abs($0.offset - candidate.offset) <= 12}.count >= 3
      }
      if let anchor = supported.min(by: {$0.uncertainty < $1.uncertainty}),
        anchor.offset - best.offset > 12, anchor.offset - best.offset <= 50 {
        best = anchor
      }
    }
    // Include disagreement with the newest sample; a path/clock discontinuity
    // cannot hide behind an old, low-RTT sample and falsely unlock spatial fire.
    uncertaintyMs = best.uncertainty + max(0, abs(offset - best.offset) - rtt / 2)
    offsetMs = best.offset; lastSampleAtMs = localReceivedMs
    return true
  }

  func isReady(at localMs: Double, sighting: Bool = false, maintaining: Bool = false) -> Bool {
    guard let lastSampleAtMs, samples.count >= 3,
      localMs >= lastSampleAtMs, localMs - lastSampleAtMs <= 3000 else {return false}
    if uncertaintyMs <= 25 {return true}

    // The ray and target in Quick Duel come from the same camera. Allow a
    // steady round trip up to 120 ms after five samples. That budgets 60 ms
    // each way on a symmetric path and leaves 40 ms for frame delivery.
    // The authority still measures actual pose age at receipt.
    guard sighting, uncertaintyMs <= 60, let offsetMs, samples.count >= 5 else {return false}
    let window = samples.suffix(5)
    guard let oldest = window.first, let newest = window.last,
      localMs - oldest.localReceived <= 6000 else {return false}
    // A delayed return leg moves the midpoint by half the extra round trip.
    // Subtract only that measured excess before checking the offset jump.
    let difference = abs(newest.offset - offsetMs)
    guard difference <= 20 + max(0, newest.uncertainty - uncertaintyMs) else {return false}
    func agrees(_ sample: Sample) -> Bool {
      sample.uncertainty <= 60 && abs(sample.offset - offsetMs) <= 12
    }
    if window.filter(agrees).count >= 3 {return true}
    // Only an established clock can bridge a short burst of jitter. Require
    // three agreeing replies in four seconds, one in the last 1.5 seconds.
    guard maintaining else {return false}
    let good = samples.suffix(7).filter {localMs - $0.localReceived <= 4000 && agrees($0)}
    return good.count >= 3 && localMs - (good.last?.localReceived ?? -.infinity) <= 1500
  }

  /// Liveness alone never authorizes an action. A single late pong or an
  /// unrelated snapshot cannot keep a nonresponsive connection alive.
  func receivingReplies(at now: Double) -> Bool {
    let recent = samples.suffix(3)
    return recent.count == 3 && recent.allSatisfy {
      (0...3000).contains(now - $0.localReceived) && $0.uncertainty <= 500
    }
  }

  func matchTime(at localMs: Double) -> Double? {
    guard localMs.isFinite, let offsetMs else {return nil}
    return max(0, localMs + offsetMs)
  }
}
