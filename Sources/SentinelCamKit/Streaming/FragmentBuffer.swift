import Foundation

// MARK: - FragmentBuffer
//
// Ring/growable byte buffer of fMP4 bytes: the WS writer fills it (engine,
// WS queue), the AVAssetResourceLoader drains it (SentinelStreamLoader,
// loader queue), and the 5 s telemetry ticker reads `available()` from
// main. Direct port of LiveStream.kt's `FragmentBuffer` (synchronized
// ring) with the architect's constants: 256 KiB initial allocation, x2
// growth, consume-prefix compaction.
//
// Consumption model (same as Android's WsDataSource): bytes are CONSUMED
// as they are delivered — `read` advances `readPos`, there is no
// read-behind retention. The loader mirrors the absolute stream offset
// with its own `servedBytes` counter (buffer.readPos == servedBytes at
// all times), so a request whose offset is behind the cursor is a
// re-read (SentinelStreamLoader rule 4).
//
// Threading: every method takes `lock` (short critical sections only);
// `available()` from main is fine (boundary_analysis §4.3).

public final class FragmentBuffer {

    /// Initial allocation (boundary_analysis §7: 256 KiB).
    private static let initialCapacity = 256 * 1024

    private let lock = NSLock()
    private var data = [UInt8]()
    private var readPos = 0
    private var writePos = 0

    /// Public no-arg init — contract requirement (interface_proposal §2
    /// checklist item 5; `UnavailableLiveStreamEngine` constructs one).
    public init() {}

    /// Wipe everything (engine reconnect: stale bytes are dropped so a
    /// re-prepare can never re-extract the dead stream's tail).
    /// Capacity is RELEASED, not kept (memory pass 2026-12-17): reset()
    /// fires on every reconnect, and `keepingCapacity: true` kept a
    /// stall-era peak allocation alive across every subsequent reconnect
    /// — per tile, x N tiles, the "memory ratchets up and stays high"
    /// signature. The next write re-reserves at least `initialCapacity`,
    /// so steady-state cost is one 256 KiB block.
    public func reset() {
        lock.lock()
        data.removeAll(keepingCapacity: false)
        readPos = 0
        writePos = 0
        lock.unlock()
    }

    /// Append bytes at the write cursor.
    ///
    /// - Empty-and-nonzero-quirk ported verbatim from Kotlin: when the
    ///   buffer is fully drained AND writePos > 0, the write REPLACES the
    ///   array (a fresh init segment starts the array at zero).
    /// - Otherwise the consumed prefix is compacted first when the array
    ///   would overflow, so a long-lived live session does not grow the
    ///   array without bound; growth is max(capacity * 2, needed).
    public func write(_ bytes: some Sequence<UInt8>) {
        lock.lock()
        if readPos == writePos && writePos > 0 {
            data = Array(bytes)
            readPos = 0
            writePos = data.count
        } else {
            let incoming = Array(bytes)
            if writePos + incoming.count > data.count {
                // Compact the consumed prefix first so a long-lived live
                // session does not grow the array without bound.
                if readPos > 0 {
                    data.removeFirst(readPos)
                    writePos -= readPos
                    readPos = 0
                    // HIGH-WATER RETURN (memory pass 2026-12-17): removeFirst
                    // shifts in place and Array capacity NEVER shrinks, so a
                    // single stall spike pinned its peak allocation on the
                    // tile for the whole session. When live bytes are under a
                    // quarter of capacity, reallocate tight and hand the rest
                    // back to the VM.
                    if data.capacity >= 4 * Swift.max(data.count, 1) {
                        data.withUnsafeBufferPointer { ptr in
                            var fresh = [UInt8]()
                            fresh.reserveCapacity(ptr.count)
                            fresh.append(contentsOf: ptr)
                            data = fresh
                        }
                    }
                }
                if writePos + incoming.count > data.count {
                    // Still overflows (nothing was consumed, or not
                    // enough): grow x2, never below the 256 KiB initial.
                    let needed = writePos + incoming.count
                    let target = max(data.count * 2, Self.initialCapacity, needed)
                    data.reserveCapacity(target)
                }
                data.append(contentsOf: incoming)
                writePos = data.count
            } else {
                data.append(contentsOf: incoming)
                writePos = data.count
            }
        }
        lock.unlock()
    }

    /// Reads at most `length` bytes into `buf` at `offset` (the Media3
    /// DataReader contract, kept for parity/tests: offset + short length
    /// are both honored; consuming as delivered).
    ///
    /// Returns the number of bytes copied.
    public func read(buf: UnsafeMutablePointer<UInt8>, offset: Int, length: Int) -> Int {
        lock.lock()
        let n = Swift.min(length, writePos - readPos)
        if n > 0 {
            data.withUnsafeBufferPointer { src in
                buf.advanced(by: offset).update(from: src.baseAddress!.advanced(by: readPos), count: n)
            }
            readPos += n
        }
        lock.unlock()
        return n
    }

    /// Convenience used by SentinelStreamLoader: consume and return at
    /// most `length` bytes from the read cursor.
    public func readData(_ length: Int) -> Data {
        lock.lock()
        let n = Swift.min(length, writePos - readPos)
        defer {
            if n > 0 { readPos += n }
            lock.unlock()
        }
        guard n > 0 else { return Data() }
        return data.withUnsafeBufferPointer { src in
            Data(bytes: src.baseAddress!.advanced(by: readPos), count: n)
        }
    }

    /// v25 (2026-12-19): NON-consuming read for the loader's sniff
    /// requests. The player probes the first bytes (off=0 len=2) and then
    /// re-requests the SAME range as part of the full-stream read
    /// (observed on-device: sniff, then 4 ms later off=0
    /// len=2147483647 toEnd=true) — so the probe must not advance the
    /// read cursor, or the follow-up read hits the re-read rule and the
    /// player starves.
    public func peekData(_ length: Int) -> Data {
        lock.lock()
        let n = Swift.min(length, writePos - readPos)
        defer { lock.unlock() }
        guard n > 0 else { return Data() }
        return data.withUnsafeBufferPointer { src in
            Data(bytes: src.baseAddress!.advanced(by: readPos), count: n)
        }
    }

    /// Unread bytes still sitting in the buffer (telemetry `backlogKB`).
    public func available() -> Int {
        lock.lock()
        defer { lock.unlock() }
        return writePos - readPos
    }
}