import CoreMedia
import CoreVideo
import Foundation
import ImageIO
import Network
import VideoToolbox

// Xcode 없이 돌릴 수 있는 자체 테스트. `build/selftest`로 실행한다.

var failures = 0
var passed = 0

func check(_ condition: @autoclosure () throws -> Bool, _ message: String,
           file: String = #file, line: Int = #line) rethrows {
    if try condition() {
        passed += 1
    } else {
        failures += 1
        print("  ✗ \(message) (\((file as NSString).lastPathComponent):\(line))")
    }
}

func test(_ name: String, _ body: () throws -> Void) {
    print("• \(name)")
    do { try body() } catch {
        failures += 1
        print("  ✗ 예외: \(error)")
    }
}

// MARK: - 프로토콜

func testProtocol() {
    test("메시지 헤더 왕복") {
        let m = Message(.input, payload: Data([1, 2, 3]))
        let encoded = m.encoded()
        check(encoded.count == 8, "길이")
        let (type, length) = try Message.parseHeader(encoded.prefix(5))
        check(type == .input && length == 3, "헤더 해석")
    }
    test("잘못된 헤더 거부") {
        var bad = Data([99, 0, 0, 0, 0])
        check((try? Message.parseHeader(bad)) == nil, "알 수 없는 타입")
        bad = Data([3, 0xFF, 0xFF, 0xFF, 0xFF])
        do { _ = try Message.parseHeader(bad); check(false, "너무 큰 payload") } catch {
            check(error as? ProtocolError == .payloadTooLarge(Int(UInt32.max)), "너무 큰 payload 오류")
        }
    }
    test("Hello/HelloAck JSON 왕복") {
        let hello = Hello(deviceName: "iPad", pin: "123456", mode: .extend, pointWidth: 1366, pointHeight: 1024, scale: 2)
        let decoded = try Message.json(.hello, hello).decodeJSON(Hello.self)
        check(decoded == hello, "Hello")
        let ack = HelloAck(accepted: false, reason: "PIN")
        try check(Message.json(.helloAck, ack).decodeJSON(HelloAck.self) == ack, "HelloAck")
    }
    test("입력 이벤트 왕복") {
        let e = InputEvent(.scroll, x: 0.25, y: 0.75, dx: -3.5, dy: 12)
        let data = e.encoded()
        check(data.count == InputEvent.encodedSize, "크기")
        try check(InputEvent(decoding: data) == e, "값")
        check((try? InputEvent(decoding: data.prefix(5))) == nil, "짧은 데이터 거부")
    }
    test("영상 프레임 왕복") {
        let f = VideoFrame(isKeyframe: true, timestampNs: 123_456_789_012,
                           parameterSets: [Data([0x67, 1, 2]), Data([0x68, 3])], data: Data(repeating: 7, count: 1000))
        try check(VideoFrame(decoding: f.encoded()) == f, "키프레임")
        let p = VideoFrame(isKeyframe: false, timestampNs: 1, data: Data([0, 0, 0, 1, 0x41]))
        try check(VideoFrame(decoding: p.encoded()) == p, "일반 프레임")
    }
    test("좌표 변환") {
        let bounds = CGRect(x: 1512, y: -200, width: 1366, height: 1024)
        let a = InputInjector.globalPoint(x: 0, y: 0, in: bounds)
        let b = InputInjector.globalPoint(x: 1, y: 1, in: bounds)
        let c = InputInjector.globalPoint(x: 2, y: -1, in: bounds)
        check(a == CGPoint(x: 1512, y: -200), "왼쪽 위")
        check(b == CGPoint(x: 1512 + 1365, y: -200 + 1023), "오른쪽 아래")
        check(c == CGPoint(x: 1512 + 1365, y: -200), "범위 밖은 잘라냄")
    }
}

// MARK: - 인코딩 → 전송 형식 → 디코딩

