import Foundation
import Network

/// 브라우저 뷰어용 작은 HTTP 서버.
/// - `GET /`   : 뷰어 페이지
/// - `GET /ws` : WebSocket으로 올리고 `onWebSocket`에 넘긴다.
final class WebServer: @unchecked Sendable {
    enum State: Equatable {
        case ready(UInt16)
        case failed(String)
    }

    private let page: Data
    private let listenerQueue = DispatchQueue(label: "itda.web.listener")
    private var listener: NWListener?

    /// 메인 스레드에서 호출된다.
    var onStateChange: ((State) -> Void)?
    /// 메인 스레드에서 호출된다. 받은 쪽이 연결을 맡아 `start()`를 불러야 한다.
    var onWebSocket: ((WebSocketConnection) -> Void)?

    private static let maxRequestSize = 16 * 1024

    init(page: Data) {
        self.page = page
    }

    /// - Parameter port: nil이면 아무 포트나 쓴다.
    func start(port: UInt16?) throws {
        let tcp = NWProtocolTCP.Options()
        tcp.noDelay = true
        tcp.enableKeepalive = true
        tcp.keepaliveIdle = 5
        let params = NWParameters(tls: nil, tcp: tcp)
        params.serviceClass = .interactiveVideo
        params.allowLocalEndpointReuse = true

        let listener: NWListener
        if let port {
            listener = try NWListener(using: params, on: NWEndpoint.Port(rawValue: port)!)
        } else {
            listener = try NWListener(using: params)
        }
        listener.stateUpdateHandler = { [weak self, weak listener] state in
            let mapped: State?
            switch state {
            case .ready: mapped = .ready(listener?.port?.rawValue ?? 0)
            case .failed(let error): mapped = .failed(error.localizedDescription)
            default: mapped = nil
            }
            guard let mapped else { return }
            DispatchQueue.main.async { self?.onStateChange?(mapped) }
        }
        listener.newConnectionHandler = { [weak self] connection in
            self?.handle(connection)
        }
        listener.start(queue: listenerQueue)
        self.listener = listener
    }

    func stop() {
        listener?.cancel()
        listener = nil
    }

    // MARK: - 연결 처리

    private func handle(_ connection: NWConnection) {
        let queue = DispatchQueue(label: "itda.web.conn", qos: .userInteractive)
        connection.stateUpdateHandler = { state in
            switch state {
            case .failed, .waiting: connection.cancel()
            default: break
            }
        }
        connection.start(queue: queue)
        // 요청을 보내지 않고 붙잡고만 있는 연결은 끊는다.
        let timeout = DispatchWorkItem { connection.cancel() }
        queue.asyncAfter(deadline: .now() + 10, execute: timeout)
        readRequest(connection, queue: queue, buffer: Data(), timeout: timeout)
    }

    private func readRequest(_ connection: NWConnection, queue: DispatchQueue, buffer: Data, timeout: DispatchWorkItem) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: Self.maxRequestSize) {
            [weak self] data, _, isComplete, error in
            guard let self else { return connection.cancel() }
            var buffer = buffer
            if let data { buffer.append(data) }

            if let end = buffer.range(of: HTTPRequest.headerTerminator) {
                timeout.cancel()
                let head = buffer.subdata(in: buffer.startIndex..<end.lowerBound)
                let rest = buffer.subdata(in: end.upperBound..<buffer.endIndex)
                guard let request = HTTPRequest(head) else {
                    return self.respond(connection, status: "400 Bad Request", body: Data("잘못된 요청".utf8))
                }
                self.route(request, connection: connection, queue: queue, leftover: rest)
            } else if error != nil || isComplete {
                connection.cancel()
            } else if buffer.count > Self.maxRequestSize {
                self.respond(connection, status: "431 Request Header Fields Too Large", body: Data())
            } else {
                self.readRequest(connection, queue: queue, buffer: buffer, timeout: timeout)
            }
        }
    }

    private func route(_ request: HTTPRequest, connection: NWConnection, queue: DispatchQueue, leftover: Data) {
        switch request.path {
        case "/", "/index.html":
            guard request.method == "GET" || request.method == "HEAD" else {
                return respond(connection, status: "405 Method Not Allowed", body: Data())
            }
            respond(connection, status: "200 OK", contentType: "text/html; charset=utf-8",
                    body: page, headOnly: request.method == "HEAD")
        case "/ws":
            guard request.isWebSocketUpgrade, let key = request.headers["sec-websocket-key"] else {
                return respond(connection, status: "400 Bad Request", body: Data("WebSocket 요청이 아니에요.".utf8))
            }
            guard request.isSameOrigin else {
                return respond(connection, status: "403 Forbidden", body: Data())
            }
            connection.send(content: WebSocket.handshakeResponse(for: key), completion: .contentProcessed { error in
                if error != nil { connection.cancel() }
            })
            let ws = WebSocketConnection(connection: connection, queue: queue, initialData: leftover)
            DispatchQueue.main.async { [weak self] in
                if let handler = self?.onWebSocket {
                    handler(ws)
                } else {
                    ws.start()
                    ws.cancel()
                }
            }
        default:
            respond(connection, status: "404 Not Found", body: Data("없는 페이지예요.".utf8))
        }
    }

    private func respond(_ connection: NWConnection, status: String, contentType: String = "text/plain; charset=utf-8",
                         body: Data, headOnly: Bool = false) {
        var response = Data(("HTTP/1.1 \(status)\r\n"
            + "Content-Type: \(contentType)\r\n"
            + "Content-Length: \(body.count)\r\n"
            + "Cache-Control: no-store\r\n"
            + "Connection: close\r\n\r\n").utf8)
        if !headOnly { response.append(body) }
        // 다 보낸 뒤 FIN을 보내고, 브라우저가 받을 시간을 준 다음 정리한다.
        connection.send(content: response, contentContext: .finalMessage, isComplete: true,
                        completion: .contentProcessed { _ in
            connection.cancel()
        })
    }
}

