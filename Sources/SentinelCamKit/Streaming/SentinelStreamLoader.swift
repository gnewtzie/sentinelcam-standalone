import AVFoundation
import Foundation

// MARK: - SentinelStreamLoader
//
// AVAssetResourceLoaderDelegate that serves FragmentBuffer bytes to
// AVPlayer over the private `sentinelcam-live://` scheme — the direct
// counterpart of WsDataSource.kt (Media3 DataSource over the same ring).
// One instance per engine; all callbacks arrive on the engine's loader
// queue (the queue passed to asset.resourceLoader.setDelegate).
//
// The six WsDataSource contract lessons, translated (boundary_analysis
// §2.5):
//
//  1. METHOD CHOICE: the BLOCKING pair
//     `resourceLoader(_:shouldWaitForLoadingOfRequestedResource:)`. R9
//     first-build check RESOLVED — the async content-update form this
//     file was first written against does not exist in AVFoundation:
//     AVAssetResourceLoaderDelegate has no
//     `requestContentUpdatingForOffset:length:completionHandler:`
//     requirement, and AVAssetResourceLoadingDataRequest has exactly
//     five members (currentOffset, requestedLength, requestedOffset,
//     requestsAllDataToEndOfResource, respond(with:)) with no nested
//     DataResponse. The method was therefore never a witness and
//     AVFoundation would never have called it. The fallback this header
//     pre-planned is what shipped: claim the request, hold at most one
//     pending slot, and answer with `respond(with:)`.
//
//  2. OFFSET-EXACT READS (lesson 6): answer from
//     `dataRequest.currentOffset`, copying at most `requestedLength`,
//     and hand the bytes back through that SAME request's
//     `respond(with:)`. The request carries its own offset, so the
//     mispairing Media3 had to guard by hand (read(buf, offset, length)
//     ignoring offset → bogus atom header → extractor death) becomes
//     structural: there is no separate requestor left to get wrong.
//
//  3. NO DATA → PENDING, NOT EOF (lesson 5 structurally): AVPlayer's
//     "no bytes yet" state is a pending request, not end-of-stream, so
//     the `0 == EOF` mine disappears; what remains is the POLICY — hold
//     at most ONE pending request and let the engine's 30 s stall
//     watchdog be the death declaration (same constant as WsDataSource's
//     IDLE_EOF_MS). The next buffer write hops `feed()` over from the WS
//     queue and completes it.
//
//  4. RE-READ / OUT-OF-ORDER OFFSET: the buffer consumes as it delivers
//     (no read-behind retention), so `servedBytes` is the absolute
//     offset of the buffer's read cursor. A request with
//     `currentOffset < servedBytes` is a re-read: retention does not
//     allow it → zero-length response + SCLive log; the player then
//     stalls and the engine's starvation watchdog (§2.7) re-prepares.
//     A request AHEAD of the cursor is a gap (should not happen on a
//     sequential live asset): held as pending until the buffer reaches it.
//
//  5. GENERATION/RESET: `reset()` (engine calls it on every reconnect,
//     immediately around buffer.reset()) zeroes `servedBytes` and
//     generation-bumps the pending request so a completion racing in
//     from the WS queue is discarded — the loader-side twin of
//     LiveStreamImpl's retired-socket guard.
//
//  6. BYTE ACCOUNTING: `available()` is read by the 5 s telemetry
//     ticker on main — NSLock-guarded, microseconds, no callback.

public final class SentinelStreamLoader: NSObject, AVAssetResourceLoaderDelegate {

    private let buffer: FragmentBuffer
    private let cameraId: String
    /// All mutation of the fields below happens on the loader queue.
    private let loaderQueue: DispatchQueue