func makePixelBuffer(width: Int, height: Int, luma: UInt8) -> CVPixelBuffer {
    var pb: CVPixelBuffer?
    let attrs = [kCVPixelBufferIOSurfacePropertiesKey: [:]] as CFDictionary
    CVPixelBufferCreate(kCFAllocatorDefault, width, height, kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange, attrs, &pb)
    let buffer = pb!
    CVPixelBufferLockBaseAddress(buffer, [])
    for plane in 0..<CVPixelBufferGetPlaneCount(buffer) {
        let base = CVPixelBufferGetBaseAddressOfPlane(buffer, plane)!
        let size = CVPixelBufferGetBytesPerRowOfPlane(buffer, plane) * CVPixelBufferGetHeightOfPlane(buffer, plane)
        memset(base, Int32(plane == 0 ? luma : 128), size)
    }
    CVPixelBufferUnlockBaseAddress(buffer, [])
    return buffer
}

final class Decoder {
    private var session: VTDecompressionSession?
    private var format: CMFormatDescription?
    private(set) var decoded = 0
    private(set) var lastSize = CGSize.zero
    private let lock = NSLock()

    func decode(_ sample: CMSampleBuffer) throws {
        let fmt = CMSampleBufferGetFormatDescription(sample)!
        if session == nil || !(format.map { CMFormatDescriptionEqual($0, otherFormatDescription: fmt) } ?? false) {
            if let session { VTDecompressionSessionInvalidate(session) }
            var s: VTDecompressionSession?
            let status = VTDecompressionSessionCreate(allocator: nil, formatDescription: fmt, decoderSpecification: nil,
                                                      imageBufferAttributes: nil, outputCallback: nil, decompressionSessionOut: &s)
            guard status == noErr else { throw H264Error.coreMedia(status, "decoder") }
            session = s
            format = fmt
        }
        let status = VTDecompressionSessionDecodeFrame(session!, sampleBuffer: sample, flags: [], infoFlagsOut: nil) {
            [weak self] status, _, image, _, _ in
            guard let self, status == noErr, let image else { return }
            self.lock.lock()
            self.decoded += 1
            self.lastSize = CGSize(width: CVPixelBufferGetWidth(image), height: CVPixelBufferGetHeight(image))
            self.lock.unlock()
        }
        guard status == noErr else { throw H264Error.coreMedia(status, "decode") }
        VTDecompressionSessionWaitForAsynchronousFrames(session!)
    }
}

func testVideoPipeline() {
    test("H.264 인코딩 → 메시지 → 디코딩") {
        let width = 1280, height = 720
        var frames: [VideoFrame] = []
        let lock = NSLock()
        let encoder = try VideoEncoder(width: width, height: height, fps: 60, bitrate: 6_000_000) { frame in
            lock.lock(); frames.append(frame); lock.unlock()
        }
        for i in 0..<20 {
            let pb = makePixelBuffer(width: width, height: height, luma: UInt8(16 + i * 10))
            encoder.encode(pb, pts: CMTime(value: CMTimeValue(i), timescale: 60), forceKeyframe: i == 10)
        }
        // 인코더가 비동기로 내보낼 때까지 기다린다.
        let deadline = Date().addingTimeInterval(5)
        while Date() < deadline {
            lock.lock(); let n = frames.count; lock.unlock()
            if n >= 20 { break }
            Thread.sleep(forTimeInterval: 0.02)
        }
        encoder.invalidate()

        check(frames.count == 20, "프레임 20개 인코딩 (실제 \(frames.count))")
        guard let first = frames.first else { return }
        check(first.isKeyframe, "첫 프레임은 키프레임")
        check(first.parameterSets.count >= 2, "SPS/PPS 포함")
        check(frames.filter(\.isKeyframe).count >= 2, "강제 키프레임 반영")

        let builder = H264SampleBufferBuilder()
        let decoder = Decoder()
        for frame in frames {
            // 실제 전송처럼 바이트로 바꿨다가 다시 읽는다.
            let wire = frame.message.encoded()
            let (type, length) = try Message.parseHeader(wire.prefix(Message.headerSize))
            check(type == .video && length == wire.count - Message.headerSize, "전송 헤더")
            let received = try VideoFrame(decoding: wire.suffix(from: wire.startIndex + Message.headerSize))
            if let sample = try builder.makeSampleBuffer(from: received) {
                try decoder.decode(sample)
            }
        }
        check(decoder.decoded == 20, "20개 모두 디코딩 (실제 \(decoder.decoded))")
        check(decoder.lastSize == CGSize(width: width, height: height), "해상도 유지 (\(decoder.lastSize))")
        check(builder.videoSize == CGSize(width: width, height: height), "포맷에서 읽은 영상 크기")
    }

    test("키프레임 전에는 샘플을 만들지 않음") {
        let builder = H264SampleBufferBuilder()
        let p = VideoFrame(isKeyframe: false, timestampNs: 0, data: Data([0, 0, 0, 1, 0x41]))
        try check(builder.makeSampleBuffer(from: p) == nil, "nil 반환")
    }
}

