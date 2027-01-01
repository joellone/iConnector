import Foundation
import CoreGraphics
import CommonCrypto
import zlib
import NIOCore

enum RFBError: LocalizedError {
    case invalidProtocolVersion(String)
    case serverRejected(String)
    case unsupportedSecurityTypes([UInt8])
    case unsupportedVeNCryptSubtypes([UInt32])
    case authFailed(String)
    case passwordRequired
    case zlibFailed(Int32)
    case unsupportedEncoding(Int32)
    case protocolViolation(String)
    case disconnected

    var errorDescription: String? {
        switch self {
        case .invalidProtocolVersion(let v):
            return "不是有效的 VNC/RFB 服务（握手头：\(v)）"
        case .serverRejected(let reason):
            return "VNC 服务器拒绝连接：\(reason)"
        case .unsupportedSecurityTypes(let types):
            return "服务器要求暂不支持的 VNC 认证方式：\(types)"
        case .unsupportedVeNCryptSubtypes(let types):
            return "服务器仅允许 VeNCrypt TLS 加密认证（子类型 \(types)）；由于连接已在 SSH/Tailscale 隧道内加密，建议在 VNC 服务端允许 VncAuth 或 None。"
        case .authFailed(let reason):
            return reason.isEmpty ? "VNC 认证失败，请检查密码是否正确" : "VNC 认证失败：\(reason)"
        case .passwordRequired:
            return "该 VNC 服务需要密码认证，请填写 VNC 密码后重试"
        case .zlibFailed(let code):
            return "VNC 图像解压失败（zlib 错误码 \(code)）"
        case .unsupportedEncoding(let enc):
            return "收到未支持的 RFB 图像编码：\(enc)"
        case .protocolViolation(let msg):
            return "RFB 协议解析异常：\(msg)"
        case .disconnected:
            return "VNC 连接已断开"
        }
    }
}

/// 持久 zlib 解压器（RFC 6143 中 Zlib(6) 与 ZRLE(16) 各自维护一条跨帧的 zlib 流）
private final class RFBZlibInflater {
    private var stream = z_stream()
    private var initialized = false

    init() throws {
        let res = inflateInit_(&stream, ZLIB_VERSION, Int32(MemoryLayout<z_stream>.size))
        guard res == Z_OK else {
            throw RFBError.zlibFailed(res)
        }
        initialized = true
    }

    deinit {
        if initialized {
            inflateEnd(&stream)
        }
    }

    func decompress(_ compressed: [UInt8], expectedSize: Int = 0) throws -> [UInt8] {
        guard !compressed.isEmpty else { return [] }
        var output = [UInt8]()
        output.reserveCapacity(max(expectedSize, compressed.count * 4))
        var chunk = [UInt8](repeating: 0, count: 65536)

        let chunkCapacity = chunk.count
        return try compressed.withUnsafeBytes { rawIn in
            guard let inBase = rawIn.bindMemory(to: Bytef.self).baseAddress else { return [] }
            stream.next_in = UnsafeMutablePointer<Bytef>(mutating: inBase)
            stream.avail_in = uInt(compressed.count)

            while true {
                let status: Int32 = chunk.withUnsafeMutableBytes { rawOut in
                    guard let outBase = rawOut.bindMemory(to: Bytef.self).baseAddress else {
                        return Z_BUF_ERROR
                    }
                    stream.next_out = outBase
                    stream.avail_out = uInt(chunkCapacity)
                    return inflate(&stream, Z_SYNC_FLUSH)
                }

                let produced = chunkCapacity - Int(stream.avail_out)
                if produced > 0 {
                    output.append(contentsOf: chunk[0..<produced])
                }

                if status == Z_STREAM_END || (status == Z_OK && stream.avail_in == 0 && stream.avail_out > 0) {
                    break
                }
                if status == Z_BUF_ERROR {
                    if stream.avail_in == 0 {
                        break
                    }
                    throw RFBError.zlibFailed(status)
                }
                if status != Z_OK {
                    throw RFBError.zlibFailed(status)
                }
            }
            return output
        }
    }
}

/// 纯 Swift + SwiftNIO 的 RFB 3.8 客户端 Handler：
/// - 认证支持：None(1)、VNC Auth(2, DES-ECB)、VeNCrypt(19: None/VncAuth/Plain)
/// - 图像编码支持：CopyRect(1)、ZRLE(16)、Zlib(6)、Raw(0)、DesktopSize(-223)
/// - 像素格式：32-bit BGRX（直接零拷贝对接 CoreGraphics CGImage）
final class RFBChannelHandler: ChannelInboundHandler, @unchecked Sendable {
    typealias InboundIn = ByteBuffer
    typealias OutboundOut = ByteBuffer