    /// Absolute stream offset of the buffer's read cursor (rule 4).
    private var servedBytes = 0
    /// Retired-request guard (rule 5): bumped by reset(); a pending
    /// request completion only fires when its generation still matches.
    private var generation = 0
    /// The single pending request slot (rule 3). Holding the request here
    /// is ALSO the strong reference the blocking form needs: AVFoundation
    /// drops its own hold once the delegate answers "I'll respond", so a
    /// slot that is never retained is a request that can be freed while
    /// the wire is still filling it.
    private var pending: PendingRequest?
    /// v42 (2026-12-23, `tools/ios_evidence/v41cold.log`): a content-information
    /// request that arrived BEFORE the live tap had a single byte, plus its sniff.
    /// At `frontier == 0` the only length available to publish is the 2 GB
    /// sentinel, and that first answer is what the whole session gets read
    /// against — so the answer waits here until `feed()` lands real bytes, and
    /// `answerPendingInfo()` gives it from the top of `pump()`, ahead of the data
    /// slot (the sniff is answered at the cursor it asked for, not behind it).
    private var pendingInfo: PendingRequest?
    /// Monotonic count of respond() calls — only used to throttle
    /// diagnostic logging (first 30, then every 200th).
    private var serveCount = 0
    /// v40: how many `AVAssetResourceRenewalRequest`s this loader has
    /// answered. Before v40 this was structurally always zero while every
    /// content-info answer promised a renewal in 5 s — see
    /// `resourceLoader(_:shouldWaitForRenewalOfRequestedResource:)`.
    private var renewalCount = 0
    /// v40: absolute host time of the last content-information answer, so a
    /// renewal line can show how long the promise actually held.
    private var lastInfoFilledMs = 0
    /// v41: the `contentLength` of the last content-information answer
    /// (`-1` = none yet). Logged on every data request as `pubLen=` so a huge
    /// `len=` can be blamed on our own sentinel or on a length AVFoundation
    /// cached earlier — `AVAssetResourceLoadingDataRequest` cannot report it.
    private var lastPublishedLength: Int64 = -1

    /// Monotonic host clock (ms) — same basis as LiveStreamImpl's timers.
    private static func nowMs() -> Int {
        Int(DispatchTime.now().uptimeNanoseconds / 1_000_000)
    }
    /// v25: requests at or below this size are treated as probe reads
    /// (the observed format sniff is len=2) and served WITHOUT
    /// consuming the buffer cursor (peek), so the follow-up
    /// full-range read at offset 0 still matches the cursor.
    private static let sniffMaxBytes = 64
    /// v39 (2026-12-23): the length a LIVE tap reports before ANY byte has
    /// arrived - "unknown", because there is nothing to report yet. v41 put the
    /// acquired frontier back as the length once bytes exist (see the
    /// content-information branch of handle()); this value survives only for the
    /// probe-before-bytes case, where publishing 0 would look like an empty file.
    private static let liveContentLength = Int64(Int32.max)
    /// v41 (2026-12-23): how far ahead of the read cursor a published length may
    /// run. The loader only ever finishes a request it can deliver IN FULL (v22
    /// rule), so a length is a promise: at ~55 KB/s per tile a 512 KB promise is
    /// keepable inside a few seconds, a 33 MB one (v37's frontier) is not and
    /// dies in the CoreMedia request timeout instead. The renewalDate re-query
    /// grows the window again ~5 s later, which is how the parser keeps chasing
    /// a growing live tap without ever being handed an unsatisfiable document.
    private static let liveLengthCapBytes = 512 * 1024
    /// v28 backstop: a data request THIS far ahead of the read cursor is
    /// not a sequential read — it is AVFoundation's epoch-media-time →
    /// byte-offset seek degenerating to the identity map (observed
    /// 2026-12-19 16:07:46, backdoor: `off=382795776 len=1764687871
    /// toEnd=true`, i.e. 24921.6 s × 15360 ticks asked for as BYTES; see
    /// LiveStreamImpl.normalizeTfdt for the full story and the primary
    /// fix, which normalizes the timeline so the seek never happens).
    /// The live buffer can never fill a gap this size; holding the
    /// request just burns it down to the CoreMedia "request timed out"
    /// failure. Instead: jump the cursor to the requested offset and
    /// serve the live head — fragments are self-describing boxes, so the
    /// bytes are valid at any claimed offset.
    private static let maxSkipGapBytes = 16 * 1024 * 1024

    private struct PendingRequest {
        let request: AVAssetResourceLoadingRequest
        /// Full length the player asked for (dataRequest.requestedLength).
        let length: Int
        let gen: Int
        /// Bytes already respond(with:)-ed for THIS request. A request is
        /// only finished once delivered == length (v22 fix).
        var delivered = 0
        /// v31: probe (sniff) requests must be served NON-consuming,
        /// even when they had to wait for bytes — see handle()/pump().
        var probe = false
        /// v42: true once this request's `contentInformationRequest` has been
        /// filled. A request may be answered exactly once (rule 2), so a slot
        /// that is re-homed into `pendingInfo` after its content info already
        /// went out must not publish a second length.
        var infoAnswered = false
    }

    init(buffer: FragmentBuffer, cameraId: String, queue: DispatchQueue) {
        self.buffer = buffer
        self.cameraId = cameraId
        self.loaderQueue = queue
    }

    // MARK: AVAssetResourceLoaderDelegate

