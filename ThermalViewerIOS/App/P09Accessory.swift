import ExternalAccessory
import Foundation

/// P09 over Apple's accessory channel (iAP2 External Accessory, protocol com.hikvision.HikThermalDevice).
///
/// Phone -> camera: 16-byte header [0x10, selector, sub, 1=GET / 2=SET, 8 x 0, u32 LE payload length], payload.
/// Camera -> phone: 10-byte header [15 24 15 24 0a, type, u32 LE length], then `length` bytes.
///   type 1: one raw frame (25,200 bytes, same 100x126 UInt16 layout as over UVC);
///   type 2: reply to a GET: the 16-byte request header echoed (bytes 12-15 = reply length), then the data.
/// A SET produces no reply; its result is read with a GET on selector 6 (status byte 0 = OK).
@MainActor
final class P09Accessory: NSObject, StreamDelegate {
    static let protocolName = "com.hikvision.HikThermalDevice"

    var onFrame: ((Data) -> Void)?
    var onConnect: ((EAAccessory) -> Void)?
    var onDisconnect: (() -> Void)?

    private(set) var accessory: EAAccessory?
    private var session: EASession?
    private var inbox = Data()
    private var outbox = Data()
    private var replyWaiter: CheckedContinuation<Data?, Never>?
    private var commandChain: Task<Void, Never>?
    private var requestID = 0
    /// (selector << 8 | sub) of the GET being waited for, and of GETs that timed out and may still be answered late.
    private var expectedReply: UInt16?
    private var lateReplies: [UInt16: Int] = [:]

    override init() {
        super.init()
        let manager = EAAccessoryManager.shared()
        manager.registerForLocalNotifications()
        let nc = NotificationCenter.default
        nc.addObserver(forName: .EAAccessoryDidConnect, object: manager, queue: .main) { _ in
            Task { @MainActor in self.connectIfPresent() }
        }
        nc.addObserver(forName: .EAAccessoryDidDisconnect, object: manager, queue: .main) { n in
            let a = n.userInfo?[EAAccessoryKey] as? EAAccessory
            Task { @MainActor in
                if a == nil || a?.connectionID == self.accessory?.connectionID { self.close() }
            }
        }
    }

    func connectIfPresent() {
        guard session == nil,
              let a = EAAccessoryManager.shared().connectedAccessories.first(where: { $0.protocolStrings.contains(Self.protocolName) }),
              let s = EASession(accessory: a, forProtocol: Self.protocolName) else { return }
        accessory = a
        session = s
        inbox = Data(); outbox = Data()
        for st in [s.inputStream, s.outputStream].compactMap({ $0 }) as [Stream] {
            st.delegate = self
            st.schedule(in: .main, forMode: .common)
            st.open()
        }
        onConnect?(a)
    }

    func close() {
        guard let s = session else { return }
        for st in [s.inputStream, s.outputStream].compactMap({ $0 }) as [Stream] {
            st.close(); st.remove(from: .main, forMode: .common); st.delegate = nil
        }
        session = nil
        accessory = nil
        replyWaiter?.resume(returning: nil); replyWaiter = nil
        expectedReply = nil; lateReplies = [:]
        onDisconnect?()
    }

    var isConnected: Bool { session != nil }

    // MARK: Commands

    /// Runs commands one after another (each GET waits for its reply).
    private func serialized<T>(_ body: @escaping @MainActor () async -> T) async -> T {
        let previous = commandChain
        let task = Task { @MainActor () -> T in
            await previous?.value
            return await body()
        }
        commandChain = Task { _ = await task.value }
        return await task.value
    }

    private func header(_ sel: UInt8, _ sub: UInt8, get: Bool, length: Int) -> Data {
        var h = Data([0x10, sel, sub, get ? 1 : 2, 0, 0, 0, 0, 0, 0, 0, 0])
        withUnsafeBytes(of: UInt32(length).littleEndian) { h.append(contentsOf: $0) }
        return h
    }

    func get(_ sel: UInt8, _ sub: UInt8, timeout: Double = 1.5) async -> Data? {
        await serialized { await self.rawGet(sel, sub, timeout: timeout) }
    }

    func set(_ sel: UInt8, _ sub: UInt8, _ payload: [UInt8]) async {
        await serialized { self.write(self.header(sel, sub, get: false, length: payload.count) + Data(payload)) }
    }

    /// SET followed by a status read; true when the camera accepted it.
    func setChecked(_ sel: UInt8, _ sub: UInt8, _ payload: [UInt8]) async -> Bool {
        await serialized {
            self.write(self.header(sel, sub, get: false, length: payload.count) + Data(payload))
            return await self.rawGet(6, 0, timeout: 1.5)?.first == 0
        }
    }