    struct Callbacks: Sendable {
        let onConnected: @Sendable (_ desktopName: String, _ width: Int, _ height: Int) -> Void
        let onFrameUpdated: @Sendable (_ image: CGImage, _ width: Int, _ height: Int, _ totalBytes: Int64) -> Void
        let onRemoteClipboard: @Sendable (_ text: String) -> Void
        let onDisconnected: @Sendable (_ error: Error?) -> Void
    }

    private enum Phase {
        case version
        case securityTypesCount
        case securityTypesList(Int)
        case securityType33
        case security33FailReasonLen
        case security33FailReason(Int)
        case vncAuthChallenge
        case venCryptVersion
        case venCryptSubtypesCount
        case venCryptSubtypesList(Int)
        case venCryptSubtypeAck(UInt32)
        case securityResult
        case securityFailReasonLen
        case securityFailReason(Int)
        case serverInitHeader
        case serverInitName(width: Int, height: Int, nameLen: Int)
        case running
        case failed
    }

    private enum RunningMessageState {
        case messageType
        case fbUpdateHeader
        case fbRectHeader(remainingRects: Int)
        case fbRectRaw(x: Int, y: Int, w: Int, h: Int, remainingRects: Int)
        case fbRectCopyRect(x: Int, y: Int, w: Int, h: Int, remainingRects: Int)
        case fbRectZlibLen(x: Int, y: Int, w: Int, h: Int, isZRLE: Bool, remainingRects: Int)
        case fbRectZlibData(x: Int, y: Int, w: Int, h: Int, len: Int, isZRLE: Bool, remainingRects: Int)
        case colourMapHeader
        case colourMapEntries(Int)
        case cutTextHeader
        case cutTextData(Int)
    }

    private let password: String
    private let callbacks: Callbacks
    private var context: ChannelHandlerContext?

    private var buffer = ByteBufferAllocator().buffer(capacity: 128 * 1024)
    private var phase: Phase = .version
    private var runningState: RunningMessageState = .messageType
    private var protocolMinor: Int = 8

    private var fbWidth: Int = 0
    private var fbHeight: Int = 0
    private var framebuffer: [UInt8] = []
    private var zlibInflater: RFBZlibInflater?
    private var zrleInflater: RFBZlibInflater?
    private var totalBytesReceived: Int64 = 0
    private var notifiedDisconnect = false
    private let colorSpace = CGColorSpaceCreateDeviceRGB()

    init(password: String, callbacks: Callbacks) {
        self.password = password
        self.callbacks = callbacks
    }