    /// Claim every request (data AND content-information) and decide on
    /// the loader queue. Returning true without an immediate response is
    /// what turns the buffer's "no bytes yet" state into a PENDING
    /// request instead of an EOF (rule 3).
    public func resourceLoader(
        _ resourceLoader: AVAssetResourceLoader,
        shouldWaitForLoadingOfRequestedResource loadingRequest: AVAssetResourceLoadingRequest
    ) -> Bool {
        loaderQueue.async { [weak self] in
            guard let self else {
                loadingRequest.finishLoading()
                return
            }
            self.handle(loadingRequest)
        }
        return true
    }

    /// Peer cancelled (re-prepare, player teardown): retire the slot so a
    /// racing `feed()` cannot answer a request that is already dead.
    public func resourceLoader(
        _ resourceLoader: AVAssetResourceLoader,
        didCancel loadingRequest: AVAssetResourceLoadingRequest
    ) {
        loaderQueue.async { [weak self] in
            guard let self else { return }
            SCLog.live.info("\(self.cameraId, privacy: .public) loader cancel (had slot: \(self.pending != nil, privacy: .public) hadHeldInfo: \(self.pendingInfo != nil, privacy: .public))")
            if let held = self.pendingInfo, held.request === loadingRequest {
                // v42: a parked answer that the peer walked away from. The cancel
                // IS the answer for rule 2 — never fill or finish it afterwards.
                self.pendingInfo = nil
                return
            }
            guard let p = self.pending,
                  p.request === loadingRequest else { return }
            self.pending = nil
        }
    }

    /// v40 (2026-12-23, `.setup/out/syslog-v39cold.log`): honor the renewal
    /// contract this class has been BREAKING since v30.
    ///
    /// Every content-information answer sets `renewalDate = now + 5s`.
    /// Apple's wording for that property is a promise, not a hint: at the
    /// renewal date AVFoundation issues an `AVAssetResourceRenewalRequest`
    /// through THIS method, and "This value must be set sufficiently early
    /// enough to allow an AVAssetResourceRenewalRequest ... to finish before
    /// the actual expiry time, otherwise media playback may fail."
    ///
    /// Until v40 the delegate did not implement the method at all, so the
    /// promise expired ~5 s after every content-info answer and nothing ever
    /// refreshed it. That matches the cold-start log exactly: `loader
    /// content-info filled` appears ONCE per attempt for all 7 cameras (never
    /// a second content-info, never a renewal), the items serve 11+ MB of
    /// fragments, publish no loaded time range for 4 minutes, then die with
    /// `AVFoundationErrorDomain/-11800` (2x) and `/-11819` (5x). And the one
    /// tile that ever opened in the v39a session stopped at 4.1 s of media —
    /// just inside the 5 s expiry window.
    ///
    /// Answering it is the same conversation as the initial content-info
    /// probe: re-fill the content information (which re-arms the next renewal
    /// window) and finish the request once. A renewal that carries a
    /// dataRequest is a real read and goes through the normal path.
    public func resourceLoader(
        _ resourceLoader: AVAssetResourceLoader,
        shouldWaitForRenewalOfRequestedResource renewalRequest: AVAssetResourceRenewalRequest
    ) -> Bool {
        loaderQueue.async { [weak self] in
            guard let self else {
                renewalRequest.finishLoading()
                return
            }
            self.renewalCount += 1
            let sinceMs = self.lastInfoFilledMs == 0 ? -1 : Self.nowMs() - self.lastInfoFilledMs
            SCLog.live.info("\(self.cameraId, privacy: .public) loader renewal #\(self.renewalCount) (+\(sinceMs, privacy: .public)ms since content-info, cursor=\(self.servedBytes, privacy: .public) buffered=\(self.buffer.available(), privacy: .public) hadSlot=\(self.pending != nil, privacy: .public) hasDataReq=\(renewalRequest.dataRequest != nil, privacy: .public))")
            self.handle(renewalRequest)
        }
        return true
    }

    // MARK: Diagnostics (v40)

    /// Snapshot of the loader's on-queue state, for the engine's item
    /// heartbeat. Everything the live pipeline needs to explain a black tile
    /// — cursor, held slot, how much of the held request was answered, how
    /// many serves/renewals happened — lives behind the loader queue, so the
    /// read is dispatched there rather than peeked from main (rule 6).
    public struct Diagnostics {
        public let servedBytes: Int
        public let hasPending: Bool
        public let pendingLength: Int
        public let pendingDelivered: Int
        public let pendingIsProbe: Bool
        public let serves: Int
        public let renewals: Int
        public let generation: Int
    }

