import Foundation

/// 뷰어에게 보낼 영상 형식
enum VideoCodec {
    case h264   // 아이패드 앱: 하드웨어 H.264
    case jpeg   // 브라우저: 프레임마다 JPEG 한 장
}

/// 뷰어 한 대와의 연결. 아이패드 앱(TCP)과 브라우저(WebSocket)가 같은 세션 코드를 쓰도록 한다.
///
/// `start()`는 아무 스레드에서나 불러도 되고, 나머지 메서드와 모든 콜백은 `queue`에서만 쓴다.
protocol ViewerTransport: AnyObject, Sendable {
    var queue: DispatchQueue { get }
    var codec: VideoCodec { get }
    var onMessage: ((Message) -> Void)? { get set }
    var onStateChange: ((MessageConnection.State) -> Void)? { get set }
    /// 아직 뷰어에게 전달되지 않은 영상 프레임 수. 많으면 새 프레임을 버린다.
    var pendingVideoFrames: Int { get }
    /// 이보다 많이 밀리면 프레임을 버린다.
    var maxPendingVideoFrames: Int { get }

    func start()
    func send(_ message: Message)
    func cancel()
}

extension MessageConnection: ViewerTransport {
    var codec: VideoCodec { .h264 }
    var maxPendingVideoFrames: Int { 3 }
}
