import AVFoundation
import Foundation

// MARK: - LiveLatencyGuard (port of LiveLatencyGuard.kt)
//
// Per-tile live-edge catch-up, the active companion to LiveTelemetry.
//
// Why this is subtler than it looks: the WS pipeline's sample times ride
// ABSOLUTE epochs (the sub feed carries the camera's ~19 h RTP clock,
// the main tap its uptime), and a subscription only ever receives
// fragments published after it attached — so the first sample IS the
// live edge and the player is live from its first frame. A raw
// `buffered - pos` reading can therefore be a ~19-hour "latency" that
// is pure epoch offset, and a hard seek into it COLLAPSES the ready
// window: 15 seeks across both channels on 2026-12-13, 15 collapses
// (415/488/572/633/68157 s), zero survivors. The hard seek is gone;
// what remains:
//
//  - startup phase: no measurement until the first playback tick
//    (currentTime() > 0), so epoch offsets are never gamed
//  - plausible band (1 ms .. 60 s): real rebuffer lag lives here —
//    latency > 2.5 s -> 1.15x catch-up, > 1.5 s -> 1.05x, back under
//    0.75 s -> 1.0x
//  - outside the band: epoch offset or a wedged window — speed reset to
//    1.0x and hands off; the engine's stall watchdog owns dead sockets
//    and steady 1x consumption owns drift recovery.
//
// iOS translation (boundary_analysis §2.6/§6):
//  - STATE_READY gate → `player.rate == 0 || item.isPlaybackBufferEmpty`
//    (mid-recovery: reset speed, skip the tick — a fresh 1.0x makes the
//    post-rebuffer catch-up honest)
//  - speed read AND written via `player.rate`. R9 first-build check:
//    `timecontrolRate` does not exist on AVPlayer (the only timecontrol
//    member is the read-only `timeControlStatus`), so the Android
//    playbackParameters-dance worry is moot — `rate` is the single
//    settable speed, and the tick re-reads it every second, so a rate
//    dropped during a buffering transition is simply re-armed on the
//    next tick. Constants are Float to match `rate`'s type.
//  - 1 s DispatchSourceTimer on main; registry keyed by
//    ObjectIdentifier(engine) (IdentityHashMap counterpart)
//
// Ownership (interface_proposal checklist item 6): the ENGINE starts/
// stops this inside connect()/disconnect(); screens never call it.
// NO SEEK, EVER — the epoch lesson is platform-independent.

public enum LiveLatencyGuard {
    private static let TICK: Double = 1.0
    private static let SOFT_MS = 1_500.0
    private static let FAST_MS = 2_500.0
    // Above this, `buffered - pos` is an epoch offset, not staleness (the
    // sub feed's RTP clock reads ~68000 s; the main tap's uptime several
    // hundred). Real rebuffer lag essentially never exceeds a minute.
    private static let PLAUSIBLE_LAG_MAX_MS = 60_000.0
    // Playback-rate tiers. Float, not Double: AVPlayer.rate is Float, and
    // mixing the two in `player.rate < speed` is what the first build
    // flagged. Float(1.05) rounds to 1.0499999 — immaterial at 1 Hz.
    private static let CATCHUP_SPEED: Float = Float(1.05)
    private static let CATCHUP_FAST_SPEED: Float = Float(1.15)

    private static let lock = NSLock()
    private struct Entry {
        let timer: DispatchSourceTimer
        // Sticky once the playhead has left zero: everything below measures
        // live-edge lag, which is only meaningful after the first playback
        // tick (see tick()'s startup-phase comment).
        var hadPlayback = false
    }
    private static var entries: [ObjectIdentifier: Entry] = [:]

    public static func start(tag: String, engine: LiveStreamEngine) {
        stop(engine: engine)
        let id = ObjectIdentifier(engine)
        let timer = DispatchSource.makeTimerSource(queue: .main)
        timer.schedule(deadline: .now() + TICK, repeating: TICK)
        timer.setEventHandler { [weak engine] in
            guard let engine else { return }
            let alive = lock.locked { entries[id] != nil }
            guard alive else { return }   // stop()d between fire and run
            tick(tag: tag, engine: engine)
        }
        lock.locked { entries[id] = Entry(timer: timer) }
        timer.resume()
    }

    public static func stop(engine: LiveStreamEngine?) {
        guard let engine else { return }
        let id = ObjectIdentifier(engine)
        let entry = lock.locked { entries.removeValue(forKey: id) }
        entry?.timer.cancel()
    }

    private static func tick(tag: String, engine: LiveStreamEngine) {
        let id = ObjectIdentifier(engine)
        let player = engine.player

        // Mid-recovery gate (STATE_READY counterpart): buffering or
        // stopped — don't fight the player; a fresh 1.0x makes the
        // post-rebuffer catch-up honest.
        // (ObjC `playbackBufferEmpty` imports to Swift as
        // `isPlaybackBufferEmpty` — the compiler renames it.)
        if player.rate == 0 || (player.currentItem?.isPlaybackBufferEmpty ?? false) {
            resetSpeedIfNeeded(player)
            return
        }

        guard let buffered = bufferedEnd(of: player) else { return }  // TIME_UNSET analogue

        // Startup phase (hadPlayback gate): these streams carry
        // ABSOLUTE-epoch sample times (the sub feed rides the camera's
        // ~19 h RTP clock, the main tap its uptime), so a never-started
        // player's latency reads as the whole epoch, not staleness.
        // Every un-gated guard on this box hard-seeked there and
        // collapsed the ready window (deterministic 2026-12-13:
        // 415/488/572/633/68157 s "latencies", all seeking, all
        // collapsing). Wait for the first real playback tick — from
        // then on buffered - pos is true live-edge lag.
        if !lock.locked({ entries[id]?.hadPlayback ?? false }) {
            if CMTimeGetSeconds(player.currentTime()) > 0 {
                lock.locked { entries[id]?.hadPlayback = true }
            }
            return
        }

        let latencyMs = (buffered - CMTimeGetSeconds(player.currentTime())) * 1000.0

        if latencyMs <= 0 || latencyMs > PLAUSIBLE_LAG_MAX_MS {
            // Epoch offset (absolute sample times) or a wedged ready
            // window: `buffered - pos` is not staleness here. Don't game
            // it — reset any speed and leave it to steady 1x consumption
            // and the stall watchdog.
            resetSpeedIfNeeded(player)
        } else if latencyMs > FAST_MS {
            // Two catch-up tiers: bursts push the fill up a fragment or
            // two at a time, so a deep-ish band deserves the faster rate.
            raiseSpeed(player, to: CATCHUP_FAST_SPEED)
        } else if latencyMs > SOFT_MS {
            raiseSpeed(player, to: CATCHUP_SPEED)
        } else if latencyMs <= SOFT_MS / 2 {
            resetSpeedIfNeeded(player)
        }
    }

    private static func resetSpeedIfNeeded(_ player: AVPlayer) {
        if player.rate > 1 { player.rate = 1.0 }
    }

    private static func raiseSpeed(_ player: AVPlayer, to speed: Float) {
        if player.rate < speed { player.rate = speed }
    }
}