/// WebSocket 위에서 `Message`를 주고받는 연결. WebSocket 바이너리 메시지 하나가 `Message.encoded()` 하나다.
///
/// 브라우저는 영상 프레임(JPEG, H.264)을 처리할 때마다 `frameAck`를 보낸다. 이 수로 밀린 프레임을 센다.
final class WebSocketConnection: ViewerTransport, @unchecked Sendable {
    let queue: DispatchQueue
    let codec = VideoCodec.jpeg
    /// ack를 기다리는 프레임이 이만큼이면 새 프레임을 버린다.
    let maxPendingVideoFrames = 3
    var onMessage: ((Message) -> Void)?
    var onStateChange: ((MessageConnection.State) -> Void)?
    private(set) var pendingVideoFrames = 0

    private let connection: NWConnection
    private var buffer: Data
    private var fragments: Data?
    private var finished = false
    private var closing = false

    /// 브라우저에서 오는 메시지는 hello, 입력, 핑 정도라 작다.
    private static let maxIncomingPayload = 1024 * 1024

    init(connection: NWConnection, queue: DispatchQueue, initialData: Data) {
        self.connection = connection
        self.queue = queue
        self.buffer = initialData
    }

    deinit {
        // 아무도 붙잡지 않게 되어도 소켓이 열린 채 남지 않게 한다.
        connection.cancel()
    }

    func start() {
        queue.async { [self] in
            guard !finished else { return }
            connection.stateUpdateHandler = { [weak self] state in
                switch state {
                case .failed(let error): self?.finish(.failed(error.localizedDescription))
                case .cancelled: self?.finish(.closed)
                default: break
                }
            }
            onStateChange?(.ready)
            processBuffer()
            receive()
        }
    }

    func send(_ message: Message) {
        guard !finished, !closing else { return }
        if message.type == .videoJPEG || message.type == .video { pendingVideoFrames += 1 }
        write(WebSocket.encodeFrame(.binary, payload: message.encoded()))
    }

    /// 닫기 프레임을 보낸 뒤 연결을 끊는다.
    func cancel() {
        queue.async { [self] in
            guard !finished, !closing else { return }
            closing = true
            var code = Data()
            code.appendBE(UInt16(1000))
            // 닫기 프레임을 다 보낼 때까지 self를 붙잡아 둔다.
            connection.send(content: WebSocket.encodeFrame(.close, payload: code), completion: .contentProcessed { _ in
                self.finish(.closed)
            })
        }
    }

    // MARK: - 내부

    private func write(_ data: Data) {
        connection.send(content: data, completion: .contentProcessed { [weak self] error in
            if let error { self?.finish(.failed(error.localizedDescription)) }
        })
    }

    private func receive() {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 64 * 1024) { [weak self] data, _, isComplete, error in
            guard let self, !self.finished else { return }
            if let data { self.buffer.append(data) }
            self.processBuffer()
            if let error { return self.finish(.failed(error.localizedDescription)) }
            if isComplete { return self.finish(.closed) }
            if !self.finished { self.receive() }
        }
    }

    private func processBuffer() {
        while !finished {
            let parsed: (WebSocket.Frame, Int)?
            do {
                parsed = try WebSocket.parseFrame(buffer, maxPayload: Self.maxIncomingPayload)
            } catch {
                return finish(.failed("WebSocket 오류: \(error)"))
            }
            guard let (frame, used) = parsed else { return }
            buffer.removeSubrange(buffer.startIndex..<(buffer.startIndex + used))
            handle(frame)
        }
    }

    private func handle(_ frame: WebSocket.Frame) {
        switch frame.opcode {
        case .ping:
            write(WebSocket.encodeFrame(.pong, payload: frame.payload))
        case .pong:
            break
        case .close:
            if !closing {
                closing = true
                connection.send(content: WebSocket.encodeFrame(.close, payload: frame.payload.prefix(2)),
                                completion: .contentProcessed { _ in self.finish(.closed) })
            } else {
                finish(.closed)
            }
        case .text, .binary:
            guard fragments == nil else { return finish(.failed("WebSocket 조각 순서가 잘못됐어요.")) }
            if frame.fin {
                if frame.opcode == .binary { deliver(frame.payload) }
            } else {
                fragments = frame.opcode == .binary ? frame.payload : Data()
            }
        case .continuation:
            guard var data = fragments else { return finish(.failed("WebSocket 조각 순서가 잘못됐어요.")) }
            data.append(frame.payload)
            guard data.count <= Self.maxIncomingPayload else { return finish(.failed("메시지가 너무 커요.")) }
            if frame.fin {
                fragments = nil
                if !data.isEmpty { deliver(data) }
            } else {
                fragments = data
            }
        }
    }

    private func deliver(_ data: Data) {
        do {
            let (type, length) = try Message.parseHeader(data.prefix(Message.headerSize))
            guard data.count == Message.headerSize + length else {
                return finish(.failed("메시지 길이가 맞지 않아요."))
            }
            let message = Message(type, payload: data.subdata(in: (data.startIndex + Message.headerSize)..<data.endIndex))
            if type == .frameAck { pendingVideoFrames = max(0, pendingVideoFrames - 1) }
            onMessage?(message)
        } catch {
            finish(.failed("프로토콜 오류: \(error)"))
        }
    }

    private func finish(_ state: MessageConnection.State) {
        guard !finished else { return }
        finished = true
        connection.cancel()
        onStateChange?(state)
        onMessage = nil
    }
}