    public func sampleDiagnostics(_ completion: @escaping (Diagnostics) -> Void) {
        loaderQueue.async { [weak self] in
            guard let self else { return }
            let p = self.pending
            completion(Diagnostics(servedBytes: self.servedBytes,
                                   hasPending: p != nil,
                                   pendingLength: p?.length ?? 0,
                                   pendingDelivered: p?.delivered ?? 0,
                                   pendingIsProbe: p?.probe ?? false,
                                   serves: self.serveCount,
                                   renewals: self.renewalCount,
                                   generation: self.generation))
        }
    }

    // MARK: Loader-queue internals

    private func handle(_ loadingRequest: AVAssetResourceLoadingRequest) {
        // v25 (2026-12-19): fill contentInformationRequest on EVERY request
        // that carries one — the sniff request has BOTH a dataRequest
        // (off=0 len=2) AND a contentInformationRequest (Apple forums
        // 129155: "first request asking for ContentInfo and range 0-1"),
        // and the old `guard let dataRequest` branch skipped the fill for
        // exactly that request. Result: no content info → CoreMedia cannot
        // classify the content → assetProperty_FormatReader fails with
        // -12847 (FileNotRecognized) 4 ms after the sniff → no further
        // requests, ever. SO 24746453 confirms: contentType must be a UTI
        // (AVFileType.mp4.rawValue = "public.mpeg-4"), not a MIME string.
        // v42 (2026-12-23, `tools/ios_evidence/v41cold.log`, seven black tiles):
        // the FIRST content-information answer decides the rest of the session,
        // and on a cold start it was the only one the loader ever gave — at
        // `frontier=0`, so it carried the 2 GB sentinel, and AVFoundation read
        // that as the document size: one `off=0 len=2147483647` request that
        // pump() cannot complete (`delivered` reaching 2 147 483 647 is not a
        // thing that happens on a live tap). Result in v41: `loader finish` = 0,
        // 1.3–11 MB served per camera, `st=0 ranges=0 pres=0x0 pos=0.0` for the
        // whole capture. `errgrep.py` found no error at all — the item is not
        // failing, it is waiting for an end of data that v41 promised.
        //
        // The last build that put pictures on screen never made that promise
        // before it had bytes. Every v33 answer is `len=787 frontier=787`-shaped
        // and its sniff comes from real data (`loader sniff served +2B (peek,
        // cursor held at 0)`) — 68 finishes, 73 distinct bounded request lengths,
        // `pos=5.4s buffered=122.1s ps=1440x1080`.
        //
        // So: a live tap does not answer "how long are you?" while it has zero
        // bytes. The request is claimed (return true) and parked in
        // `pendingInfo`; the first `feed()` answers it through
        // `answerPendingInfo()` with a real, deliverable length and peeks its
        // sniff off the same cursor. The hold is bounded by the wire, not a
        // timer: a camera that never produces a frame gets CoreMedia's cancel
        // (`didCancel` retires the slot) and the engine's starvation watchdog
        // re-prepares — the same lifecycle any other dead-camera case already
        // has, and rule 2 still holds because a cancel is the one answer that
        // needs none.
        if servedBytes + buffer.available() == 0,
           pendingInfo == nil,
           loadingRequest.contentInformationRequest != nil,
           probeShaped(loadingRequest) {
            pendingInfo = PendingRequest(request: loadingRequest,
                                         length: loadingRequest.dataRequest?.requestedLength ?? 0,
                                         gen: generation,
                                         probe: true)
            SCLog.live.info("\(self.cameraId, privacy: .public) loader content-info HELD (frontier=0 — no byte yet, 2 GB sentinel withheld; hasDataReq=\(loadingRequest.dataRequest != nil, privacy: .public) wantLen=\(loadingRequest.dataRequest?.requestedLength ?? -1, privacy: .public) servedCursor=\(self.servedBytes, privacy: .public))")
            return
        }
        if let info = loadingRequest.contentInformationRequest {
            info.contentType = AVFileType.mp4.rawValue
            // v41 (2026-12-23) — the content-information ANSWER is what decides
            // whether a tile ever presents, and every build since v37 has been
            // black for the same reason. Diff of the cold-start capture
            // `tools/ios_evidence/v40cold.log` (v40, seven cameras, 70 s, zero
            // presentations) against the last run that put pictures on screen,
            // `tools/ios_evidence/v33syslog.log`, using `tools/ios_evidence/reqcmp.py`:
            //
            //   v33 — length = acquired frontier, renewalDate +5 s, ranges ON:
            //     `content-info filled (len=787 frontier=787 renewal=+5s range=YES)`
            //     → AVFoundation asks for bounded runs of exactly the published
            //     length (`data req off=0 len=108931`, `215617`, `255882` …), the
            //     loader delivers each one whole, `loader finish` fires 68×, and
            //     the tile plays: `behindshop pos=5.4s buffered=122.1s rate=1.00
            //     ps=1440x1080 empty=0 keepup=1`.
            //   v37/v38 — v37's flip (ranges OFF, isEntireLengthAvailableOnDemand
            //     NO), length still the frontier: one bounded run of the WHOLE
            //     frontier (`data req off=0 len=33027632`), served, finished — an
            //     EOF the live tap never really reaches — and the item died
            //     `AVFoundationErrorDomain/-11829` Cannot Open (underlying -12848).
            //   v40 — v39's 2 GB sentinel on top of v37's flip: AVFoundation asks
            //     for ONE bounded 2 GB run (`data req off=0 len=2147483647
            //     toEnd=false`) that pump() can never complete, because it only
            //     finishes a request when `delivered == length` (v22 rule). So
            //     `loader finish` = 0 on all seven cameras, the parser never sees
            //     end-of-data, the item sits `st=0 ranges=0 empty=1 pres=0x0`,
            //     CoreMedia cancels the held request (`curlh_cancelRequestOnQueue`)
            //     and the item dies `AVFoundationErrorDomain/-11819` Cannot Play
            //     Movie — 845 heartbeats, 108 MB served, nothing ever drawn.
            //
            // v41 restores the v33 answer and keeps ONE new idea: the published
            // length is capped at what the loader can hand over in a few seconds
            // (`liveLengthCapBytes`). Publishing a raw frontier is also what
            // blacked v37/v38 — a 33 MB request is technically completable but
            // takes minutes at wire speed, so it dies in the CoreMedia timeout
            // anyway. A capped length is always completable, and renewalDate lets
            // AVFoundation re-query and grow it again ~5 s later.
            //
            // The rewind v37 was afraid of — the reason it flipped these two knobs
            // — is real but narrower than the fix: `v37-black-tiles-raw.log` shows
            // the FormatReader taking EOF at a 33 MB frontier, rewinding, and
            // re-asking `off=0` (`loader re-read @0 (cursor 33027632)`), which rule
            // 4 cannot serve because the ring retains nothing behind the cursor.
            // That is a BIG-frontier symptom, not a range-support symptom: v33 ran
            // ranges ON at 787 B–256 KB frontiers all day and never re-read, and
            // the cap above keeps every request inside that same band. `LiveStream-
            // Impl.normalizeTfdt` also removes the epoch-media-time → byte-offset
            // seek that needed range access to act on in the first place. If
            // `loader re-read @0` comes back on a future run, that is the signal to
            // revisit this — not a reason to leave seven tiles black.
            publishContentInfo(info, frontier: self.servedBytes + buffer.available())
        }

        guard let dataRequest = loadingRequest.dataRequest else {
            // Pure content-information probe (no bytes to serve): nothing
            // to hold pending — finish.
            SCLog.live.info("\(self.cameraId, privacy: .public) loader content-info req (finished)")
            loadingRequest.finishLoading()
            return
        }

        let offset = Int(dataRequest.currentOffset)
        let wanted = dataRequest.requestedLength
        // v41: `pubLen` is the contentLength WE last published for this asset
        // (`-1` = never answered), so a 2 GB ask can be attributed to our own
        // sentinel rather than to a length AVFoundation cached from an earlier
        // answer — the distinction the whole v41 change rests on, and one v40's
        // line could not make. (`AVAssetResourceLoadingDataRequest` exposes only
        // currentOffset/requestedLength/requestsAllDataToEndOfResource — there is
        // no expectedContentLength to read back, unlike the content-info request,
        // which is why the flags print there instead.)
        SCLog.live.info("\(self.cameraId, privacy: .public) loader data req off=\(offset) len=\(wanted) toEnd=\(dataRequest.requestsAllDataToEndOfResource, privacy: .public) pubLen=\(self.lastPublishedLength, privacy: .public) servedCursor=\(self.servedBytes, privacy: .public)")
        // v25: probe read (the on-device sniff is off=0 len=2 toEnd=false,
        // followed 4 ms later by the real read off=0 len=2147483647
        // toEnd=true). Serve it from the buffer WITHOUT consuming, so the
        // follow-up full-range read still starts exactly at the cursor.
        // v25's first attempt consumed the 2 sniff bytes instead; the
        // full-range request then hit the re-read rule at offset 0 with
        // cursor=2 and the player starved forever.
        // v31 (2026-12-21, v30run.log, every tile, every cycle): a probe
        // that arrives BEFORE the WS bytes (the usual case — the player
        // prepares before the socket connects) falls through to the
        // pending slot below, and pump() served it CONSUMING, advancing
        // the cursor to 2. The follow-up full read at off=0 then hit the
        // re-read rule (cursor 2) and hung unanswered until CoreMedia's
        // "request timed out" (item status=2) — the blank tile. The
        // peek shortcut above only helped when bytes were already
        // buffered. So: mark the pending request as a probe and let
        // pump() peek it, never consume.
        let probe = wanted <= Self.sniffMaxBytes && offset == servedBytes
        if probe {
            let slice = buffer.peekData(wanted)
            if slice.count == wanted {
                dataRequest.respond(with: slice)
                SCLog.live.info("\(self.cameraId, privacy: .public) loader sniff served +\(slice.count)B (peek, cursor held at \(self.servedBytes, privacy: .public))")
                loadingRequest.finishLoading()
                return
            }
            // Not enough buffered yet: fall through and hold the request
            // pending as a PROBE — pump() peeks it and finishes it
            // without advancing the cursor.
        }
        if offset < servedBytes {
            // Re-read (rule 4): FragmentBuffer retains nothing behind its
            // cursor, so retention does not allow it. With the blocking
            // form there is no zero-length DataResponse to send, so the
            // answer is silence + log; the player then stalls and the
            // engine's starvation watchdog (§2.7) re-prepares.
            SCLog.live.info("\(self.cameraId, privacy: .public) loader re-read @\(offset) (cursor \(self.servedBytes, privacy: .public))")
            return
        }
        // One slot max: a second request while one is held finishes the old
        // one (the player re-asks at the new offset anyway) and takes the
        // slot (v22: finishLoading, not silent replacement — an abandoned
        // open request is a loader that never answers again).
        if let old = pending, old.request !== loadingRequest {
            if old.probe && old.delivered == 0 && pendingInfo == nil {
                // v42: an unanswered sniff must never be closed with zero bytes.
                // That is exactly what blacked v41 — behindshop's slot shows it:
                //   14:50:36.403 content-info filled len=2147483647 frontier=0
                //   14:50:36.403 data req off=0 len=2 pubLen=2147483647 cursor=0
                //   14:50:37.757 diag#1 pend=786/2147483647 serves=1
                // i.e. the follow-up 2 GB read took the slot 1.4 s later and the
                // old code finished the sniff with NOTHING delivered. No `sniff
                // served` line ever followed on 5 of 7 cameras: AVFoundation was
                // told "here are your bytes" and handed none. Content info for
                // this request is already filled, so it only needs its 2 bytes —
                // re-home it and let `answerPendingInfo()` peek them on the next
                // feed(), while the cursor is still at the offset it asked for.
                pendingInfo = PendingRequest(request: old.request,
                                             length: old.length,
                                             gen: old.gen,
                                             probe: true,
                                             infoAnswered: true)
                SCLog.live.info("\(self.cameraId, privacy: .public) loader sniff re-homed (slot taken by new request, 0B delivered — held for bytes)")
            } else {
                old.request.finishLoading()
            }
        }
        pending = PendingRequest(request: loadingRequest,
                                 length: wanted,
                                 gen: generation,
                                 probe: probe,
                                 infoAnswered: loadingRequest.contentInformationRequest != nil)
        pump()
    }

