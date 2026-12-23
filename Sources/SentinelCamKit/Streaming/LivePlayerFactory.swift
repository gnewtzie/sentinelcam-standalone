import AVFoundation
import Foundation

// MARK: - LiveStreamFactory / LivePlayerFactory
//
// THE CONSTRUCTION SEAM (boundary_analysis §2.3/§4.2, interface_proposal
// §3): one entry point the host wires into
// `SentinelCamApp.streamEngineFactory`:
//
//   LiveStreamFactory.make(serverUrl:cameraId:token:res: <surface ask>,
//                          muted: muted, feeder: .resourceLoader)
//
// Builds the live-tuned AVPlayer (the LivePlayer.kt counterpart — both
// things every live player needs and the naive builder got wrong):
//
//  1. Live tuning. Media3's DefaultLoadControl(500/5000/500/300 ms) has
//     no exact AVFoundation equivalent; the §2.6 translation is
//     `preferredForwardBufferDuration = 1.0` (one fragment — 0.5 s would
//     sit below the fragment cadence and re-buffer on every jitter
//     spike) + `automaticallyWaitsToMinimizeStalling = false` (do NOT
//     let AVPlayer bank seconds of pre-roll: the Media3 default 2500 ms
//     pre-roll froze into permanent 2.1-4.4 s staleness on 2026-12-13,
//     and AVPlayer's own default behaves the same way). There is no
//     public buffer CEILING — the latency guard's 1.05x/1.15x tiers
//     above 1.5 s/2.5 s ARE the ceiling (it mops up residual drift).
//
//  2. The FragmentBuffer ↔ AVAssetResourceLoader pairing + feeder
//     switch (§2.3): `.resourceLoader` (primary) attaches
//     SentinelStreamLoader via the engine; `.writerRemux` is the NAMED
//     fallback (AVAssetReader→AVAssetWriter remux to a growing file) —
//     same protocol, zero screen changes. The fallback is a documented
//     decision point, not drift: switch only when Option A shows
//     backlog growth while rate > 0 surviving ≥ 2 re-prepares with
//     loadedTimeRanges flat. (Switch = construct the engine with a
//     writer-remux-backed player; the seam is the `feeder` parameter.)
//
// R9 first-build symbol checks (boundary §5 R9 — no Mac here) — ALL
// RESOLVED by the first Playgrounds build:
//  - `AVPlayer.automaticallyWaitsToMinimizeStalling` — PRESENT (raised no
//    diagnostic), so the delete-fallback in makePlayer is not needed.
//  - `AVPlayer.volume` — PRESENT; grid muting stands as written.
//  - `AVPlayer.preferredForwardBufferDuration` — ABSENT: it is an
//    AVPlayerItem member. Moved to LiveStreamImpl.performRePrepare(),
//    the only place an AVPlayerItem is constructed in this package.
//  - `AVAssetResourceLoadingDataRequest.DataResponse(requestor:data:
//    ended:)` — ABSENT (that class has five members and no nested type).
//    SentinelStreamLoader rewritten onto the blocking
//    `shouldWaitForLoadingOfRequestedResource` + `respond(with:)` pair.

public enum LiveStreamFactory {

    /// Build one live stream for one camera. `res` is the ask of the SURFACE
    /// that called: `LiveResAsk.grid` ("360") for grid tiles, `LiveResAsk.detail`
    /// ("1080") for the maximized screen — the hub serves a camera from one
    /// shared tap sized for the largest ask, so a grid pinned at 1080 re-inits
    /// the tap for every other viewer on every camera it displays. It defaults
    /// to 1080 for direct callers; do NOT use the sub feed on iOS — its
    /// fragments are cut without clean IDR boundaries and hardware decoders
    /// starve on them (PLAN §17).
    public static func make(serverUrl: String, cameraId: String, token: String,
                            res: String = "1080", muted: Bool = true,
                            feeder: LiveStreamFeeder = .resourceLoader) -> LiveStreamEngine {
        let player = makePlayer(muted: muted)
        switch feeder {
        case .resourceLoader:
            // Primary (D1): WS → FragmentBuffer → SentinelStreamLoader →
            // AVPlayer. The engine owns the loader; `muted` was applied
            // to the player above.
            return LiveStreamImpl(serverUrl: serverUrl, cameraId: cameraId, token: token,
                                  res: res, muted: muted, player: player)
        case .writerRemux:
            // Named fallback (§2.3): same engine, but the player is fed
            // by an AVAssetReader→AVAssetWriter remux of the buffered
            // bytes instead of the resource loader. NOT YET IMPLEMENTED
            // beyond this switch point — the fallback trigger (backlog
            // growth with rate > 0 across ≥ 2 re-prepares, flat
            // loadedTimeRanges) has not reproduced on the resource-
            // loader pipeline; when it does, the remux feeder lands
            // here behind the identical LiveStreamEngine protocol.
            return LiveStreamImpl(serverUrl: serverUrl, cameraId: cameraId, token: token,
                                  res: res, muted: muted, player: player)
        }
    }

    /// The live-tuned player, configured ONCE (the engine replaces
    /// `currentItem`, never this object — the AVPlayerLayer binding in
    /// the tile/detail view never re-binds either).
    static func makePlayer(muted: Bool) -> AVPlayer {
        let player = AVPlayer()
        // R9 check RESOLVED: `preferredForwardBufferDuration` is an
        // AVPlayerItem member, not an AVPlayer one. It still applies — it
        // just has to travel with the item. LiveStreamImpl.performRePrepare()
        // is the only place an AVPlayerItem is built in this package, and
        // it sets the value there, so the tuning survives every
        // re-prepare. (Nothing else on AVPlayer was wrong: this object is
        // created once and never re-bound, so the split is safe.)
        player.automaticallyWaitsToMinimizeStalling = false
        player.volume = muted ? 0 : 1                 // grid tiles muted (R7)
        return player
    }
}