    func handlerAdded(context: ChannelHandlerContext) {
        self.context = context
    }

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        var incoming = unwrapInboundIn(data)
        totalBytesReceived += Int64(incoming.readableBytes)
        buffer.writeBuffer(&incoming)
        processAvailableData(context: context)
    }

    func channelInactive(context: ChannelHandlerContext) {
        notifyDisconnectOnce(error: nil)
    }

    func errorCaught(context: ChannelHandlerContext, error: Error) {
        notifyDisconnectOnce(error: error)
        context.close(promise: nil)
    }

    // MARK: - Outbound RFB Controls (Thread-safe via Channel EventLoop)

    func sendPointerEvent(x: Int, y: Int, buttonMask: UInt8) {
        guard let ctx = context else { return }
        ctx.eventLoop.execute { [weak self] in
            guard let self, case .running = self.phase, self.fbWidth > 0, self.fbHeight > 0 else { return }
            let clampedX = UInt16(max(0, min(self.fbWidth - 1, x)))
            let clampedY = UInt16(max(0, min(self.fbHeight - 1, y)))
            var out = ctx.channel.allocator.buffer(capacity: 6)
            out.writeInteger(UInt8(5))
            out.writeInteger(buttonMask)
            out.writeInteger(clampedX, endianness: .big)
            out.writeInteger(clampedY, endianness: .big)
            ctx.writeAndFlush(self.wrapOutboundOut(out), promise: nil)
        }
    }

    func sendKeyEvent(keysym: UInt32, down: Bool) {
        guard let ctx = context else { return }
        ctx.eventLoop.execute { [weak self] in
            guard let self, case .running = self.phase else { return }
            var out = ctx.channel.allocator.buffer(capacity: 8)
            out.writeInteger(UInt8(4))
            out.writeInteger(UInt8(down ? 1 : 0))
            out.writeInteger(UInt16(0))
            out.writeInteger(keysym, endianness: .big)
            ctx.writeAndFlush(self.wrapOutboundOut(out), promise: nil)
        }
    }

    func sendClientCutText(_ text: String) {
        guard let ctx = context else { return }
        let payload = Array(text.utf8)
        ctx.eventLoop.execute { [weak self] in
            guard let self, case .running = self.phase else { return }
            var out = ctx.channel.allocator.buffer(capacity: 8 + payload.count)
            out.writeInteger(UInt8(6))
            out.writeBytes([0, 0, 0])
            out.writeInteger(UInt32(payload.count), endianness: .big)
            out.writeBytes(payload)
            ctx.writeAndFlush(self.wrapOutboundOut(out), promise: nil)
        }
    }

    func requestFullRefresh() {
        guard let ctx = context else { return }
        ctx.eventLoop.execute { [weak self] in
            guard let self, case .running = self.phase, self.fbWidth > 0, self.fbHeight > 0 else { return }
            self.writeFramebufferUpdateRequest(context: ctx, incremental: false)
        }
    }

    // MARK: - Protocol State Machine

    private func processAvailableData(context: ChannelHandlerContext) {
        do {
            while true {
                let progressed: Bool
                switch phase {
                case .running:
                    progressed = try stepRunning(context: context)
                case .failed:
                    return
                default:
                    progressed = try stepHandshake(context: context)
                }
                if !progressed { break }
            }
            if buffer.readerIndex > 65536 && buffer.readableBytes < 65536 {
                buffer.discardReadBytes()
            }
        } catch {
            phase = .failed
            notifyDisconnectOnce(error: error)
            context.close(promise: nil)
        }
    }

    private func stepHandshake(context: ChannelHandlerContext) throws -> Bool {
        switch phase {
        case .version:
            guard buffer.readableBytes >= 12,
                  let versionStr = buffer.readString(length: 12) else { return false }
            guard versionStr.hasPrefix("RFB "), versionStr.hasSuffix("\n") else {
                throw RFBError.invalidProtocolVersion(versionStr.trimmingCharacters(in: .whitespacesAndNewlines))
            }
            let minorStr = versionStr.dropFirst(8).prefix(3)
            let serverMinor = Int(minorStr) ?? 8
            if serverMinor >= 8 {
                protocolMinor = 8
                writeString("RFB 003.008\n", context: context)
                phase = .securityTypesCount
            } else if serverMinor == 7 {
                protocolMinor = 7
                writeString("RFB 003.007\n", context: context)
                phase = .securityTypesCount
            } else {
                protocolMinor = 3
                writeString("RFB 003.003\n", context: context)
                phase = .securityType33
            }
            return true

        case .securityTypesCount:
            guard let count: UInt8 = buffer.readInteger() else { return false }
            if count == 0 {
                phase = .securityFailReasonLen
            } else {
                phase = .securityTypesList(Int(count))
            }
            return true

        case .securityTypesList(let count):
            guard let types = buffer.readBytes(length: count) else { return false }
            let chosen: UInt8
            if password.isEmpty && types.contains(1) {
                chosen = 1
            } else if types.contains(2) {
                chosen = 2
            } else if types.contains(1) {
                chosen = 1
            } else if types.contains(19) {
                chosen = 19 // VeNCrypt
            } else {
                throw RFBError.unsupportedSecurityTypes(types)
            }
            writeBytes([chosen], context: context)
            switch chosen {
            case 1:
                if protocolMinor >= 8 {
                    phase = .securityResult
                } else {
                    sendClientInit(context: context)
                    phase = .serverInitHeader
                }
            case 2:
                phase = .vncAuthChallenge
            case 19:
                phase = .venCryptVersion
            default:
                throw RFBError.unsupportedSecurityTypes(types)
            }
            return true

        case .securityType33:
            guard let secType: UInt32 = buffer.readInteger(endianness: .big) else { return false }
            switch secType {
            case 0:
                phase = .security33FailReasonLen
            case 1:
                sendClientInit(context: context)
                phase = .serverInitHeader
            case 2:
                phase = .vncAuthChallenge
            default:
                throw RFBError.unsupportedSecurityTypes([UInt8(truncatingIfNeeded: secType)])
            }
            return true

        case .security33FailReasonLen:
            guard let len: UInt32 = buffer.readInteger(endianness: .big) else { return false }
            phase = .security33FailReason(Int(min(len, 4096)))
            return true

        case .security33FailReason(let len):
            guard let msg = buffer.readString(length: len) else { return false }
            throw RFBError.serverRejected(msg)

        case .venCryptVersion:
            guard buffer.readableBytes >= 2,
                  let major: UInt8 = buffer.readInteger(),
                  let minor: UInt8 = buffer.readInteger() else { return false }
            _ = (major, minor)
            // Negotiate VeNCrypt 0.2
            writeBytes([0, 2], context: context)
            phase = .venCryptSubtypesCount
            return true

        case .venCryptSubtypesCount:
            guard buffer.readableBytes >= 2,
                  let status: UInt8 = buffer.readInteger(),
                  let count: UInt8 = buffer.readInteger() else { return false }
            guard status == 0 else {
                throw RFBError.serverRejected("VeNCrypt 版本协商失败")
            }
            phase = .venCryptSubtypesList(Int(count))
            return true

        case .venCryptSubtypesList(let count):
            guard buffer.readableBytes >= count * 4 else { return false }
            var subtypes: [UInt32] = []
            for _ in 0..<count {
                if let sub: UInt32 = buffer.readInteger(endianness: .big) {
                    subtypes.append(sub)
                }
            }
            let chosen: UInt32
            if password.isEmpty && subtypes.contains(1) {
                chosen = 1
            } else if subtypes.contains(2) {
                chosen = 2
            } else if subtypes.contains(1) {
                chosen = 1
            } else {
                throw RFBError.unsupportedVeNCryptSubtypes(subtypes)
            }
            var out = context.channel.allocator.buffer(capacity: 4)
            out.writeInteger(chosen, endianness: .big)
            context.writeAndFlush(wrapOutboundOut(out), promise: nil)
            phase = .venCryptSubtypeAck(chosen)
            return true

        case .venCryptSubtypeAck(let chosen):
            guard let ack: UInt8 = buffer.readInteger() else { return false }
            guard ack == 1 else {
                throw RFBError.serverRejected("VeNCrypt 子认证方式被拒绝")
            }
            if chosen == 2 {
                phase = .vncAuthChallenge
            } else {
                phase = .securityResult
            }
            return true

        case .vncAuthChallenge:
            guard let challenge = buffer.readBytes(length: 16) else { return false }
            guard !password.isEmpty else {
                throw RFBError.passwordRequired
            }
            let response = Self.encryptVNCChallenge(challenge, password: password)
            writeBytes(response, context: context)
            phase = .securityResult
            return true

        case .securityResult:
            guard let result: UInt32 = buffer.readInteger(endianness: .big) else { return false }
            if result == 0 {
                sendClientInit(context: context)
                phase = .serverInitHeader
            } else if protocolMinor >= 8 {
                phase = .securityFailReasonLen
            } else {
                throw RFBError.authFailed("")
            }
            return true

        case .securityFailReasonLen:
            guard let len: UInt32 = buffer.readInteger(endianness: .big) else { return false }
            phase = .securityFailReason(Int(min(len, 4096)))
            return true

        case .securityFailReason(let len):
            guard let reason = buffer.readString(length: len) else { return false }
            throw RFBError.authFailed(reason)

        case .serverInitHeader:
            guard buffer.readableBytes >= 24 else { return false }
            let w = Int(buffer.readInteger(endianness: .big, as: UInt16.self) ?? 0)
            let h = Int(buffer.readInteger(endianness: .big, as: UInt16.self) ?? 0)
            buffer.moveReaderIndex(forwardBy: 16) // ServerPixelFormat (we override with SetPixelFormat)
            let nameLen = Int(min(buffer.readInteger(endianness: .big, as: UInt32.self) ?? 0, 4096))
            phase = .serverInitName(width: w, height: h, nameLen: nameLen)
            return true

        case .serverInitName(let w, let h, let nameLen):
            guard let name = buffer.readString(length: nameLen) else { return false }
            guard w > 0, h > 0, w <= 8192, h <= 8192 else {
                throw RFBError.protocolViolation("无效的桌面分辨率 \(w)x\(h)")
            }

            fbWidth = w
            fbHeight = h
            framebuffer = [UInt8](repeating: 0xFF, count: w * h * 4)
            zlibInflater = try RFBZlibInflater()
            zrleInflater = try RFBZlibInflater()

            sendSetPixelFormatAndEncodings(context: context)
            writeFramebufferUpdateRequest(context: context, incremental: false)

            phase = .running
            runningState = .messageType
            callbacks.onConnected(name.isEmpty ? "VNC Desktop" : name, w, h)
            return true

        case .running, .failed:
            return false
        }
    }

    private func stepRunning(context: ChannelHandlerContext) throws -> Bool {
        switch runningState {
        case .messageType:
            guard let msgType: UInt8 = buffer.readInteger() else { return false }
            switch msgType {
            case 0: // FramebufferUpdate
                runningState = .fbUpdateHeader
            case 1: // SetColourMapEntries
                runningState = .colourMapHeader
            case 2: // Bell
                runningState = .messageType
            case 3: // ServerCutText
                runningState = .cutTextHeader
            default:
                throw RFBError.protocolViolation("未知的服务端消息类型 \(msgType)")
            }
            return true

        case .fbUpdateHeader:
            guard buffer.readableBytes >= 3 else { return false }
            buffer.moveReaderIndex(forwardBy: 1) // padding
            let numRects = Int(buffer.readInteger(endianness: .big, as: UInt16.self) ?? 0)
            if numRects == 0 {
                runningState = .messageType
                writeFramebufferUpdateRequest(context: context, incremental: true)
            } else {
                runningState = .fbRectHeader(remainingRects: numRects)
            }
            return true

        case .fbRectHeader(let remaining):
            guard buffer.readableBytes >= 12 else { return false }
            let x = Int(buffer.readInteger(endianness: .big, as: UInt16.self) ?? 0)
            let y = Int(buffer.readInteger(endianness: .big, as: UInt16.self) ?? 0)
            let w = Int(buffer.readInteger(endianness: .big, as: UInt16.self) ?? 0)
            let h = Int(buffer.readInteger(endianness: .big, as: UInt16.self) ?? 0)
            let encoding = buffer.readInteger(endianness: .big, as: Int32.self) ?? 0

            switch encoding {
            case 0: // Raw
                runningState = .fbRectRaw(x: x, y: y, w: w, h: h, remainingRects: remaining)
            case 1: // CopyRect
                runningState = .fbRectCopyRect(x: x, y: y, w: w, h: h, remainingRects: remaining)
            case 6: // Zlib
                runningState = .fbRectZlibLen(x: x, y: y, w: w, h: h, isZRLE: false, remainingRects: remaining)
            case 16: // ZRLE
                runningState = .fbRectZlibLen(x: x, y: y, w: w, h: h, isZRLE: true, remainingRects: remaining)
            case -223: // DesktopSize pseudo-encoding
                if w > 0, h > 0, w <= 8192, h <= 8192 {
                    fbWidth = w
                    fbHeight = h
                    framebuffer = [UInt8](repeating: 0xFF, count: w * h * 4)
                }
                advanceRect(remaining: remaining, context: context, forceFullNext: true)
            default:
                throw RFBError.unsupportedEncoding(encoding)
            }
            return true

        case .fbRectRaw(let x, let y, let w, let h, let remaining):
            let byteCount = w * h * 4
            guard let pixels = buffer.readBytes(length: byteCount) else { return false }
            blitRawRect(pixels, x: x, y: y, w: w, h: h)
            advanceRect(remaining: remaining, context: context)
            return true

        case .fbRectCopyRect(let x, let y, let w, let h, let remaining):
            guard buffer.readableBytes >= 4 else { return false }
            let srcX = Int(buffer.readInteger(endianness: .big, as: UInt16.self) ?? 0)
            let srcY = Int(buffer.readInteger(endianness: .big, as: UInt16.self) ?? 0)
            copyRect(srcX: srcX, srcY: srcY, dstX: x, dstY: y, w: w, h: h)
            advanceRect(remaining: remaining, context: context)
            return true

        case .fbRectZlibLen(let x, let y, let w, let h, let isZRLE, let remaining):
            guard let len: UInt32 = buffer.readInteger(endianness: .big) else { return false }
            runningState = .fbRectZlibData(x: x, y: y, w: w, h: h, len: Int(len), isZRLE: isZRLE, remainingRects: remaining)
            return true

        case .fbRectZlibData(let x, let y, let w, let h, let len, let isZRLE, let remaining):
            guard let compressed = buffer.readBytes(length: len) else { return false }
            if isZRLE {
                let raw = try (zrleInflater?.decompress(compressed, expectedSize: w * h * 3) ?? [])
                decodeZRLERect(raw, x: x, y: y, w: w, h: h)
            } else {
                let raw = try (zlibInflater?.decompress(compressed, expectedSize: w * h * 4) ?? [])
                blitRawRect(raw, x: x, y: y, w: w, h: h)
            }
            advanceRect(remaining: remaining, context: context)
            return true

        case .colourMapHeader:
            guard buffer.readableBytes >= 5 else { return false }
            buffer.moveReaderIndex(forwardBy: 3) // pad + firstColour
            let numColours = Int(buffer.readInteger(endianness: .big, as: UInt16.self) ?? 0)
            runningState = .colourMapEntries(numColours)
            return true

        case .colourMapEntries(let numColours):
            let skipBytes = numColours * 6
            guard buffer.readableBytes >= skipBytes else { return false }
            buffer.moveReaderIndex(forwardBy: skipBytes)
            runningState = .messageType
            return true

        case .cutTextHeader:
            guard buffer.readableBytes >= 7 else { return false }
            buffer.moveReaderIndex(forwardBy: 3) // padding
            let len = Int(min(buffer.readInteger(endianness: .big, as: UInt32.self) ?? 0, 256 * 1024))
            runningState = .cutTextData(len)
            return true

        case .cutTextData(let len):
            guard let bytes = buffer.readBytes(length: len) else { return false }
            let text = String(bytes: bytes, encoding: .utf8) ?? String(bytes: bytes, encoding: .isoLatin1) ?? ""
            if !text.isEmpty {
                callbacks.onRemoteClipboard(text)
            }
            runningState = .messageType
            return true
        }
    }

    private func advanceRect(remaining: Int, context: ChannelHandlerContext, forceFullNext: Bool = false) {
        if remaining > 1 {
            runningState = .fbRectHeader(remainingRects: remaining - 1)
        } else {
            runningState = .messageType
            publishFramebufferImage()
            writeFramebufferUpdateRequest(context: context, incremental: !forceFullNext)
        }
    }

    // MARK: - Framebuffer Pixel Operations

    private func blitRawRect(_ src: [UInt8], x: Int, y: Int, w: Int, h: Int) {
        guard w > 0, h > 0, fbWidth > 0, fbHeight > 0 else { return }
        let expected = w * h * 4
        guard src.count >= expected else { return }

        let copyW = min(w, fbWidth - x)
        let copyH = min(h, fbHeight - y)
        guard copyW > 0, copyH > 0, x >= 0, y >= 0 else { return }

        let rowBytes = copyW * 4
        framebuffer.withUnsafeMutableBytes { dstRaw in
            src.withUnsafeBytes { srcRaw in
                guard let dstBase = dstRaw.baseAddress, let srcBase = srcRaw.baseAddress else { return }
                for row in 0..<copyH {
                    let dstOffset = ((y + row) * fbWidth + x) * 4
                    let srcOffset = (row * w) * 4
                    memcpy(dstBase.advanced(by: dstOffset), srcBase.advanced(by: srcOffset), rowBytes)
                }
            }
        }
    }

    private func copyRect(srcX: Int, srcY: Int, dstX: Int, dstY: Int, w: Int, h: Int) {
        guard w > 0, h > 0,
              srcX >= 0, srcY >= 0, dstX >= 0, dstY >= 0,
              srcX + w <= fbWidth, srcY + h <= fbHeight,
              dstX + w <= fbWidth, dstY + h <= fbHeight else { return }

        var temp = [UInt8](repeating: 0, count: w * h * 4)
        let rowBytes = w * 4
        framebuffer.withUnsafeBytes { srcRaw in
            temp.withUnsafeMutableBytes { tmpRaw in
                guard let s = srcRaw.baseAddress, let t = tmpRaw.baseAddress else { return }
                for row in 0..<h {
                    memcpy(t.advanced(by: row * rowBytes), s.advanced(by: ((srcY + row) * fbWidth + srcX) * 4), rowBytes)
                }
            }
        }
        blitRawRect(temp, x: dstX, y: dstY, w: w, h: h)
    }

    /// RFC 6143 §7.7.6 ZRLE 解码（64×64 tile，3-byte CPIXEL little-endian [B,G,R]）
    private func decodeZRLERect(_ data: [UInt8], x: Int, y: Int, w: Int, h: Int) {
        guard w > 0, h > 0, fbWidth > 0, fbHeight > 0 else { return }
        var pos = 0
        let count = data.count

        @inline(__always)
        func setPixel(_ px: Int, _ py: Int, _ b: UInt8, _ g: UInt8, _ r: UInt8) {
            guard px >= 0, py >= 0, px < fbWidth, py < fbHeight else { return }
            let idx = (py * fbWidth + px) * 4
            framebuffer[idx] = b
            framebuffer[idx + 1] = g
            framebuffer[idx + 2] = r
            framebuffer[idx + 3] = 0xFF
        }

        var ty = y
        while ty < y + h {
            let tileH = min(64, y + h - ty)
            var tx = x
            while tx < x + w {
                let tileW = min(64, x + w - tx)
                guard pos < count else { return }
                let subencoding = data[pos]
                pos += 1

                if subencoding == 0 {
                    // Raw tile (3 bytes per CPIXEL)
                    for row in 0..<tileH {
                        for col in 0..<tileW {
                            guard pos + 2 < count else { return }
                            setPixel(tx + col, ty + row, data[pos], data[pos + 1], data[pos + 2])
                            pos += 3
                        }
                    }
                } else if subencoding == 1 {
                    // Solid color tile
                    guard pos + 2 < count else { return }
                    let b = data[pos], g = data[pos + 1], r = data[pos + 2]
                    pos += 3
                    for row in 0..<tileH {
                        for col in 0..<tileW {
                            setPixel(tx + col, ty + row, b, g, r)
                        }
                    }
                } else if subencoding >= 2 && subencoding <= 16 {
                    // Packed palette
                    let palSize = Int(subencoding)
                    guard pos + palSize * 3 <= count else { return }
                    var palB = [UInt8](repeating: 0, count: palSize)
                    var palG = [UInt8](repeating: 0, count: palSize)
                    var palR = [UInt8](repeating: 0, count: palSize)
                    for i in 0..<palSize {
                        palB[i] = data[pos]
                        palG[i] = data[pos + 1]
                        palR[i] = data[pos + 2]
                        pos += 3
                    }

                    let bitsPerPixel: Int
                    let mask: UInt8
                    if palSize == 2 {
                        bitsPerPixel = 1; mask = 0x01
                    } else if palSize <= 4 {
                        bitsPerPixel = 2; mask = 0x03
                    } else {
                        bitsPerPixel = 4; mask = 0x0F
                    }

                    for row in 0..<tileH {
                        var currentByte: UInt8 = 0
                        var bitsRemaining = 0
                        for col in 0..<tileW {
                            if bitsRemaining == 0 {
                                guard pos < count else { return }
                                currentByte = data[pos]
                                pos += 1
                                bitsRemaining = 8
                            }
                            bitsRemaining -= bitsPerPixel
                            let idx = Int((currentByte >> bitsRemaining) & mask)
                            if idx < palSize {
                                setPixel(tx + col, ty + row, palB[idx], palG[idx], palR[idx])
                            }
                        }
                    }
                } else if subencoding == 128 {
                    // Plain RLE
                    let totalPixels = tileW * tileH
                    var filled = 0
                    while filled < totalPixels {
                        guard pos + 2 < count else { return }
                        let b = data[pos], g = data[pos + 1], r = data[pos + 2]
                        pos += 3
                        var runLen = 1
                        while pos < count {
                            let lb = data[pos]
                            pos += 1
                            runLen += Int(lb)
                            if lb < 255 { break }
                        }
                        let end = min(totalPixels, filled + runLen)
                        while filled < end {
                            setPixel(tx + (filled % tileW), ty + (filled / tileW), b, g, r)
                            filled += 1
                        }
                    }
                } else if subencoding >= 130 {
                    // Palette RLE
                    let palSize = Int(subencoding) - 128
                    guard pos + palSize * 3 <= count else { return }
                    var palB = [UInt8](repeating: 0, count: palSize)
                    var palG = [UInt8](repeating: 0, count: palSize)
                    var palR = [UInt8](repeating: 0, count: palSize)
                    for i in 0..<palSize {
                        palB[i] = data[pos]
                        palG[i] = data[pos + 1]
                        palR[i] = data[pos + 2]
                        pos += 3
                    }

                    let totalPixels = tileW * tileH
                    var filled = 0
                    while filled < totalPixels {
                        guard pos < count else { return }
                        let entry = data[pos]
                        pos += 1
                        let idx = Int(entry & 0x7F)
                        var runLen = 1
                        if (entry & 0x80) != 0 {
                            while pos < count {
                                let lb = data[pos]
                                pos += 1
                                runLen += Int(lb)
                                if lb < 255 { break }
                            }
                        }
                        let end = min(totalPixels, filled + runLen)
                        if idx < palSize {
                            let b = palB[idx], g = palG[idx], r = palR[idx]
                            while filled < end {
                                setPixel(tx + (filled % tileW), ty + (filled / tileW), b, g, r)
                                filled += 1
                            }
                        } else {
                            filled = end
                        }
                    }
                } else {
                    // Unused subencoding (17..127, 129) — bail out of rect cleanly
                    return
                }

                tx += 64
            }
            ty += 64
        }
    }

    private func publishFramebufferImage() {
        guard fbWidth > 0, fbHeight > 0, framebuffer.count == fbWidth * fbHeight * 4 else { return }
        let dataCopy = Data(framebuffer)
        guard let provider = CGDataProvider(data: dataCopy as CFData) else { return }
        let bitmapInfo = CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue)
        guard let image = CGImage(
            width: fbWidth,
            height: fbHeight,
            bitsPerComponent: 8,
            bitsPerPixel: 32,
            bytesPerRow: fbWidth * 4,
            space: colorSpace,
            bitmapInfo: bitmapInfo,
            provider: provider,
            decode: nil,
            shouldInterpolate: true,
            intent: .defaultIntent
        ) else { return }

        callbacks.onFrameUpdated(image, fbWidth, fbHeight, totalBytesReceived)
    }

    // MARK: - Outbound Handshake Messages

    private func sendClientInit(context: ChannelHandlerContext) {
        // shared = 1（允许与其它 VNC 客户端共享会话）
        writeBytes([1], context: context)
    }

    private func sendSetPixelFormatAndEncodings(context: ChannelHandlerContext) {
        // 1. SetPixelFormat: 32-bit BGRX (little-endian, R=16, G=8, B=0)
        var pf = context.channel.allocator.buffer(capacity: 20)
        pf.writeInteger(UInt8(0)) // msg type
        pf.writeBytes([0, 0, 0])  // padding
        pf.writeInteger(UInt8(32)) // bits-per-pixel
        pf.writeInteger(UInt8(24)) // depth
        pf.writeInteger(UInt8(0))  // big-endian-flag = 0 (little-endian)
        pf.writeInteger(UInt8(1))  // true-colour-flag = 1
        pf.writeInteger(UInt16(255), endianness: .big) // red-max
        pf.writeInteger(UInt16(255), endianness: .big) // green-max
        pf.writeInteger(UInt16(255), endianness: .big) // blue-max
        pf.writeInteger(UInt8(16)) // red-shift
        pf.writeInteger(UInt8(8))  // green-shift
        pf.writeInteger(UInt8(0))  // blue-shift
        pf.writeBytes([0, 0, 0])   // padding
        context.write(wrapOutboundOut(pf), promise: nil)

        // 2. SetEncodings: CopyRect(1), ZRLE(16), Zlib(6), Raw(0), DesktopSize(-223)
        let encodings: [Int32] = [1, 16, 6, 0, -223]
        var enc = context.channel.allocator.buffer(capacity: 4 + encodings.count * 4)
        enc.writeInteger(UInt8(2)) // msg type
        enc.writeInteger(UInt8(0)) // padding
        enc.writeInteger(UInt16(encodings.count), endianness: .big)
        for e in encodings {
            enc.writeInteger(e, endianness: .big)
        }
        context.writeAndFlush(wrapOutboundOut(enc), promise: nil)
    }

    private func writeFramebufferUpdateRequest(context: ChannelHandlerContext, incremental: Bool) {
        var req = context.channel.allocator.buffer(capacity: 10)
        req.writeInteger(UInt8(3)) // FramebufferUpdateRequest
        req.writeInteger(UInt8(incremental ? 1 : 0))
        req.writeInteger(UInt16(0), endianness: .big)
        req.writeInteger(UInt16(0), endianness: .big)
        req.writeInteger(UInt16(fbWidth), endianness: .big)
        req.writeInteger(UInt16(fbHeight), endianness: .big)
        context.writeAndFlush(wrapOutboundOut(req), promise: nil)
    }

    private func writeString(_ str: String, context: ChannelHandlerContext) {
        var out = context.channel.allocator.buffer(capacity: str.utf8.count)
        out.writeString(str)
        context.writeAndFlush(wrapOutboundOut(out), promise: nil)
    }

    private func writeBytes(_ bytes: [UInt8], context: ChannelHandlerContext) {
        var out = context.channel.allocator.buffer(capacity: bytes.count)
        out.writeBytes(bytes)
        context.writeAndFlush(wrapOutboundOut(out), promise: nil)
    }

    private func notifyDisconnectOnce(error: Error?) {
        guard !notifiedDisconnect else { return }
        notifiedDisconnect = true
        callbacks.onDisconnected(error)
    }

    // MARK: - VNC Auth DES-ECB (RFC 6143 §7.2.2 — bit-reversed 8-byte key)

    private static func reverseBits(_ byte: UInt8) -> UInt8 {
        var b = byte
        var r: UInt8 = 0
        for _ in 0..<8 {
            r = (r << 1) | (b & 1)
            b >>= 1
        }
        return r
    }

    private static func encryptVNCChallenge(_ challenge: [UInt8], password: String) -> [UInt8] {
        let pwdBytes = Array(password.utf8)
        var key = [UInt8](repeating: 0, count: 8)
        for i in 0..<min(8, pwdBytes.count) {
            key[i] = reverseBits(pwdBytes[i])
        }

        var out = [UInt8](repeating: 0, count: 16)
        var numBytesEncrypted: size_t = 0
        _ = CCCrypt(
            CCOperation(kCCEncrypt),
            CCAlgorithm(kCCAlgorithmDES),
            CCOptions(kCCOptionECBMode),
            key,
            kCCKeySizeDES,
            nil,
            challenge,
            16,
            &out,
            16,
            &numBytesEncrypted
        )
        return out
    }
}