    private func rawGet(_ sel: UInt8, _ sub: UInt8, timeout: Double) async -> Data? {
        guard session != nil else { return nil }
        return await withCheckedContinuation { (c: CheckedContinuation<Data?, Never>) in
            requestID += 1
            let id = requestID
            let key = UInt16(sel) << 8 | UInt16(sub)
            replyWaiter = c
            expectedReply = key
            write(header(sel, sub, get: true, length: 0))
            DispatchQueue.main.asyncAfter(deadline: .now() + timeout) { [weak self] in
                guard let self, self.requestID == id, let w = self.replyWaiter else { return }
                self.replyWaiter = nil
                self.expectedReply = nil
                // The camera may still answer this one: remember it so the late reply is not taken
                // as the answer to the next request.
                self.lateReplies[key, default: 0] += 1
                w.resume(returning: nil)
            }
        }
    }

    /// Polls the status selector until the camera answers (it needs a moment after being plugged in).
    func waitUntilReady(timeout: Double = 10) async -> Bool {
        let end = Date().addingTimeInterval(timeout)
        while Date() < end {
            if !isConnected { return false }
            if await get(6, 0, timeout: 0.7) != nil { return true }
            try? await Task.sleep(for: .milliseconds(300))
        }
        return false
    }

    func startStream() async { await set(3, 0x14, [1]) }
    func stopStream() async { await set(3, 0x14, [0]) }

    /// Stream type: 0x16 makes the camera send its offset-table file in-band at the next stream start.
    func setStreamType(_ type: UInt8) async -> Bool {
        var p = [UInt8](repeating: 0, count: 20); p[0] = 1; p[1] = type
        return await setChecked(3, 5, p)
    }

    /// Configuration payload (call inside `serialized`): SET [01][u32 len], then SET [02][u32 seq 1][data], then status.
    private func sendPayload(_ sel: UInt8, _ sub: UInt8, _ data: [UInt8]) async -> Bool {
        let n = data.count
        write(header(sel, sub, get: false, length: 5) + Data([1, UInt8(n & 0xff), UInt8(n >> 8), 0, 0]))
        write(header(sel, sub, get: false, length: 5 + n) + Data([2, 1, 0, 0, 0] + data))
        return await rawGet(6, 0, timeout: 1.5)?.first == 0
    }

    /// Sensor register write (command 2148 = class 2 / sub 0x2D: u32 register, u32 value, 48 zero bytes).
    func setRegister(_ reg: Int, _ value: Int) async -> Bool {
        await serialized {
            var d = [UInt8](repeating: 0, count: 56)
            d[0] = UInt8(reg); d[4] = UInt8(value & 0xff); d[5] = UInt8((value >> 8) & 0xff)
            return await self.sendPayload(2, 0x2D, d)
        }
    }

    /// NUC_PARAM (command 2150 = class 2 / sub 0x2E): request u32 type, reply [01][u32 size] then [02][seq][10 x f32].
    func readNucParam(_ type: UInt8) async -> [Float]? {
        await serialized {
            guard await self.sendPayload(2, 0x2E, [type, 0, 0, 0]) else { return nil }
            guard let info = await self.rawGet(2, 0x2E, timeout: 2), info.count >= 5, info.first == 1 else { return nil }
            let b = [UInt8](info)
            let size = Int(b[1]) | Int(b[2]) << 8
            var out = Data()
            while out.count < size {
                guard let chunk = await self.rawGet(2, 0x2E, timeout: 2), chunk.count > 5, chunk.first == 2 else { return nil }
                out.append(chunk.dropFirst(5))
            }
            guard out.count >= 40 else { return nil }
            return (0..<10).map { i in
                Float(bitPattern: UInt32(out[out.startIndex + 4 * i]) | UInt32(out[out.startIndex + 4 * i + 1]) << 8
                      | UInt32(out[out.startIndex + 4 * i + 2]) << 16 | UInt32(out[out.startIndex + 4 * i + 3]) << 24)
            }
        }
    }

    /// Downloads one of the camera's files (0x0B = gain table), like the UVC path on the Mac.
    func readFile(_ type: UInt8, maxSize: Int = 1 << 20) async -> Data? {
        await serialized {
            self.write(self.header(0x1A, 1, get: false, length: 5) + Data([1, 2, 0, 0, 0]))
            var p = [UInt8](repeating: 0, count: 13); p[0] = 2; p[1] = 1; p[5] = type; p[6] = 1
            self.write(self.header(0x1A, 1, get: false, length: 13) + Data(p))
            let st = await self.rawGet(6, 0, timeout: 2)
            NSLog("ThermalViewer: readFile %02x status %@", type, st.map { $0.map { String(format: "%02x", $0) }.joined() } ?? "nil")
            guard st?.first == 0 else { return nil }
            let info = await self.rawGet(0x1A, 2, timeout: 2)
            NSLog("ThermalViewer: readFile info %@", info.map { $0.map { String(format: "%02x", $0) }.joined() } ?? "nil")
            guard let info, info.count >= 5 else { return nil }
            let size = Int(info[info.startIndex + 1]) | Int(info[info.startIndex + 2]) << 8
                | Int(info[info.startIndex + 3]) << 16 | Int(info[info.startIndex + 4]) << 24
            guard size > 0, size <= maxSize else { return nil }
            var out = Data()
            var lastSeq: UInt32?
            while out.count < size {
                guard let chunk = await self.rawGet(0x1A, 2, timeout: 2), chunk.count > 5 else {
                    NSLog("ThermalViewer: readFile chunk failed at %d/%d", out.count, size); return nil
                }
                guard Self.nextChunk(chunk, after: &lastSeq) else {
                    NSLog("ThermalViewer: readFile chunk out of sequence at %d/%d", out.count, size); return nil
                }
                out.append(chunk.dropFirst(5).prefix(size - out.count))
            }
            return out
        }
    }

