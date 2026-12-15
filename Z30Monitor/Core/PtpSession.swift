import Foundation

/// Single-worker transport; data and response containers may share or split reads.
/// Ported from the Java `PtpSession`. All byte-level checks are preserved: container length,
/// transaction id, opcode, event interleaving, and the "empty DATA followed by error RESPONSE" case.
public final class PtpSession {
    public protocol Transport: AnyObject {
        /// Reads up to `length` bytes into `buffer` at `offset`. Returns 0..length, or -1 on failure/timeout.
        func read(_ buffer: inout [UInt8], _ offset: Int, _ length: Int) -> Int
        func write(_ bytes: [UInt8]) throws
        func close()
    }

    public typealias Logger = (String) -> Void

    public enum Failure: Error {
        /// A PTP RESPONSE with a non-OK code. `code` is the camera's response code.
        case camera(code: UInt16)
        /// Transport / framing failures. The session has been aborted when this surfaces.
        case io(String)
    }

    public struct Reply {
        public let code: UInt16
        public let data: [UInt8]
        let parameters: [UInt8]
        public func requireOk() throws -> Reply {
            if code != Ptp.OK { throw Failure.camera(code: code) }
            return self
        }
        /// Response-phase parameters (little-endian UInt32 words) when the camera returned none in a DATA phase.
        public var responseParameters: [UInt32] {
            var out = [UInt32]()
            var i = 0
            while i + 3 < parameters.count { out.append(Ptp.u32(parameters, i)); i += 4 }
            return out
        }
    }

    public final class ReusableReply {
        public let code: UInt16
        public let buffer: [UInt8]
        public let length: Int
        init(code: UInt16, buffer: [UInt8], length: Int) { self.code = code; self.buffer = buffer; self.length = length }
        public func requireOk() throws -> ReusableReply {
            if code != Ptp.OK { throw Failure.camera(code: code) }
            return self
        }
    }

    public static func message(_ failure: Failure) -> String {
        switch failure {
        case .camera(let code): return "\(Ptp.responseMessage(code))（\(Ptp.hex(code))）"
        case .io(let text): return text
        }
    }

    public static func isCameraBusy(_ failure: Failure) -> Bool {
        if case .camera(let code) = failure, code == Ptp.BUSY || code == 0xA004 { return true }
        return false
    }

    private let transport: Transport
    private let logger: Logger
    private let active: () -> Bool
    private var nextId: UInt32 = 1
    private var opened = false
    private var closed = false
    private var reusableData = [UInt8](repeating: 0, count: 256 * 1024)

    public init(_ transport: Transport, _ logger: @escaping Logger, _ active: @escaping () -> Bool = { true }) {
        self.transport = transport
        self.logger = logger
        self.active = active
    }

    /// True when the platform already owns a PTP session for us (ImageCaptureCore's
    /// `requestOpenSession` on iOS). In that mode `open()` must NOT send OpenSession — the camera
    /// would answer SessionAlreadyOpened, and the CloseSession retry would tear down the platform's
    /// session and kill every later command. Android (raw USB) leaves this false.
    public var usesExternalSession = false

    public func open() throws -> Ptp.DeviceInfo {
        let info: Reply = try exchange(Ptp.GET_INFO, 0, nil, []).requireOk()
        if usesExternalSession {
            // Session is already open by the platform; only learn the transaction id convention.
            opened = true
            return try Ptp.DeviceInfo(info.data)
        }
        var openReply = try exchange(Ptp.OPEN, 0, nil, [1])
        if openReply.code == 0x201E {
            _ = try exchange(Ptp.CLOSE, 0, nil, []).requireOk()
            openReply = try exchange(Ptp.OPEN, 0, nil, [1])
        }
        _ = try openReply.requireOk()
        opened = true
        return try Ptp.DeviceInfo(info.data)
    }

    public func call(_ operation: UInt16, _ parameters: [UInt32] = []) throws -> Reply {
        let id = nextId; nextId &+= 1
        return try exchange(operation, id, nil, parameters)
    }

    public func call(_ operation: UInt16, _ parameters: Int...) throws -> Reply {
        try call(operation, parameters.map { UInt32(truncatingIfNeeded: $0) })
    }

    public func callReusable(_ operation: UInt16, _ parameters: [UInt32] = []) throws -> ReusableReply {
        let id = nextId; nextId &+= 1
        do { return try exchangeReusable(operation, id, parameters) }
        catch { abort(); throw error }
    }

