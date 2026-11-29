import CryptoKit
import Foundation

/// Minimal RFC 6455 WebSocket frame encoder/decoder for `NWConnection` TLS streams.
public enum WebSocketOpcode: UInt8, Sendable {
    case continuation = 0x0
    case text = 0x1
    case binary = 0x2
    case close = 0x8
    case ping = 0x9
    case pong = 0xA
}

public struct WebSocketFrame: Sendable {
    public let fin: Bool
    public let opcode: WebSocketOpcode
    public let payload: Data

    public init(fin: Bool = true, opcode: WebSocketOpcode, payload: Data) {
        self.fin = fin
        self.opcode = opcode
        self.payload = payload
    }
}

public enum WebSocketFraming {
    private static let websocketGUID = "258EAFA5-E914-47DA-95CA-C5AB0DC85B11"

    public static func acceptHeaderValue(forClientKey key: String) -> String {
        let combined = Data((key.trimmingCharacters(in: .whitespacesAndNewlines) + websocketGUID).utf8)
        let digest = Data(Insecure.SHA1.hash(data: combined))
        return digest.base64EncodedString()
    }

    public static func encodeServerFrame(opcode: WebSocketOpcode, payload: Data) -> Data {
        var out = Data()
        out.append(0x80 | opcode.rawValue)

        let len = payload.count
        if len < 126 {
            out.append(UInt8(len))
        } else if len <= Int(UInt16.max) {
            out.append(126)
            out.append(UInt8((len >> 8) & 0xFF))
            out.append(UInt8(len & 0xFF))
        } else {
            out.append(127)
            let len64 = UInt64(len)
            for shift in stride(from: 56, through: 0, by: -8) {
                out.append(UInt8((len64 >> shift) & 0xFF))
            }
        }
        out.append(payload)
        return out
    }

    public static func encodeCloseFrame(code: UInt16, reason: String = "") -> Data {
        var body = Data([UInt8((code >> 8) & 0xFF), UInt8(code & 0xFF)])
        body.append(Data(reason.utf8))
        return encodeServerFrame(opcode: .close, payload: body)
    }

    /// Parses as many complete WebSocket frames as available from `buffer`, consuming parsed bytes.
    public static func parseFrames(from buffer: inout Data) throws -> [WebSocketFrame] {
        var frames: [WebSocketFrame] = []

        while buffer.count >= 2 {
            let b0 = buffer[buffer.startIndex]
            let b1 = buffer[buffer.startIndex + 1]
            let fin = (b0 & 0x80) != 0
            guard let opcode = WebSocketOpcode(rawValue: b0 & 0x0F) else {
                throw MacConnectError.protocolError(code: .invalidEnvelope, message: "Unsupported WebSocket opcode", retryable: false)
            }
            let masked = (b1 & 0x80) != 0
            var offset = 2
            var payloadLen = Int(b1 & 0x7F)

            if payloadLen == 126 {
                guard buffer.count >= offset + 2 else { break }
                payloadLen = (Int(buffer[buffer.startIndex + offset]) << 8) | Int(buffer[buffer.startIndex + offset + 1])
                offset += 2
            } else if payloadLen == 127 {
                guard buffer.count >= offset + 8 else { break }
                var val: UInt64 = 0
                for i in 0..<8 {
                    val = (val << 8) | UInt64(buffer[buffer.startIndex + offset + i])
                }
                guard val <= 1_048_576 else {
                    throw MacConnectError.protocolError(code: .invalidEnvelope, message: "WebSocket frame exceeds max size", retryable: false)
                }
                payloadLen = Int(val)
                offset += 8
            }

            let maskLen = masked ? 4 : 0
            let totalNeeded = offset + maskLen + payloadLen
            guard buffer.count >= totalNeeded else { break }

            var maskBytes: [UInt8] = []
            if masked {
                let maskStart = buffer.startIndex + offset
                maskBytes = Array(buffer[maskStart..<(maskStart + 4)])
                offset += 4
            }

            let payloadStart = buffer.startIndex + offset
            var payload = Data(buffer[payloadStart..<(payloadStart + payloadLen)])
            if masked {
                for i in 0..<payload.count {
                    payload[payload.startIndex + i] ^= maskBytes[i % 4]
                }
            }

            buffer.removeFirst(totalNeeded)
            frames.append(WebSocketFrame(fin: fin, opcode: opcode, payload: payload))
        }

        return frames
    }
}