// MARK: - 네트워크 연결

func testConnection() {
    test("TCP 메시지 연결 왕복") {
        let queue = DispatchQueue(label: "test.net")
        let listener = try NWListener(using: MessageConnection.parameters())
        var serverConn: MessageConnection?
        var serverReceived: [Message] = []
        var clientReceived: [Message] = []
        let done = DispatchSemaphore(value: 0)
        let ready = DispatchSemaphore(value: 0)

        let big = Data((0..<2_000_000).map { UInt8($0 & 0xFF) })
        listener.stateUpdateHandler = { if case .ready = $0 { ready.signal() } }
        listener.newConnectionHandler = { nw in
            let c = MessageConnection(connection: nw, queue: queue)
            serverConn = c
            c.onMessage = { m in
                serverReceived.append(m)
                if serverReceived.count == 3 { c.send(Message(.pong, payload: Data("ok".utf8))) }
            }
            c.start()
        }
        listener.start(queue: queue)
        check(ready.wait(timeout: .now() + 3) == .success, "리스너 준비")

        let client = MessageConnection(endpoint: .hostPort(host: "127.0.0.1", port: listener.port!), queue: queue)
        client.onStateChange = { state in
            if state == .ready {
                client.send(Message.json(.hello, Hello(deviceName: "t", pin: "1", mode: .mirror,
                                                       pointWidth: 1, pointHeight: 1, scale: 1)))
                client.send(Message(.requestKeyframe))
                client.send(Message(.video, payload: big))
            }
        }
        client.onMessage = { m in clientReceived.append(m); done.signal() }
        client.start()

        check(done.wait(timeout: .now() + 5) == .success, "응답 받음")
        queue.sync {
            check(serverReceived.map(\.type) == [.hello, .requestKeyframe, .video], "메시지 순서")
            check(serverReceived.last?.payload == big, "2MB payload 그대로 도착")
            check(clientReceived.first == Message(.pong, payload: Data("ok".utf8)), "서버 응답")
            check(client.pendingVideoFrames == 0, "전송 대기 프레임 0")
        }
        client.cancel()
        serverConn?.cancel()
        listener.cancel()
    }
}


// MARK: - 브라우저 뷰어

/// 메인 큐 작업(웹 서버 콜백)이 돌 수 있게 런루프를 돌리며 기다린다.
func waitUntil(_ timeout: TimeInterval, _ condition: () -> Bool) -> Bool {
    let deadline = Date().addingTimeInterval(timeout)
    while !condition() {
        if Date() > deadline { return false }
        RunLoop.main.run(until: Date().addingTimeInterval(0.01))
    }
    return true
}