    /// Publish the content information of a live tap: a length this loader can
    /// actually deliver, byte ranges on, and a renewal window.
    ///
    /// v42 pulls it out of `handle()` because it is now answered from two places:
    /// straight away when bytes already exist, and from `answerPendingInfo()`
    /// when the request had to wait for the first fragment. Same numbers either
    /// way, so a device log cannot tell the two paths apart except by ordering.
    private func publishContentInfo(
        _ info: AVAssetResourceLoadingContentInformationRequest,
        frontier: Int
    ) {
        let deliverable = self.servedBytes + Self.liveLengthCapBytes
        let published: Int64 = frontier == 0 ? Self.liveContentLength
                                             : Int64(Swift.min(frontier, deliverable))
        info.contentLength = published
        info.renewalDate = Date().addingTimeInterval(5)
        info.isByteRangeAccessSupported = true
        self.lastPublishedLength = published
        self.lastInfoFilledMs = Self.nowMs()
        // Flags are printed as READ BACK, not as literals: v40's line hardcoded
        // `range=NO, entireLenOnDemand=NO`, which printed NO whatever the OS
        // had actually settled on. v41's read-back settled the open question —
        // `isEntireLengthAvailableOnDemand` is false on every answer, in v33
        // (picture) exactly as in v41 (black), so it is not the differentiator.
        SCLog.live.info("\(self.cameraId, privacy: .public) loader content-info filled (UTI public.mpeg-4, len=\(published, privacy: .public) frontier=\(frontier, privacy: .public) cap=\(Self.liveLengthCapBytes, privacy: .public) renewal=+5s, range=\(info.isByteRangeAccessSupported, privacy: .public) lenOnDemand=\(info.isEntireLengthAvailableOnDemand, privacy: .public) heldInfo=\(self.pendingInfo != nil, privacy: .public), serves=\(self.serveCount, privacy: .public) renewals=\(self.renewalCount, privacy: .public))")
    }

