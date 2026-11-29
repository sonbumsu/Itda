import CryptoKit
import Foundation

/// HTTP 요청 머리 부분 해석 (브라우저 뷰어 페이지와 WebSocket 연결용 최소 구현)
struct HTTPRequest: Equatable {
    var method: String
    var path: String
    /// 헤더 이름은 소문자로 바꿔 둔다.
    var headers: [String: String]

    static let headerTerminator = Data("\r\n\r\n".utf8)

    /// `\r\n\r\n`까지의 바이트를 해석한다.
    init?(_ data: Data) {
        guard let text = String(data: data, encoding: .utf8) else { return nil }
        var lines = text.components(separatedBy: "\r\n")
        let parts = lines.removeFirst().split(separator: " ")
        guard parts.count == 3, parts[2].hasPrefix("HTTP/1.") else { return nil }
        method = String(parts[0])
        // 쿼리 문자열은 버린다.
        path = String(parts[1].split(separator: "?", maxSplits: 1, omittingEmptySubsequences: false).first ?? "")
        var headers: [String: String] = [:]
        for line in lines where !line.isEmpty {
            guard let colon = line.firstIndex(of: ":") else { return nil }
            let name = line[..<colon].trimmingCharacters(in: .whitespaces).lowercased()
            let value = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
            headers[name] = value
        }
        self.headers = headers
    }

    var isWebSocketUpgrade: Bool {
        method == "GET"
            && headers["upgrade"]?.lowercased() == "websocket"
            && headers["connection"]?.lowercased().contains("upgrade") == true
            && headers["sec-websocket-key"] != nil
    }

    /// 다른 사이트의 페이지가 맥에 몰래 WebSocket을 여는 것을 막는다. Origin이 없으면(브라우저가 아니면) 허용한다.
    var isSameOrigin: Bool {
        guard let origin = headers["origin"] else { return true }
        guard let host = headers["host"] else { return false }
        return origin.lowercased() == "http://\(host.lowercased())"
    }
}

/// RFC 6455 WebSocket 프레임 인코딩/디코딩
enum WebSocket {
    static let guid = "258EAFA5-E914-47DA-95CA-C5AB0DC85B11"

    enum Opcode: UInt8 {
        case continuation = 0x0
        case text = 0x1
        case binary = 0x2
        case close = 0x8
        case ping = 0x9
        case pong = 0xA

        var isControl: Bool { rawValue & 0x8 != 0 }
    }

    struct Frame: Equatable {
        var fin: Bool
        var opcode: Opcode
        var payload: Data
    }

    enum FrameError: Error, Equatable {
        case unknownOpcode(UInt8)
        case tooLarge(UInt64)
        case unmasked       // 브라우저 → 서버 프레임은 반드시 마스크되어 있어야 한다
        case badControl     // 제어 프레임은 나눠 보낼 수 없고 125바이트 이하여야 한다
    }

    static func acceptKey(for key: String) -> String {
        Data(Insecure.SHA1.hash(data: Data((key + guid).utf8))).base64EncodedString()
    }

    static func handshakeResponse(for key: String) -> Data {
        Data(("HTTP/1.1 101 Switching Protocols\r\n"
            + "Upgrade: websocket\r\n"
            + "Connection: Upgrade\r\n"
            + "Sec-WebSocket-Accept: \(acceptKey(for: key))\r\n\r\n").utf8)
    }

    /// 프레임 하나를 만든다. 서버가 보낼 때는 마스크하지 않는다. (`mask`는 테스트에서 클라이언트 흉내용)
    static func encodeFrame(_ opcode: Opcode, payload: Data, fin: Bool = true, mask: [UInt8]? = nil) -> Data {
        var d = Data(capacity: payload.count + 14)
        d.append((fin ? 0x80 : 0) | opcode.rawValue)
        let maskBit: UInt8 = mask == nil ? 0 : 0x80
        switch payload.count {
        case 0..<126:
            d.append(maskBit | UInt8(payload.count))
        case 126...0xFFFF:
            d.append(maskBit | 126)
            d.appendBE(UInt16(payload.count))
        default:
            d.append(maskBit | 127)
            d.appendBE(UInt64(payload.count))
        }
        if let mask {
            d.append(contentsOf: mask)
            d.append(Data(payload.enumerated().map { $0.element ^ mask[$0.offset & 3] }))
        } else {
            d.append(payload)
        }
        return d
    }

    /// `buffer` 앞에서 프레임 하나를 읽는다.
    /// - Returns: (프레임, 사용한 바이트 수). 아직 프레임이 다 도착하지 않았으면 nil
    static func parseFrame(_ buffer: Data, maxPayload: Int, requireMask: Bool = true) throws -> (Frame, Int)? {
        let base = buffer.startIndex
        guard buffer.count >= 2 else { return nil }
        let b0 = buffer[base], b1 = buffer[base + 1]
        guard let opcode = Opcode(rawValue: b0 & 0x0F) else { throw FrameError.unknownOpcode(b0 & 0x0F) }
        let fin = b0 & 0x80 != 0
        let masked = b1 & 0x80 != 0
        if requireMask && !masked { throw FrameError.unmasked }

        var offset = 2
        var length = UInt64(b1 & 0x7F)
        if length == 126 {
            guard buffer.count >= offset + 2 else { return nil }
            length = UInt64(buffer[base + 2]) << 8 | UInt64(buffer[base + 3])
            offset += 2
        } else if length == 127 {
            guard buffer.count >= offset + 8 else { return nil }
            length = (0..<8).reduce(UInt64(0)) { $0 << 8 | UInt64(buffer[base + 2 + $1]) }
            offset += 8
        }
        if opcode.isControl && (!fin || length > 125) { throw FrameError.badControl }
        guard length <= UInt64(maxPayload) else { throw FrameError.tooLarge(length) }

        var mask: [UInt8] = []
        if masked {
            guard buffer.count >= offset + 4 else { return nil }
            mask = Array(buffer[(base + offset)..<(base + offset + 4)])
            offset += 4
        }
        let count = Int(length)
        guard buffer.count >= offset + count else { return nil }
        var payload = buffer.subdata(in: (base + offset)..<(base + offset + count))
        if masked {
            payload.withUnsafeMutableBytes { raw in
                for i in 0..<raw.count { raw[i] ^= mask[i & 3] }
            }
        }
        return (Frame(fin: fin, opcode: opcode, payload: payload), offset + count)
    }
}