func testWebViewer() {
    test("WebSocket 핸드셰이크 키 (RFC 6455 예시)") {
        check(WebSocket.acceptKey(for: "dGhlIHNhbXBsZSBub25jZQ==") == "s3pPLMBiTxaQ9kYGzzhZRbK+xOo=", "accept 키")
    }
    test("HTTP 요청 해석") {
        let raw = "GET /ws?x=1 HTTP/1.1\r\nHost: 192.168.0.5:52021\r\nUpgrade: websocket\r\nConnection: keep-alive, Upgrade\r\n"
            + "Sec-WebSocket-Key: abc\r\nOrigin: http://192.168.0.5:52021"
        guard let req = HTTPRequest(Data(raw.utf8)) else { return check(false, "해석 실패") }
        check(req.method == "GET" && req.path == "/ws", "요청 줄")
        check(req.isWebSocketUpgrade, "업그레이드 요청")
        check(req.isSameOrigin, "같은 출처 허용")
        var other = req
        other.headers["origin"] = "http://evil.example"
        check(!other.isSameOrigin, "다른 출처 거부")
        check(HTTPRequest(Data("hello".utf8)) == nil, "잘못된 요청 거부")
    }
    test("WebSocket 프레임 왕복 (마스크, 길이 3종)") {
        let mask: [UInt8] = [0x12, 0x34, 0x56, 0x78]
        for size in [0, 5, 125, 126, 300, 65_535, 70_000] {
            let payload = Data((0..<size).map { UInt8(truncatingIfNeeded: $0 * 31) })
            let wire = WebSocket.encodeFrame(.binary, payload: payload, mask: mask)
            guard let (frame, used) = try WebSocket.parseFrame(wire, maxPayload: 1 << 20) else {
                return check(false, "\(size)바이트 프레임 해석")
            }
            check(used == wire.count && frame.payload == payload && frame.opcode == .binary && frame.fin,
                  "\(size)바이트 프레임")
            // 덜 도착한 프레임은 nil
            if size > 0 { try check(try WebSocket.parseFrame(wire.prefix(wire.count - 1), maxPayload: 1 << 20) == nil,
                                "\(size)바이트 조각") }
        }
        // 두 프레임이 붙어 와도 하나씩 읽는다.
        var two = WebSocket.encodeFrame(.text, payload: Data("a".utf8), mask: mask)
        two.append(WebSocket.encodeFrame(.ping, payload: Data("b".utf8), mask: mask))
        let (f1, n1) = try WebSocket.parseFrame(two, maxPayload: 100)!
        let rest = two.subdata(in: (two.startIndex + n1)..<two.endIndex)
        let (f2, _) = try WebSocket.parseFrame(rest, maxPayload: 100)!
        check(f1.opcode == .text && f2.opcode == .ping && f2.payload == Data("b".utf8), "붙어 온 프레임")
    }
    test("WebSocket 잘못된 프레임 거부") {
        let unmasked = WebSocket.encodeFrame(.binary, payload: Data([1]))
        check((try? WebSocket.parseFrame(unmasked, maxPayload: 10)) == nil, "마스크 없는 클라이언트 프레임")
        let big = WebSocket.encodeFrame(.binary, payload: Data(count: 200), mask: [1, 2, 3, 4])
        check((try? WebSocket.parseFrame(big, maxPayload: 100)) == nil, "너무 큰 프레임")
        let ctl = WebSocket.encodeFrame(.ping, payload: Data(count: 126), mask: [1, 2, 3, 4])
        check((try? WebSocket.parseFrame(ctl, maxPayload: 1000)) == nil, "너무 큰 제어 프레임")
    }
    test("JPEG 프레임 왕복") {
        let f = JPEGFrame(timestampNs: 987_654_321, data: Data([0xFF, 0xD8, 1, 2, 0xFF, 0xD9]))
        try check(JPEGFrame(decoding: f.encoded()) == f, "값")
        check(f.message.type == .videoJPEG, "메시지 타입")
        let multi = JPEGFrame(timestampNs: 1, tiles: [JPEGTile(x: 0, y: 64, data: Data([1, 2])),
                                                      JPEGTile(x: 640, y: 1088, data: Data([3]))])
        try check(JPEGFrame(decoding: multi.encoded()) == multi, "조각 여러 개")
        check((try? JPEGFrame(decoding: multi.encoded().dropLast())) == nil, "잘린 프레임 거부")
    }
    test("바뀐 부분만 보내기") {
        let width = 1920, height = 1200
        let pb = makePixelBuffer(width: width, height: height, luma: 40)
        func paint(_ x: Int, _ y: Int, _ w: Int, _ h: Int, luma: UInt8) {
            CVPixelBufferLockBaseAddress(pb, [])
            let base = CVPixelBufferGetBaseAddressOfPlane(pb, 0)!.assumingMemoryBound(to: UInt8.self)
            let stride = CVPixelBufferGetBytesPerRowOfPlane(pb, 0)
            for yy in y..<(y + h) { memset(base + yy * stride + x, Int32(luma), w) }
            CVPixelBufferUnlockBaseAddress(pb, [])
        }
        let jpeg = JPEGEncoder(quality: 0.7)
        var diff = FrameDiff()
        func nextTiles() -> [JPEGTile]? {
            let rects = diff.changedRects(in: pb)
            return rects.isEmpty ? nil : jpeg.tiles(from: pb, rects: rects)
        }
        let first = nextTiles()
        check(first?.count == 1 && first?.first?.x == 0 && first?.first?.y == 0, "첫 프레임은 전체")
        check(diff.changedRatio == 1, "첫 프레임 비율 1")
        check(nextTiles() == nil, "그대로면 보내지 않음")

        // 글자 하나 정도 바뀜 → 칸 하나
        paint(650, 300, 10, 14, luma: 200)
        let small = nextTiles()
        check(small?.count == 1, "작은 변화는 조각 하나 (\(small?.count ?? 0))")
        check(diff.changedRatio < 0.01, "작은 변화 비율 (\(diff.changedRatio))")
        if let t = small?.first, let src = CGImageSourceCreateWithData(t.data as CFData, nil),
           let img = CGImageSourceCreateImageAtIndex(src, 0, nil) {
            check(t.x == 640 && t.y == 256 && img.width == 64 && img.height == 64,
                  "조각 위치·크기 (\(t.x),\(t.y) \(img.width)×\(img.height))")
            print("  · 칸 하나: \(t.data.count) B (전체 \(first?.first?.data.count ?? 0) B)")
        } else {
            check(false, "조각 JPEG 읽기")
        }

        // 멀리 떨어진 두 곳 → 조각 두 개, 오른쪽 아래 가장자리도 잘리지 않음
        paint(10, 10, 5, 5, luma: 90)
        paint(width - 4, height - 4, 4, 4, luma: 90)
        let two = nextTiles()
        check(two?.count == 2, "떨어진 두 곳은 조각 두 개 (\(two?.count ?? 0))")

        // 화면 대부분이 바뀌면 전체 한 장
        paint(0, 0, width, height * 3 / 4, luma: 120)
        let most = nextTiles()
        check(most?.count == 1 && most?.first?.x == 0 && most?.first?.y == 0, "대부분 바뀌면 전체")

        // 칸 묶기: 붙어 있는 칸은 하나로
        var dirty = [Bool](repeating: false, count: 10 * 10)
        for r in 2..<5 { for c in 3..<6 { dirty[r * 10 + c] = true } }
        dirty[9 * 10 + 9] = true
        let rects = FrameDiff.mergeTiles(dirty, cols: 10, rows: 10)
        check(rects.count == 2 && rects.contains(CGRect(x: 3, y: 2, width: 3, height: 3)), "칸 묶기 \(rects)")
    }
    test("JPEG 인코딩 → 디코딩") {
        let width = 1920, height = 1440
        let pb = makePixelBuffer(width: width, height: height, luma: 0)
        // 글자처럼 잘게 바뀌는 무늬를 그려 실제 화면과 비슷한 크기가 나오게 한다.
        CVPixelBufferLockBaseAddress(pb, [])
        let base = CVPixelBufferGetBaseAddressOfPlane(pb, 0)!.assumingMemoryBound(to: UInt8.self)
        let stride = CVPixelBufferGetBytesPerRowOfPlane(pb, 0)
        for y in 0..<height { for x in 0..<width { base[y * stride + x] = ((x / 3) ^ (y / 5)) & 1 == 0 ? 30 : 220 } }
        CVPixelBufferUnlockBaseAddress(pb, [])

        let encoder = JPEGEncoder(quality: 0.7)
        _ = encoder.jpegData(from: pb)   // 처음 한 번은 준비 시간이 들어서 뺀다.
        let start = Date()
        var data: Data?
        for _ in 0..<10 { data = encoder.jpegData(from: pb) }
        let ms = Date().timeIntervalSince(start) * 100
        guard let data, let src = CGImageSourceCreateWithData(data as CFData, nil),
              let image = CGImageSourceCreateImageAtIndex(src, 0, nil) else { return check(false, "JPEG 만들기/읽기") }
        check(data.starts(with: [0xFF, 0xD8]), "JPEG 시작 표시")
        check(image.width == width && image.height == height, "해상도 유지 (\(image.width)×\(image.height))")
        print("  · \(width)×\(height) 한 장: \(String(format: "%.1f", ms)) ms, \(data.count / 1024) KB")
    }
    test("브라우저 인코더: 움직임이 많을 때만 H.264") {
        let width = 1280, height = 720
        let dark = makePixelBuffer(width: width, height: height, luma: 20)
        let bright = makePixelBuffer(width: width, height: height, luma: 230)
        let lock = NSLock()
        var out: [Message] = []
        func messages() -> [Message] { lock.lock(); defer { lock.unlock() }; return out }
        var tuning = BrowserEncoder.Tuning()
        tuning.settleSeconds = 0.3
        let enc = BrowserEncoder(width: width, height: height, fps: 30, jpegQuality: 0.7, useVideo: true,
                                 tuning: tuning) { m in lock.lock(); out.append(m); lock.unlock() }
        guard enc.usesVideo else { return check(false, "H.264 인코더 만들기") }
        var t: CMTimeValue = 0
        func feed(_ pb: CVPixelBuffer) {
            t += 1
            enc.encode(pb, pts: CMTime(value: t, timescale: 30), forceKeyframe: false)
            Thread.sleep(forTimeInterval: 0.05)
        }

        feed(dark)
        check(messages().map(\.type) == [.videoJPEG], "첫 화면은 JPEG")
        feed(dark)
        check(messages().count == 1, "그대로면 보내지 않음")

        // 화면 전체가 계속 바뀜: 두 장은 JPEG, 세 번째부터 H.264
        for pb in [bright, dark, bright, dark, bright, dark] { feed(pb) }
        check(waitUntil(2) { messages().filter { $0.type == .video }.count >= 4 }, "영상 프레임 4장")
        check(enc.currentMode == .motion, "움직임 모드")
        let types = messages().map(\.type)
        check(Array(types.prefix(3)) == [.videoJPEG, .videoJPEG, .videoJPEG], "영상 전에는 JPEG \(types)")
        if let firstVideo = messages().first(where: { $0.type == .video }),
           let frame = try? VideoFrame(decoding: firstVideo.payload) {
            check(frame.isKeyframe && frame.parameterSets.count == 2, "첫 영상 프레임은 SPS/PPS가 있는 키프레임")
        } else {
            check(false, "영상 프레임 읽기")
        }

        // 멈추면 영상을 끝내고 화면 전체를 JPEG로 한 번 보낸다.
        let before = messages().count
        check(waitUntil(2) { enc.currentMode == .still }, "잠잠해지면 JPEG 모드로")
        Thread.sleep(forTimeInterval: 0.1)
        let after = messages()
        check(after.last?.type == .videoJPEG, "마지막은 JPEG")
        check(after.count >= before + 1, "마무리 JPEG 보냄")
        if let last = after.last, let f = try? JPEGFrame(decoding: last.payload),
           let tile = f.tiles.first, let src = CGImageSourceCreateWithData(tile.data as CFData, nil),
           let img = CGImageSourceCreateImageAtIndex(src, 0, nil) {
            check(f.tiles.count == 1 && tile.x == 0 && tile.y == 0 && img.width == width && img.height == height,
                  "마무리는 화면 전체")
        } else {
            check(false, "마무리 JPEG 읽기")
        }
        let lastVideo = after.lastIndex { $0.type == .video } ?? -1
        check(lastVideo < after.count - 1, "영상 프레임이 마무리 JPEG보다 늦게 오지 않음")
        enc.invalidate()

        // 브라우저가 영상을 못 받으면 JPEG만
        var jpegOnly: [Message] = []
        let noVideo = BrowserEncoder(width: width, height: height, fps: 30, jpegQuality: 0.7, useVideo: false) { m in
            lock.lock(); jpegOnly.append(m); lock.unlock()
        }
        for i in 0..<20 { noVideo.encode(i % 2 == 0 ? dark : bright, pts: CMTime(value: CMTimeValue(i), timescale: 60),
                                         forceKeyframe: false) }
        Thread.sleep(forTimeInterval: 1)
        lock.lock(); let all = jpegOnly; lock.unlock()
        check(!all.isEmpty && all.allSatisfy { $0.type == .videoJPEG }, "영상 없이 JPEG만")
        check(all.count < 20, "밀린 프레임은 합쳐짐 (\(all.count)장 압축)")
        noVideo.invalidate()
    }
    test("웹 서버: 페이지와 WebSocket 왕복") {
        let page = Data(("<!doctype html><title>t</title>" + String(repeating: "가", count: 50_000)).utf8)
        let server = WebServer(page: page)
        var port: UInt16 = 0
        var serverWS: WebSocketConnection?
        var received: [Message] = []
        var states: [MessageConnection.State] = []
        server.onStateChange = { if case .ready(let p) = $0 { port = p } }
        server.onWebSocket = { ws in
            serverWS = ws
            ws.onMessage = { received.append($0) }
            ws.onStateChange = { states.append($0) }
            ws.start()
        }
        try server.start(port: nil)
        check(waitUntil(3) { port != 0 }, "서버 준비")

        // 1. 페이지
        var body: Data?
        var status = 0
        URLSession.shared.dataTask(with: URL(string: "http://127.0.0.1:\(port)/")!) { data, response, _ in
            body = data
            status = (response as? HTTPURLResponse)?.statusCode ?? -1
        }.resume()
        check(waitUntil(5) { status != 0 }, "페이지 응답")
        check(status == 200 && body == page, "페이지 내용 그대로 (\(status), \(body?.count ?? 0)바이트)")

        var notFound = 0
        URLSession.shared.dataTask(with: URL(string: "http://127.0.0.1:\(port)/nope")!) { _, response, _ in
            notFound = (response as? HTTPURLResponse)?.statusCode ?? -1
        }.resume()
        check(waitUntil(5) { notFound != 0 } && notFound == 404, "없는 경로는 404")

        // 2. WebSocket (Apple의 WebSocket 클라이언트로 접속)
        let task = URLSession.shared.webSocketTask(with: URL(string: "ws://127.0.0.1:\(port)/ws")!)
        task.maximumMessageSize = 16 * 1024 * 1024   // 기본값 1MB. 브라우저에는 이런 제한이 없다.
        task.resume()
        let hello = Message.json(.hello, Hello(deviceName: "web", pin: "1", mode: .mirror, pointWidth: 1, pointHeight: 1,
                                               scale: 1, maxVideoSide: 1280, jpegQuality: 0.6))
        task.send(.data(hello.encoded())) { _ in }
        check(waitUntil(5) { received.count == 1 }, "hello 도착")
        check((try? received.first?.decodeJSON(Hello.self))??.maxVideoSide == 1280, "hello 내용")
        guard let ws = serverWS else { return check(false, "서버 쪽 연결") }

        // 서버 → 클라이언트: 2MB짜리 JPEG 프레임 (64비트 길이 프레임)
        let big = JPEGFrame(timestampNs: 42, data: Data((0..<2_000_000).map { UInt8($0 & 0xFF) }))
        var clientGot: Data?
        task.receive { result in if case .success(.data(let d)) = result { clientGot = d } }
        ws.queue.async { ws.send(big.message) }
        check(waitUntil(5) { clientGot != nil }, "큰 프레임 받음")
        check(clientGot == big.message.encoded(), "큰 프레임 내용")
        check(ws.queue.sync { ws.pendingVideoFrames } == 1, "ack 전에는 밀린 프레임 1")

        task.send(.data(Message(.frameAck).encoded())) { _ in }
        check(waitUntil(5) { received.count == 2 }, "ack 도착")
        check(ws.queue.sync { ws.pendingVideoFrames } == 0, "ack 뒤에는 밀린 프레임 0")

        // 3. 클라이언트가 닫으면 서버도 정리된다.
        task.cancel(with: .normalClosure, reason: nil)
        check(waitUntil(5) { ws.queue.sync { states.count >= 2 } }, "닫힘 감지")
        check(ws.queue.sync { states == [.ready, .closed] }, "정상 종료로 처리 (\(states))")

        // 4. 다른 출처의 페이지에서 연 WebSocket은 거부한다.
        var request = URLRequest(url: URL(string: "ws://127.0.0.1:\(port)/ws")!)
        request.setValue("http://evil.example", forHTTPHeaderField: "Origin")
        let evil = URLSession.shared.webSocketTask(with: request)
        var evilFailed = false
        evil.resume()
        evil.receive { result in if case .failure = result { evilFailed = true } }
        let before = serverWS
        check(waitUntil(5) { evilFailed }, "다른 출처 거부")
        check(serverWS === before, "거부된 연결은 서버에 넘기지 않음")
        server.stop()
    }
}