    /// v42: is this request the one AVFoundation always leads with — content
    /// information plus a sniff at the cursor (`off=0 len=2`), or content
    /// information alone? Only that shape is worth withholding: it is the
    /// request whose answer sets the length the rest of the session is read
    /// against, and answering it with no bytes in hand is what v41 got wrong.
    private func probeShaped(_ request: AVAssetResourceLoadingRequest) -> Bool {
        guard let dataRequest = request.dataRequest else { return true }
        return Int(dataRequest.currentOffset) == self.servedBytes
            && dataRequest.requestedLength <= Self.sniffMaxBytes
    }

    /// v42: answer a content-information request parked at `frontier == 0`, and
    /// serve its sniff in the same breath.
    ///
    /// Called at the TOP of `pump()`, before the data slot is allowed to consume,
    /// so the sniff is peeked while the cursor still sits at the offset the sniff
    /// asked for; answering it later would put those bytes behind the cursor and
    /// rule 4 makes them unrecoverable. `feed()` runs after every buffer write,
    /// so the hold lasts one fragment — milliseconds on a live camera.
    private func answerPendingInfo() {
        guard let held = pendingInfo else { return }
        guard held.gen == self.generation else {
            self.pendingInfo = nil
            return
        }
        let frontier = self.servedBytes + self.buffer.available()
        guard frontier > 0 else { return }   // still no byte: keep the promise unmade
        if !held.infoAnswered, let info = held.request.contentInformationRequest {
            publishContentInfo(info, frontier: frontier)
            // The length is out; only the sniff bytes are still missing (a
            // one-byte first fragment is enough to publish and not enough to
            // peek). Record that so the next pump() does not publish twice.
            self.pendingInfo?.infoAnswered = true
        }
        guard let dataRequest = held.request.dataRequest else {
            self.pendingInfo = nil
            SCLog.live.info("\(self.cameraId, privacy: .public) loader content-info req (finished, after hold)")
            held.request.finishLoading()
            return
        }
        let slice = self.buffer.peekData(held.length)
        guard slice.count == held.length else { return }   // partial sniff: stay held
        dataRequest.respond(with: slice)
        self.pendingInfo = nil
        SCLog.live.info("\(self.cameraId, privacy: .public) loader sniff served +\(slice.count)B (peek, held info, cursor held at \(self.servedBytes, privacy: .public))")
        held.request.finishLoading()
    }

