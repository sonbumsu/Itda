import CoreMedia
import CoreVideo
import Foundation

/// 브라우저 뷰어용 인코더. 화면이 바뀌는 정도에 따라 보내는 방식을 바꾼다.
///
/// - 평소(글자 입력, 마우스, 작은 변화): 앞 화면에서 **바뀐 칸만 JPEG**로 보낸다. 글자가 선명하고 데이터가 적다.
/// - 큰 움직임이 이어질 때(스크롤, 창 이동, 영상): **H.264**로 바꾼다. 같은 화질에서 JPEG보다 몇 배 작다.
/// - 움직임이 멈추면 남은 영상 프레임을 다 내보낸 뒤 **화면 전체를 JPEG로 한 번** 보내 선명하게 되돌린다.
///
/// 처리는 별도 큐에서 하고, 앞 프레임을 처리하는 중에 새 프레임이 여러 장 오면 가장 최근 것만 처리한다.
/// 인코더에 들어간 프레임은 모두 보내므로, 그 전에 버려진 화면이 있어도 H.264 키프레임은 필요 없다.
final class BrowserEncoder: FrameEncoder, @unchecked Sendable {
    enum Mode: Equatable { case still, motion }

    struct Tuning {
        /// 화면의 이 비율 이상이 바뀐 프레임이 `enterFrames`장 이어지면 영상으로 바꾼다.
        var enterRatio = 0.2
        var enterFrames = 3
        /// 영상 중 이 비율 이상 바뀌면 아직 움직이는 중으로 본다. (마우스 커서 정도는 무시)
        var stayRatio = 0.01
        /// 이만큼 잠잠하면 JPEG로 돌아간다.
        var settleSeconds = 0.6
    }

    private let tuning: Tuning
    private let jpeg: JPEGEncoder
    private let video: VideoEncoder?
    private let onOutput: (Message) -> Void
    private let workQueue = DispatchQueue(label: "itda.browser-encoder", qos: .userInteractive)

    // encode()와 workQueue 사이에서 lock으로 지킨다.
    private let lock = NSLock()
    private var pending: (CVPixelBuffer, CMTime)?
    private var running = false
    private var invalidated = false

    // workQueue에서만 쓴다.
    private var diff = FrameDiff()
    private var mode = Mode.still
    private var streak = 0
    private var sentFirst = false
    private var lastMotion: TimeInterval = 0
    private var latest: (CVPixelBuffer, CMTime)?
    private var settleCheckScheduled = false

    /// - Parameter useVideo: 브라우저가 H.264(MediaSource)를 받을 수 있으면 true. 인코더를 못 만들면 JPEG만 쓴다.
    init(width: Int, height: Int, fps: Int, jpegQuality: Double, useVideo: Bool, tuning: Tuning = Tuning(),
         onOutput: @escaping (Message) -> Void) {
        self.tuning = tuning
        self.jpeg = JPEGEncoder(quality: jpegQuality)
        self.onOutput = onOutput
        if useVideo {
            video = try? VideoEncoder(
                width: width, height: height, fps: fps,
                bitrate: VideoEncoder.defaultBitrate(width: width, height: height, fps: fps)
            ) { frame in onOutput(frame.message) }
        } else {
            video = nil
        }
    }

    var usesVideo: Bool { video != nil }

    /// 지금 방식 (테스트용)
    var currentMode: Mode { workQueue.sync { mode } }

    func encode(_ pixelBuffer: CVPixelBuffer, pts: CMTime, forceKeyframe: Bool) {
        lock.lock()
        defer { lock.unlock() }
        guard !invalidated else { return }
        pending = (pixelBuffer, pts)
        guard !running else { return }
        running = true
        workQueue.async { self.drain() }
    }

    func invalidate() {
        lock.lock()
        invalidated = true
        pending = nil
        lock.unlock()
        workQueue.async { [self] in
            video?.invalidate()
            latest = nil
        }
    }

    private var isInvalidated: Bool {
        lock.lock()
        defer { lock.unlock() }
        return invalidated
    }

    private func drain() {
        while true {
            lock.lock()
            guard !invalidated, let (pixelBuffer, pts) = pending else {
                running = false
                lock.unlock()
                return
            }
            pending = nil
            lock.unlock()
            autoreleasepool { process(pixelBuffer, pts: pts) }
        }
    }

    // MARK: - workQueue

    private func process(_ pixelBuffer: CVPixelBuffer, pts: CMTime) {
        let now = ProcessInfo.processInfo.systemUptime
        let rects = diff.changedRects(in: pixelBuffer)
        let ratio = diff.changedRatio
        latest = (pixelBuffer, pts)

        switch mode {
        case .still:
            guard !rects.isEmpty else { return }
            // 첫 화면(전체)은 세지 않는다.
            streak = (video != nil && sentFirst && ratio >= tuning.enterRatio) ? streak + 1 : 0
            if streak >= tuning.enterFrames, let video {
                mode = .motion
                lastMotion = now
                video.encode(pixelBuffer, pts: pts, forceKeyframe: true)
                scheduleSettleCheck()
                return
            }
            sendTiles(pixelBuffer, rects: rects, pts: pts)

        case .motion:
            if ratio >= tuning.stayRatio { lastMotion = now }
            if now - lastMotion >= tuning.settleSeconds {
                settle()
            } else if !rects.isEmpty {
                video?.encode(pixelBuffer, pts: pts, forceKeyframe: false)
            }
        }
    }

    /// 영상을 끝내고 화면 전체를 JPEG로 보낸다.
    private func settle() {
        guard mode == .motion else { return }
        mode = .still
        streak = 0
        // 남은 영상 프레임이 JPEG보다 늦게 도착하면 흐린 화면이 다시 덮으므로 먼저 다 내보낸다.
        video?.flush()
        diff.reset()
        guard let (pixelBuffer, pts) = latest else { return }
        sendTiles(pixelBuffer, rects: diff.changedRects(in: pixelBuffer), pts: pts)
    }

    /// 화면이 멈추면 새 프레임이 오지 않으므로, 영상 중에는 주기적으로 잠잠해졌는지 확인한다.
    private func scheduleSettleCheck() {
        guard !settleCheckScheduled else { return }
        settleCheckScheduled = true
        workQueue.asyncAfter(deadline: .now() + 0.15) { [weak self] in
            guard let self else { return }
            self.settleCheckScheduled = false
            guard !self.isInvalidated, self.mode == .motion else { return }
            if ProcessInfo.processInfo.systemUptime - self.lastMotion >= self.tuning.settleSeconds {
                self.settle()
            } else {
                self.scheduleSettleCheck()
            }
        }
    }

    private func sendTiles(_ pixelBuffer: CVPixelBuffer, rects: [CGRect], pts: CMTime) {
        guard let tiles = jpeg.tiles(from: pixelBuffer, rects: rects) else {
            diff.reset()   // 기준 화면이 실제로 보낸 것과 달라졌으니 다음에 전체를 보낸다.
            return
        }
        sentFirst = true
        let seconds = pts.isValid ? pts.seconds : 0
        onOutput(JPEGFrame(timestampNs: UInt64(max(0, seconds) * 1_000_000_000), tiles: tiles).message)
    }
}