    public func callReusable(_ operation: UInt16, _ parameters: Int...) throws -> ReusableReply {
        try callReusable(operation, parameters.map { UInt32(truncatingIfNeeded: $0) })
    }

    public func send(_ operation: UInt16, _ data: [UInt8], _ parameters: [UInt32] = []) throws -> Reply {
        let id = nextId; nextId &+= 1
        return try exchange(operation, id, data, parameters)
    }

    public func send(_ operation: UInt16, _ data: [UInt8], _ parameters: Int...) throws -> Reply {
        try send(operation, data, parameters.map { UInt32(truncatingIfNeeded: $0) })
    }

    /// Streams a full object straight to `output` without buffering it in memory.
    public func receiveObject(_ handle: UInt32, _ size: Int64, _ output: @escaping (ArraySlice<UInt8>) -> Void) throws {
        let reply: Reply
        do {
            let id = nextId; nextId &+= 1
            reply = try exchangeInternal(Ptp.GET_OBJECT, id, nil, output, size, [handle])
        } catch { abort(); throw error }
        _ = try reply.requireOk()
    }

    private func exchange(_ operation: UInt16, _ id: UInt32, _ outgoing: [UInt8]?, _ parameters: [UInt32]) throws -> Reply {
        do { return try exchangeInternal(operation, id, outgoing, nil, 0, parameters) }
        catch { abort(); throw error }
    }

    private func exchangeInternal(_ operation: UInt16, _ id: UInt32, _ outgoing: [UInt8]?,
                                  _ target: ((ArraySlice<UInt8>) -> Void)?, _ expectedBytes: Int64,
                                  _ parameters: [UInt32]) throws -> Reply {
        if closed { throw Failure.io("USB 连接已关闭") }
        if !active() { throw Failure.io("连接操作已取消") }
        if parameters.count > 5 { throw Failure.io("PTP 命令参数过多") }
        try transport.write(Ptp.container(type: 1, code: operation, transaction: id, payload: Ptp.ints(parameters)))
        if let outgoing { try transport.write(Ptp.container(type: 2, code: operation, transaction: id, payload: outgoing)) }
        var data = [UInt8]()
        var received = false
        for _ in 0..<32 {
            let h = try readExact(12)
            let size = UInt64(Ptp.u32(h, 0))
            let type = Ptp.u16(h, 4), code = Ptp.u16(h, 6), tx = Ptp.u32(h, 8)
            if target != nil && type == 2 {
                if received || tx != id || code != operation || size != UInt64(expectedBytes) + 12 {
                    throw Failure.io("相机返回的原片格式或长度异常")
                }
                try copyExact(target!, expectedBytes)
                received = true
                continue
            }
            if size < 12 || size > Ptp.maxContainer || (target != nil && size > 32) {
                throw Failure.io("PTP 数据长度异常：\(size)")
            }
            let body = try readExact(Int(size) - 12)
            if type == 4 { logger("USB 事件 \(Ptp.hex(code))"); continue }
            if tx != id {
                throw Failure.io("PTP 事务不匹配（op=\(Ptp.hex(operation)) 期望 tx=\(id) 收到 tx=\(tx) type=\(type)），需重新连接")
            }
            if type == 2 {
                if received || code != operation { throw Failure.io("PTP 数据阶段不匹配") }
                data = body; received = true
            } else if type == 3 {
                if body.count > 20 || body.count % 4 != 0 { throw Failure.io("PTP 响应格式异常") }
                if target != nil && code == Ptp.OK && !received { throw Failure.io("相机未返回原片数据") }
                if (operation != Ptp.LIVE_IMAGE && operation != Ptp.LIVE_IMAGE_EX && operation != Ptp.GET_PROP) || code != Ptp.OK {
                    logger("\(Ptp.hex(operation)) → \(Ptp.hex(code)) / \(target != nil && received ? expectedBytes : Int64(data.count)) B")
                }
                return Reply(code: code, data: data, parameters: body)
            } else {
                throw Failure.io("未知 PTP 容器类型 \(type)")
            }
        }
        throw Failure.io("PTP 响应事件过多")
    }