/// 640×360, 30장. 프레임마다 밝은 띠가 오른쪽으로 움직인다. 파일 형식: 프레임마다 `[길이 UInt32 BE][VideoFrame]`
func dumpH264(to path: String) -> Bool {
    let width = 640, height = 360
    var out = Data()
    let lock = NSLock()
    var frames = 0
    guard let encoder = try? VideoEncoder(width: width, height: height, fps: 30, bitrate: 2_000_000, onEncoded: { frame in
        let bytes = frame.encoded()
        lock.lock()
        out.appendBE(UInt32(bytes.count))
        out.append(bytes)
        frames += 1
        lock.unlock()
    }) else { return false }
    for i in 0..<30 {
        let pb = makePixelBuffer(width: width, height: height, luma: 40)
        CVPixelBufferLockBaseAddress(pb, [])
        let base = CVPixelBufferGetBaseAddressOfPlane(pb, 0)!.assumingMemoryBound(to: UInt8.self)
        let stride = CVPixelBufferGetBytesPerRowOfPlane(pb, 0)
        for y in 0..<height { memset(base + y * stride + i * 20, 235, 40) }
        CVPixelBufferUnlockBaseAddress(pb, [])
        encoder.encode(pb, pts: CMTime(value: CMTimeValue(i), timescale: 30), forceKeyframe: i == 0)
    }
    encoder.flush()
    encoder.invalidate()
    lock.lock(); defer { lock.unlock() }
    print("H.264 \(frames)장, \(out.count) B → \(path)")
    return frames == 30 && FileManager.default.createFile(atPath: path, contents: out)
}

