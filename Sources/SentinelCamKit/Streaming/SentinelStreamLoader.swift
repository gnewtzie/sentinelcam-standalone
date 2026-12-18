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

    private struct PendingRequest {
        let request: AVAssetResourceLoadingRequest
        let length: Int
        let gen: Int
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
            guard let self, let p = self.pending,
                  p.request === loadingRequest else { return }
            self.pending = nil
        }
    }

    // MARK: Loader-queue internals

    private func handle(_ loadingRequest: AVAssetResourceLoadingRequest) {
        guard let dataRequest = loadingRequest.dataRequest else {
            // Content-information probe: no bytes to serve, so nothing to
            // hold pending. Live length is unknown — claim a large one so
            // nothing derives a bogus duration from it, keep byte-range
            // access ON (the player re-requests at new offsets forever),
            // and finish.
            if let info = loadingRequest.contentInformationRequest {
                info.contentType = "application/mp4"
                info.contentLength = Int64(Int32.max)
                info.isByteRangeAccessSupported = true
            }
            loadingRequest.finishLoading()
            return
        }

        let offset = Int(dataRequest.currentOffset)
        let wanted = dataRequest.requestedLength
        if offset < servedBytes {
            // Re-read (rule 4): FragmentBuffer retains nothing behind its
            // cursor, so retention does not allow it. With the blocking
            // form there is no zero-length DataResponse to send, so the
            // answer is silence + log; the player then stalls and the
            // engine's starvation watchdog (§2.7) re-prepares.
            SCLog.live.info("\(self.cameraId, privacy: .public) loader re-read @\(offset) (cursor \(self.servedBytes, privacy: .public))")
            return
        }
        if offset > servedBytes {
            // Gap ahead of the cursor (should not happen on a sequential
            // live asset): held as pending until the buffer reaches it.
            // Answering from the buffer head here would deliver bytes at
            // the WRONG offset — rule 2's failure mode, reachable now
            // only through this branch, which is exactly why it waits.
            SCLog.live.info("\(self.cameraId, privacy: .public) loader gap @\(offset) (cursor \(self.servedBytes, privacy: .public))")
            pending = PendingRequest(request: loadingRequest, length: wanted, gen: generation)
            return
        }
        let n = Swift.min(wanted, buffer.available())
        if n > 0 {
            let slice = buffer.readData(n)
            servedBytes += slice.count
            dataRequest.respond(with: slice)
        } else {
            // Rule 3: pending, not EOF. One slot max — a second request
            // while one is held replaces it (the loader re-asks anyway;
            // the newest offset is what the player wants).
            pending = PendingRequest(request: loadingRequest, length: wanted, gen: generation)
        }
    }

    /// Called by the ENGINE after every `buffer.write` (WS queue): hop to
    /// the loader queue and, if a request is pending and the buffer now
    /// holds bytes for it, answer it (rules 3 + 5). A short answer is
    /// legal — AVPlayer re-requests the remainder at the new offset.
    ///
    /// Every member access below is `self.`-qualified on purpose: the
    /// closure carries an explicit [weak self] capture list, so implicit
    /// captures are rejected ("requires explicit use of 'self'").
    func feed() {
        loaderQueue.async { [weak self] in
            guard let self else { return }
            guard let p = self.pending else { return }
            guard p.gen == self.generation else {
                // Retired by reset(): drop the racing answer.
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
                // Gap case: the buffer head sits at servedBytes, so only
                // bytes from (offset - servedBytes) onward can answer
                // this request. Wait until the wire delivers past the
                // gap, then skip it (the skipped tail is never
                // re-requested; if the player wedges on it the starvation
                // watchdog re-prepares — same guarantee class as Media3's
                // read-once consumption).
                let skip = offset - self.servedBytes
                guard self.buffer.available() > skip else { return }
                _ = self.buffer.readData(skip)
                self.servedBytes = offset
            }
            let n = Swift.min(p.length, self.buffer.available())
            guard n > 0 else { return }
            let slice = self.buffer.readData(n)
            self.servedBytes += slice.count
            self.pending = nil
            dataRequest.respond(with: slice)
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
        }
    }
}