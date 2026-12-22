import AVFoundation
import Foundation
import os

// MARK: - LiveLatencyGuard (port of LiveLatencyGuard.kt)
//
// Per-tile live-edge RATE control, the active companion to LiveTelemetry.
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
//  - plausible band (1 ms .. 60 s): real rebuffer lag lives here — the
//    cushion tiers below
//  - outside the band: epoch offset or a wedged window — speed reset to
//    1.0x and hands off; the engine's stall watchdog owns dead sockets
//    and steady 1x consumption owns drift recovery.
//
// THE POLICY (2026-12-22, "cushion band"). `lag` below is
// buffered.end - currentTime, i.e. the lookahead the playhead rides on:
//
//   lag  <  2.2 s     -> 0.90x   rebuild the cushion
//   2.2 s .. 3.0 s    -> leave the rate alone (dead band = hysteresis)
//   3.0 s .. 4.0 s    -> 1.00x
//   4.0 s .. 7.0 s    -> 1.05x   catch up
//   lag  >  7.0 s     -> 1.15x
//
// Why there is a SLOW tier now: the hub hands out ONE fragment per
// fragment period at media/wall ratio 1.00 (measured on the wire by
// tools/ws_cadence.py — 2.0 s of media every ~2.0 s, continuous
// timeline), so consumption exactly matches production and the cushion
// never grows on its own. Every second of lookahead is borrowed latency,
// and the only way to buy it back without a seek is to consume slower
// than the feed produces. The old policy (catch up above 1.5 s, back to
// 1.0x at <= 0.75 s) parked the playhead UNDER one fragment period from
// the live edge, where one late fragment empties the item and the tile
// buffers — the identical geometry the web client showed before its
// 1.8/3.4 s band (tools/live.html), and the reason `shopcam` /
// `backdoor` were the two tiles that buffered. 2.2 s is one 2 s fragment
// plus margin; the dead band is what stops the tiers flapping at 1 Hz.
//
// Why 0.90x and not a pause: the engine's starvation watchdog reads a
// stopped player as a wedged one (rate == 0 gets 18 ticks of grace, then
// a re-prepare — LiveStreamImpl.pausedStarveTicks) and a re-prepare
// drops the cushion to zero again. Slowing keeps the playhead advancing
// and telemetry `pos` ticking, and is the knob this class has always
// owned. At 0.90x the cushion grows 0.1 s per second, so lifting a
// post-re-anchor playhead from 0.8 s to 2.2 s costs ~14 s of barely
// perceptible slow-motion and then holds at 1.00x. A slow episode that
// never exits means the tap itself runs below real time and no client
// rate can fix that — SLOW_EPISODE_WARN_S says so in the log.
//
// iOS translation (boundary_analysis §2.6/§6):
//  - STATE_READY gate → `player.rate == 0 || item.isPlaybackBufferEmpty`
//    (mid-recovery: reset speed, skip the tick — a fresh 1.0x makes the
//    post-rebuffer catch-up honest)
//  - speed read AND written via `player.rate`. R9 first-build check:
//    `timecontrolRate` does not exist on AVPlayer (the only timecontrol
//    member is the read-only `timeControlStatus`), so `rate` is the
//    single settable speed, and the tick re-reads it every second, so a
//    rate dropped during a buffering transition (or by a re-prepare's
//    play()) is simply re-armed on the next tick. Constants are Float to
//    match `rate`'s type. AVPlayerItem's deprecated canPlaySlowForward
//    family is NOT consulted (deprecated, and meaningless for a
//    resource-loaded live asset) — telemetry's `rate=` field is the
//    arbiter of whether the slow tier actually took.
//  - the guard NEVER starts or resumes playback: it does not write `rate`
//    while the player is stopped, so the detail screen's pause toggle and
//    a tile that has not started yet are left alone.
//  - 1 s DispatchSourceTimer on main; registry keyed by
//    ObjectIdentifier(engine) (IdentityHashMap counterpart)
//
// Ownership (interface_proposal checklist item 6): the ENGINE starts/
// stops this inside connect()/disconnect(); screens never call it.
// NO SEEK, EVER — the epoch lesson is platform-independent.
//
// Android parity note: LiveLatencyGuard.kt keeps the old 1.5/2.5/<=0.75 s
// tiers on purpose — Media3's default LoadControl already buffers ~5 s, so
// its playhead does not sit under a fragment. Revisit only with Android
// numbers from cadence_probe's counterpart.

public enum LiveLatencyGuard {
    private static let TICK: Double = 1.0
    // Lookahead below which the playhead is within one fragment period of
    // the live edge and must slow down to rebuild cushion. See the header.
    private static let CUSHION_MIN_MS = 2_200.0
    // Top of the dead band: above this, stop slowing (and stop catching
    // up). Everything between the two is left alone — that is the
    // hysteresis that keeps the tiers from flapping at 1 Hz.
    private static let CUSHION_HOLD_MS = 3_000.0
    private static let SOFT_MS = 4_000.0
    private static let FAST_MS = 7_000.0
    // Above this, `buffered - pos` is an epoch offset, not staleness (the
    // sub feed's RTP clock reads ~68000 s; the main tap's uptime several
    // hundred). Real rebuffer lag essentially never exceeds a minute.
    private static let PLAUSIBLE_LAG_MAX_MS = 60_000.0
    // Playback-rate tiers. Float, not Double: AVPlayer.rate is Float, and
    // mixing the two in `player.rate < speed` is what the first build
    // flagged. Float(1.05) rounds to 1.0499999 — immaterial at 1 Hz.
    private static let CUSHION_SPEED: Float = Float(0.9)
    private static let CATCHUP_SPEED: Float = Float(1.05)
    private static let CATCHUP_FAST_SPEED: Float = Float(1.15)
    // One continuous 0.9x episode longer than this is a finding, not
    // tuning: the tile is consuming slower than the tap produces.
    private static let SLOW_EPISODE_WARN_S = 20.0
    // A rate write is only issued when the player's rate differs from the
    // target by more than this (Float equality is not the friend here).
    private static let RATE_EPS: Float = 0.005