    /// Thermometry calibration ("TMMODULE", command 2054 = class 3 / sub 0x0E): first GET [01][u32 size],
    /// then GETs [02][u32 seq][data].
    func readThermometry(maxSize: Int = 1 << 20) async -> Data? {
        await serialized {
            guard let info = await self.rawGet(3, 0x0E, timeout: 2), info.count >= 5 else { return nil }
            let b = [UInt8](info)
            // [01][u32 size]; anything else (e.g. a [02][seq] chunk left over from an aborted transfer) is not a header.
            guard b[0] == 1 else { NSLog("ThermalViewer: thermometry header tag %d, not 1", b[0]); return nil }
            let size = Int(b[1]) | Int(b[2]) << 8 | Int(b[3]) << 16 | Int(b[4]) << 24
            guard size > 0, size <= maxSize else { return nil }
            var out = Data()
            var lastSeq: UInt32?
            while out.count < size {
                guard let chunk = await self.rawGet(3, 0x0E, timeout: 2), chunk.count > 5,
                      chunk[chunk.startIndex] == 2, Self.nextChunk(chunk, after: &lastSeq) else {
                    NSLog("ThermalViewer: thermometry chunk failed at %d/%d", out.count, size); return nil
                }
                out.append(chunk.dropFirst(5).prefix(size - out.count))
            }
            return out
        }
    }

    /// Chunks are [tag][u32 LE seq][data]; each must follow the previous one.
    private static func nextChunk(_ c: Data, after last: inout UInt32?) -> Bool {
        let i = c.startIndex
        let seq = UInt32(c[i + 1]) | UInt32(c[i + 2]) << 8 | UInt32(c[i + 3]) << 16 | UInt32(c[i + 4]) << 24
        defer { last = seq }
        return last.map { seq == $0 &+ 1 } ?? true
    }

    // MARK: Streams

    private func write(_ d: Data) {
        outbox.append(d)
        flush()
    }

    private func flush() {
        guard let out = session?.outputStream, out.hasSpaceAvailable, !outbox.isEmpty else { return }
        let n = outbox.withUnsafeBytes { out.write($0.bindMemory(to: UInt8.self).baseAddress!, maxLength: outbox.count) }
        if n > 0 { outbox.removeFirst(n) }
    }

    nonisolated func stream(_ st: Stream, handle ev: Stream.Event) {
        MainActor.assumeIsolated {
            switch ev {
            case .hasBytesAvailable:
                guard let input = st as? InputStream else { return }
                var buf = [UInt8](repeating: 0, count: 65536)
                while input.hasBytesAvailable {
                    let n = input.read(&buf, maxLength: buf.count)
                    if n <= 0 { break }
                    inbox.append(buf, count: n)
                }
                parse()
            case .hasSpaceAvailable: flush()
            case .errorOccurred, .endEncountered: close()
            default: break
            }
        }
    }

    private func parse() {
        let magic: [UInt8] = [0x15, 0x24, 0x15, 0x24]
        while inbox.count >= 10 {
            let s = inbox.startIndex
            if !inbox.prefix(4).elementsEqual(magic) {
                // Resynchronise on the next header.
                if let r = inbox.range(of: Data(magic)) { inbox.removeSubrange(s..<r.lowerBound) }
                else { inbox.removeSubrange(s..<(inbox.endIndex - 3)) }
                continue
            }
            let type = inbox[s + 5]
            let len = Int(inbox[s + 6]) | Int(inbox[s + 7]) << 8 | Int(inbox[s + 8]) << 16 | Int(inbox[s + 9]) << 24
            guard len < 1 << 22 else { inbox.removeFirst(4); continue }
            guard inbox.count >= 10 + len else { return }
            let body = inbox.subdata(in: (s + 10)..<(s + 10 + len))
            inbox.removeSubrange(s..<(s + 10 + len))
            if inbox.isEmpty { inbox = Data() }   // reset indices
            switch type {
            case 1: onFrame?(body)
            case 2:
                let data = body.count >= 16 ? body.subdata(in: (body.startIndex + 16)..<body.endIndex) : Data()
                // The reply echoes the request header: [0x10, selector, sub, …]. Drop a late answer to a GET
                // that already timed out, unless it is also what we are waiting for now.
                if body.count >= 16, body[body.startIndex] == 0x10 {
                    let key = UInt16(body[body.startIndex + 1]) << 8 | UInt16(body[body.startIndex + 2])
                    if key != expectedReply, let n = lateReplies[key], n > 0 {
                        lateReplies[key] = n - 1
                        NSLog("ThermalViewer: dropped late reply %04x", key)
                        continue
                    }
                }
                expectedReply = nil
                replyWaiter?.resume(returning: data); replyWaiter = nil
            default: break
            }
        }
    }
}
