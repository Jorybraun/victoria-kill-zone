import { LIMITS } from "@vkz/combat-protocol";

/** Monotonic timer scheduling, independent of persisted logical match time. */
export class TickCadence {
  constructor(private anchor: number) {}
  reset(now: number): void { this.anchor = now; }
  stalled(now: number): boolean { return now - this.anchor > 250; }
  delay(now: number): number { return Math.max(1, LIMITS.tickMs - Math.max(0, now - this.anchor)); }
  committedTick(): void { this.anchor += LIMITS.tickMs; }
  inputTick(currentTick: number, receivedAtMs: number): number {
    return currentTick + Math.max(1, Math.ceil((receivedAtMs - this.anchor) / LIMITS.tickMs));
  }
  // Keep the actual offset within the assigned interval, including catch-up
  // ticks. A queued arrival cannot predate the last committed boundary.
  inputMatchTime(matchTimeMs: number, receivedAtMs: number): number {
    return matchTimeMs + Math.max(0, receivedAtMs - this.anchor);
  }
  interpolate(matchTimeMs: number, now: number): number {
    return matchTimeMs + Math.min(LIMITS.tickMs, Math.max(0, now - this.anchor));
  }
}