// MARK: - PIN 잠금

func testPINGuard() {
    test("PIN 맞으면 통과, 틀리면 남은 횟수") {
        let g = PINGuard(maxFailures: 3)
        check(g.verify("123456", against: "123456") == .accepted, "맞는 PIN")
        check(g.verify("000000", against: "123456") == .wrong(remaining: 2), "1번 틀림")
        check(g.verify("000000", against: "123456") == .wrong(remaining: 1), "2번 틀림")
    }
    test("여러 번 틀리면 잠기고, 잠긴 동안은 맞는 PIN도 거절") {
        var t = Date(timeIntervalSince1970: 0)
        let g = PINGuard(maxFailures: 3, baseLockout: 30, maxLockout: 100, now: { t })
        for _ in 0..<2 { _ = g.verify("x", against: "123456") }
        check(g.verify("x", against: "123456") == .locked(seconds: 30), "3번째에 30초 잠김")
        check(g.verify("123456", against: "123456") == .locked(seconds: 30), "잠긴 동안 맞는 PIN도 거절")
        t += 31
        check(g.remainingLockout() == nil, "시간이 지나면 풀림")
        for _ in 0..<2 { _ = g.verify("x", against: "123456") }
        check(g.verify("x", against: "123456") == .locked(seconds: 60), "두 번째 잠금은 두 배")
        t += 61
        for _ in 0..<3 { _ = g.verify("x", against: "123456") }
        check(g.remainingLockout().map { Int($0.rounded()) } == 100, "최대 잠금 시간에서 멈춤")
        g.reset()
        check(g.verify("123456", against: "123456") == .accepted, "초기화하면 바로 사용 가능")
    }
    test("성공하면 실패 횟수 초기화") {
        let g = PINGuard(maxFailures: 3)
        _ = g.verify("x", against: "1")
        _ = g.verify("x", against: "1")
        check(g.verify("1", against: "1") == .accepted, "성공")
        check(g.verify("x", against: "1") == .wrong(remaining: 2), "다시 3번부터")
    }
    test("고정 시간 비교") {
        check(PINGuard.constantTimeEquals("123456", "123456"), "같음")
        check(!PINGuard.constantTimeEquals("123456", "123457"), "끝자리 다름")
        check(!PINGuard.constantTimeEquals("12345", "123456"), "길이 다름")
        check(!PINGuard.constantTimeEquals("", "123456"), "빈 문자열")
    }
}

@main
struct SelfTest {
    static func main() {
        // selftest --dump-h264 <파일>: 브라우저 시험(Tools/mux-test.mjs)에 쓸 H.264 프레임을 파일로 만든다.
        if let i = CommandLine.arguments.firstIndex(of: "--dump-h264"), i + 1 < CommandLine.arguments.count {
            exit(dumpH264(to: CommandLine.arguments[i + 1]) ? 0 : 1)
        }
        testProtocol()
        testPINGuard()
        testVideoPipeline()
        testConnection()
        testWebViewer()
        print(failures == 0 ? "\n✅ 통과: \(passed)개" : "\n❌ 실패: \(failures)개 / 통과: \(passed)개")
        exit(failures == 0 ? 0 : 1)
    }
}
