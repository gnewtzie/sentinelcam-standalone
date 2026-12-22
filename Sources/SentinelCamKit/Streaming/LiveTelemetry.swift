import AVFoundation
import Foundation
import os

// MARK: - Shared live logging + latency helpers
//
// SCLive was the Android logcat tag for the whole live pipeline (frame
// logging, reconnect reasons, telemetry lines, guard events). iOS
// counterpart: one os.Logger, subsystem "sentinelcam", category "live"
// (boundary_analysis §6) — visible in Console.app / `log stream
// --predicate 'subsystem == "sentinelcam"'`.

enum SCLog {
    static let live = Logger(subsystem: "sentinelcam", category: "live")
}

/// Max end of `loadedTimeRanges` in seconds, or nil when nothing is
/// buffered yet (the loadedTimeRanges analogue of Media3's
/// `C.TIME_UNSET` bufferedPosition).
func bufferedEnd(of player: AVPlayer) -> Double? {
    guard let ranges = player.currentItem?.loadedTimeRanges as? [NSValue], !ranges.isEmpty else {
        return nil
    }
    var end = 0.0
    for v in ranges {
        // loadedTimeRanges boxes CMTimeRange, so unbox with timeRangeValue
        // (-> CMTimeRange, which has .start/.duration). NSValue.timeValue
        // unboxes a bare CMTime and has no .rangeValue.
        let r = v.timeRangeValue
        end = Swift.max(end, CMTimeGetSeconds(r.start) + CMTimeGetSeconds(r.duration))
    }
    return end
}

// MARK: - LiveTelemetry (port of LiveTelemetry.kt)
//
// Per-tile live-view telemetry, one line per engine every 5 s (tag =
// camera id):
//   pos / buffered (player timeline) / latency (buffered - pos, the
//   live-edge lag) / backlog (unread WS bytes still sitting in the
//   FragmentBuffer, KB) / playbackState. This is the observability hook
//   for live-latency tuning: `latency` is what the viewer actually
//   perceives as staleness.
//
// Registry keyed by ObjectIdentifier(engine) (IdentityHashMap<Player,
// Runnable> counterpart); timers run on main. Ownership (interface_
// proposal checklist item 6): the ENGINE starts/stops this inside
// connect()/disconnect() — screens never call it.

public enum LiveTelemetry {
    private static let lock = NSLock()
    private struct Entry { let timer: DispatchSourceTimer }
    private static var entries: [ObjectIdentifier: Entry] = [:]

    public static func start(tag: String, engine: LiveStreamEngine) {
        stop(engine: engine)
        let id = ObjectIdentifier(engine)
        let timer = DispatchSource.makeTimerSource(queue: .main)
        timer.schedule(deadline: .now() + 5.0, repeating: 5.0)
        timer.setEventHandler { [weak engine] in
            guard let engine else { return }
            let running = lock.locked { entries[id] != nil }   // identity re-check
            guard running else { return }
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
        let player = engine.player
        let pos = CMTimeGetSeconds(player.currentTime())
        guard let buffered = bufferedEnd(of: player) else { return }
        let latency = buffered - pos
        let backlogKB = engine.buffer.available() / 1024
        // Android logged the Media3 playbackState int; the iOS analogue
        // pair is the item status + effective rate (rate also shows the
        // guard's catch-up tiers working).
        let status = player.currentItem?.status.rawValue ?? -1
        let rate = player.rate
        // Picture-progress probes, added 2026-12-22 after a device run
        // reported the undecidable state — tile black, WS frames landing,
        // telemetry ticking, item apparently fine. `status=1` proves the
        // READER is happy, nothing more; these three say whether a PICTURE
        // exists:
        //   ps=      item.presentationSize — zero until the first video frame
        //            is decoded, so `ps=0x0` with a moving `pos` is exactly
        //            "playing nothing" (the web analogue is
        //            totalVideoFrames frozen while buffered grows).
        //   empty=   playbackBufferEmpty  — AVFoundation says it starved.
        //   keepup=  playbackLikelyToKeepUp — AVFoundation says it can play.
        // `empty`/`keepup` both false with a growing `buffered` is the wedge
        // the web client hit at a mid-session tap swap (streaming skill,
        // "stall→watchdog→seek loop"); the iOS analogue was never testable
        // because the numbers were <private> and the picture state
        // unlogged.
        let item = player.currentItem
        let ps = item?.presentationSize ?? .zero
        // Swift renames the AVFoundation BOOL getters to `is…`: writing
        // `item.playbackBufferEmpty` is a CI compile error
        // ("'playbackBufferEmpty' has been renamed to
        // 'isPlaybackBufferEmpty'", run 51177832045), not a warning.
        let empty = item?.isPlaybackBufferEmpty ?? false
        let keepup = item?.isPlaybackLikelyToKeepUp ?? false
        // Every interpolated value that is built with String(format:) needs an
        // explicit `privacy: .public`. os_log marks Swift String
        // interpolations private by default, so through v33 the device log
        // read `pos=<private>s buffered=<private>s latency=<private>s
        // rate=<private>` (verified in tools/ios_evidence/v32run.log) and the
        // only readable columns were backlog and item status. The run sheet
        // grades a device build on the latency/rate columns, so they have to
        // survive capture. Integers (backlogKB, status) are public already.
        SCLog.live.info("\(tag, privacy: .public) pos=\(String(format: "%.1f", pos), privacy: .public)s buffered=\(String(format: "%.1f", buffered), privacy: .public)s latency=\(String(format: "%.1f", latency), privacy: .public)s backlog=\(backlogKB)KB state=\(status) rate=\(String(format: "%.2f", rate), privacy: .public) ps=\(Int(ps.width))x\(Int(ps.height)) empty=\(empty ? 1 : 0) keepup=\(keepup ? 1 : 0)")
    }
}

// Tiny NSLock convenience so the registry reads stay one-liners
// (module-internal; used by LiveTelemetry + LiveLatencyGuard).
extension NSLock {
    @discardableResult
    func locked<T>(_ body: () -> T) -> T {
        lock(); defer { unlock() }
        return body()
    }
}