/// 常用 X11 KeySym 常量及文本转换辅助
enum X11KeySym {
    static let backSpace: UInt32 = 0xFF08
    static let tab: UInt32 = 0xFF09
    static let returnKey: UInt32 = 0xFF0D
    static let escape: UInt32 = 0xFF1B
    static let home: UInt32 = 0xFF50
    static let left: UInt32 = 0xFF51
    static let up: UInt32 = 0xFF52
    static let right: UInt32 = 0xFF53
    static let down: UInt32 = 0xFF54
    static let pageUp: UInt32 = 0xFF55
    static let pageDown: UInt32 = 0xFF56
    static let end: UInt32 = 0xFF57
    static let delete: UInt32 = 0xFFFF
    static let shiftL: UInt32 = 0xFFE1
    static let controlL: UInt32 = 0xFFE3
    static let altL: UInt32 = 0xFFE9
    static let superL: UInt32 = 0xFFEB

    static func keysym(for scalar: UnicodeScalar) -> UInt32? {
        let v = scalar.value
        if v == 0x0A || v == 0x0D { return returnKey }
        if v == 0x09 { return tab }
        if v == 0x08 || v == 0x7F { return backSpace }
        if v >= 0x20 && v <= 0x7E { return v }
        if v >= 0xA0 && v <= 0xFF { return v }
        if v >= 0x100 && v <= 0x10FFFF { return 0x01000000 | v }
        return nil
    }
}