    private func exchangeReusable(_ operation: UInt16, _ id: UInt32, _ parameters: [UInt32]) throws -> ReusableReply {
        if closed { throw Failure.io("USB 连接已关闭") }
        if !active() { throw Failure.io("连接操作已取消") }
        if parameters.count > 5 { throw Failure.io("PTP 命令参数过多") }
        try transport.write(Ptp.container(type: 1, code: operation, transaction: id, payload: Ptp.ints(parameters)))
        var payloadLength = 0
        var received = false
        for _ in 0..<32 {
            let header = try readExact(12)
            let size = UInt64(Ptp.u32(header, 0))
            let type = Ptp.u16(header, 4), code = Ptp.u16(header, 6), tx = Ptp.u32(header, 8)
            if size < 12 || size > Ptp.maxContainer { throw Failure.io("PTP 数据长度异常：\(size)") }
            let bodySize = Int(size) - 12
            if type == 4 {
                if bodySize > 0 { _ = try readExact(bodySize) }
                logger("USB 事件 \(Ptp.hex(code))")
                continue
            }
            if tx != id {
                throw Failure.io("PTP 事务不匹配（op=\(Ptp.hex(operation)) 期望 tx=\(id) 收到 tx=\(tx) type=\(type)），需重新连接")
            }
            if type == 2 {
                if received || code != operation { throw Failure.io("PTP 数据阶段不匹配") }
                ensureReusableCapacity(bodySize)
                // Swift arrays are value types: read straight into the stored buffer, never a copy.
                let n = readInto(&reusableData, 0, bodySize)
                if n < bodySize { throw Failure.io("USB 读取失败或超时") }
                payloadLength = bodySize
                received = true
            } else if type == 3 {
                if bodySize > 20 || bodySize % 4 != 0 { throw Failure.io("PTP 响应格式异常") }
                if bodySize > 0 { _ = try readExact(bodySize) }
                if (operation != Ptp.LIVE_IMAGE && operation != Ptp.LIVE_IMAGE_EX && operation != Ptp.GET_PROP) || code != Ptp.OK {
                    logger("\(Ptp.hex(operation)) → \(Ptp.hex(code)) / \(payloadLength) B")
                }
                return ReusableReply(code: code, buffer: reusableData, length: payloadLength)
            } else {
                throw Failure.io("未知 PTP 容器类型 \(type)")
            }
        }
        throw Failure.io("PTP 响应事件过多")
    }

    private func ensureReusableCapacity(_ required: Int) {
        if reusableData.count < required {
            let grown = min(Ptp.maxContainer, max(reusableData.count * 2, required))
            reusableData = [UInt8](repeating: 0, count: grown)
        }
    }

    private func readInto(_ buffer: inout [UInt8], _ offset: Int, _ size: Int) -> Int {
        var offset = offset, empty = 0, done = 0
        while done < size {
            let n = transport.read(&buffer, offset, size - done)
            if n < 0 { return -1 }
            if n == 0 { empty += 1; if empty > 3 { return -1 }; continue }
            if n > size - done { return -1 }
            offset += n; done += n; empty = 0
        }
        return done
    }

    private func readExact(_ size: Int) throws -> [UInt8] {
        var bytes = [UInt8](repeating: 0, count: size)
        if readInto(&bytes, 0, size) != size { throw Failure.io("USB 读取失败或超时") }
        return bytes
    }

    private func copyExact(_ target: (ArraySlice<UInt8>) -> Void, _ remaining: Int64) throws {
        let chunk = 64 * 1024
        var remaining = remaining
        var buffer = [UInt8](repeating: 0, count: chunk)
        while remaining > 0 {
            if !active() { throw Failure.io("连接操作已取消") }
            let count = Int(min(remaining, Int64(chunk)))
            if readInto(&buffer, 0, count) != count { throw Failure.io("USB 读取失败或超时") }
            target(buffer[0..<count])
            remaining -= Int64(count)
        }
    }

    /// Ends this app's session; never sends a movie-stop command.
    public func close() {
        if closed { return }
        defer { closed = true; transport.close() }
        // With an external session the platform (ImageCaptureCore) owns CloseSession; sending it here
        // would race the platform's own requestCloseSession.
        if opened && !usesExternalSession { _ = try? call(Ptp.CLOSE) }
    }

    public func abort() {
        if closed { transport.close(); return }
        closed = true
        transport.close()
    }

    public var isClosed: Bool { closed }
}