    private static let lock = NSLock()
    private struct Entry {
        let timer: DispatchSourceTimer
        // Sticky once the playhead has left zero: everything below measures
        // live-edge lag, which is only meaningful after the first playback
        // tick (see tick()'s startup-phase comment).
        var hadPlayback = false
        // Start of the current 0.9x episode (nil while at/above 1.0x).
        var slowSince: Date?
        var slowWarned = false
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
            setSpeed(tag: tag, id: id, player: player, to: 1.0, lagMs: nil,
                     why: player.rate == 0 ? "stopped" : "buffer empty")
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

        let lagMs = (buffered - CMTimeGetSeconds(player.currentTime())) * 1000.0

        if lagMs <= 0 || lagMs > PLAUSIBLE_LAG_MAX_MS {
            // Epoch offset (absolute sample times) or a wedged ready
            // window: `buffered - pos` is not staleness here. Don't game
            // it — reset any speed and leave it to steady 1x consumption
            // and the stall watchdog.
            setSpeed(tag: tag, id: id, player: player, to: 1.0, lagMs: lagMs,
                     why: "lag not plausible")
        } else if lagMs > FAST_MS {
            // Two catch-up tiers: bursts push the fill up a fragment or
            // two at a time, so a deep-ish band deserves the faster rate.
            // Both thresholds sit ABOVE the cushion band on purpose: a
            // catch-up tier and the slow tier fighting over one playhead
            // is how a guard oscillates.
            setSpeed(tag: tag, id: id, player: player, to: CATCHUP_FAST_SPEED,
                     lagMs: lagMs, why: "far behind live edge")
        } else if lagMs > SOFT_MS {
            setSpeed(tag: tag, id: id, player: player, to: CATCHUP_SPEED,
                     lagMs: lagMs, why: "behind live edge")
        } else if lagMs < CUSHION_MIN_MS {
            // THE FIX: under one fragment period of lookahead, consume
            // slower than the feed produces until the cushion is back. On
            // a ratio-1.00 tap this is the only non-seeking way to
            // accumulate cushion.
            setSpeed(tag: tag, id: id, player: player, to: CUSHION_SPEED,
                     lagMs: lagMs, why: "cushion under one fragment")
        } else if lagMs > CUSHION_HOLD_MS {
            setSpeed(tag: tag, id: id, player: player, to: 1.0, lagMs: lagMs,
                     why: "cushion restored")
        }
        // CUSHION_MIN_MS .. CUSHION_HOLD_MS: the dead band, where the rate
        // is left exactly as it is. That is what gives the tiers their
        // hysteresis instead of a rewrite every second.
    }

    /// Write `player.rate` when it differs from the target, log the
    /// transition (the syslog signature a device run is graded on), and
    /// maintain the slow-episode timer.
    ///
    /// Never writes while stopped: `rate == 0` is either the detail
    /// screen's pause or a player that has not started, and starting
    /// playback is not this class's job (the old resetSpeedIfNeeded got the
    /// same guarantee by only ever pulling rates above 1 down).
    private static func setSpeed(tag: String, id: ObjectIdentifier,
                                 player: AVPlayer, to want: Float,
                                 lagMs: Double?, why: String) {
        let have = player.rate
        if have > 0 && abs(have - want) > RATE_EPS {
            player.rate = want
            let lag = lagMs.map { String(format: " lag=%.2fs", $0 / 1000.0) } ?? ""
            let line = "\(tag) guard rate \(String(format: "%.2f", have))"
                + " -> \(String(format: "%.2f", want))\(lag) (\(why))"
            SCLog.live.info("\(line, privacy: .public)")
        }
        noteSlowEpisode(tag: tag, id: id, want: want)
    }

    /// How long has the 0.9x tier been continuous? A tile that stays slow
    /// for tens of seconds is consuming slower than the tap produces, and
    /// no client-side rate fixes that: say so once instead of letting it
    /// look like tuning.
    private static func noteSlowEpisode(tag: String, id: ObjectIdentifier, want: Float) {
        let now = Date()
        let message: String? = lock.locked { () -> String? in
            guard var e = entries[id] else { return nil }
            var out: String?
            if want < 1.0 {
                if e.slowSince == nil {
                    e.slowSince = now
                    e.slowWarned = false
                } else if !e.slowWarned, let since = e.slowSince {
                    let held = now.timeIntervalSince(since)
                    if held > SLOW_EPISODE_WARN_S {
                        e.slowWarned = true
                        out = "\(tag) slow tier held \(String(format: "%.0f", held))s"
                            + " (tap below real time: no client fix)"
                    }
                }
            } else {
                e.slowSince = nil
                e.slowWarned = false
            }
            entries[id] = e
            return out
        }
        if let message {
            SCLog.live.info("\(message, privacy: .public)")
        }
    }
}