    /// Called by the ENGINE after every `buffer.write` (WS queue): hop to
    /// the loader queue and push whatever the buffer now holds into the
    /// held request (rules 3 + 5).
    ///
    /// v22 fix (2026-12-19 iPad, syslog: "starvation re-prepare (backlog
    /// 14025KB)" every 3 min, loadedTimeRanges forever empty): the old
    /// code responded with ONE short slice and dropped the slot. AVPlayer
    /// asks for large chunks (hundreds of KB) while the live wire delivers
    /// a few KB per frame, so the first respond was ALWAYS short — and the
    /// half-answered request was left open forever with pending == nil, so
    /// no feed() could ever reach it. The player never buffered a byte,
    /// the wire kept filling the buffer (14 MB), and the starvation
    /// watchdog re-prepared every 3 min into the same dead state. Media3's
    /// read() contract returns short counts natively, so Android never
    /// exposed this — it is a bug in the blocking resource-loader
    /// translation, first reachable on v21 (the first build where frames
    /// actually flowed).
    ///
    /// The correct progressive-loading shape: hold the request OPEN, keep
    /// the slot across responses, respond on every feed() with whatever
    /// the buffer holds (up to the remaining requested length), and
    /// finishLoading() only when the full requested length has been
    /// delivered — AVPlayer then issues the next request at the new
    /// offset (the "re-requests at new offsets forever" loop the content-
    /// information branch above enables).
    ///
    /// Every member access below is `self.`-qualified on purpose: the
    /// closure carries an explicit [weak self] capture list, so implicit
    /// captures are rejected ("requires explicit use of 'self'").
    func feed() {
        loaderQueue.async { [weak self] in
            guard let self else { return }
            self.pump()
        }
    }

    /// Loader-queue core: push buffered bytes into the held request.
    /// Stays open on short data (rule 3: pending, not EOF); finishes only
    /// on full delivery, retirement (reset), or peer cancel (didCancel).
    private func pump() {
        // v42: a parked content-information/sniff answer goes first, ahead of the
        // data slot, or the bytes it needs end up behind the read cursor.
        answerPendingInfo()
        guard let p = self.pending else { return }
        guard p.gen == self.generation else {
            // Retired by reset(): drop the stale slot.
            self.pending = nil
            return
        }
        guard let dataRequest = p.request.dataRequest else {
            // The request finished underneath us (cancelled, or the
            // player moved on). Retire the slot.
            self.pending = nil
            return
        }
        let offset = Int(dataRequest.currentOffset)
        if offset < self.servedBytes {
            // The cursor advanced past a held request (defensive —
            // sequential delivery makes this unreachable). Retire it
            // and let the player re-ask; a zero-length respond(with:)
            // would only re-request the same offset in a loop, since
            // the blocking form has no "ended" flag to send.
            SCLog.live.info("\(self.cameraId, privacy: .public) loader pending expired @\(offset) (cursor \(self.servedBytes, privacy: .public))")
            self.pending = nil
            return
        }
        if offset > self.servedBytes {
            // Gap ahead of the cursor. Sequential live delivery makes a
            // small gap unreachable-but-harmless: wait until the wire
            // delivers past it, then skip (the skipped tail is never
            // re-requested; if the player wedges on it the starvation
            // watchdog re-prepares — same guarantee class as Media3's
            // read-once consumption).
            let gap = offset - self.servedBytes
            if gap > Self.maxSkipGapBytes {
                // v28 backstop: an ABSURD gap — AVFoundation's epoch
                // media-time → byte-offset seek (see the maxSkipGapBytes
                // note and LiveStreamImpl.normalizeTfdt). The live buffer
                // can never fill hundreds of MB; jump the cursor to the
                // requested offset and serve the live head instead of
                // burning the request down to the CoreMedia timeout.
                SCLog.live.info("\(self.cameraId, privacy: .public) loader absurd seek off=\(offset) (cursor \(self.servedBytes), gap \(gap)B) — serving live head")
                self.servedBytes = offset
            } else {
                guard self.buffer.available() > gap else { return }
                _ = self.buffer.readData(gap)
                self.servedBytes = offset
            }
        }
        let room = p.length - p.delivered
        guard room > 0 else {
            // Fully delivered but not yet finished (race with the
            // finish below): finish now.
            self.pending = nil
            p.request.finishLoading()
            return
        }
        if p.probe {
            // v31: serve the pending sniff NON-consuming and finish it
            // — the cursor stays exactly where the follow-up full read
            // will ask from. Stay pending (peek consumed nothing) until
            // the whole probe length is buffered.
            let slice = self.buffer.peekData(room)
            guard slice.count == room else { return }
            dataRequest.respond(with: slice)
            self.pending = nil
            SCLog.live.info("\(self.cameraId, privacy: .public) loader sniff served +\(slice.count)B (peek pending, cursor held at \(self.servedBytes, privacy: .public))")
            p.request.finishLoading()
            return
        }
        let n = Swift.min(room, self.buffer.available())
        guard n > 0 else { return }   // nothing new: stay open, keep the slot
        let slice = self.buffer.readData(n)
        self.servedBytes += slice.count
        dataRequest.respond(with: slice)
        var slot = p
        slot.delivered += slice.count
        self.pending = slot
        self.serveCount += 1
        if self.serveCount <= 30 || self.serveCount % 200 == 0 {
            SCLog.live.info("\(self.cameraId, privacy: .public) loader serve +\(slice.count, privacy: .public)B delivered=\(slot.delivered)/\(slot.length) cursor=\(self.servedBytes)")
        }
        if slot.delivered >= slot.length {
            // Full requested length served: complete the request. The
            // player issues the next one at the new offset.
            self.pending = nil
            SCLog.live.info("\(self.cameraId, privacy: .public) loader finish req delivered=\(slot.delivered) cursor=\(self.servedBytes)")
            slot.request.finishLoading()
        }
    }

    /// Engine reconnect path: zero the cursor, retire any pending request
    /// (rule 5). Called immediately around `buffer.reset()`.
    func reset() {
        loaderQueue.async { [weak self] in
            guard let self else { return }
            self.generation += 1
            self.servedBytes = 0
            self.pending = nil
            self.pendingInfo = nil
        }
    }
}