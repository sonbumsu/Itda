import CoreImage
import CoreMedia
import CoreVideo
import Foundation

/// 캡처한 화면을 JPEG 한 장으로 압축한다. (브라우저 뷰어용)
///
/// 압축은 별도 큐에서 하고, 앞 프레임을 압축하는 중에 새 프레임이 여러 장 오면 가장 최근 것만 압축한다.
final class JPEGEncoder: @unchecked Sendable {
    private let context = CIContext(options: [.cacheIntermediates: false])
    private let colorSpace = CGColorSpace(name: CGColorSpace.sRGB)!
    private let quality: Double
    private let workQueue = DispatchQueue(label: "itda.jpeg", qos: .userInteractive)
    private let onEncoded: (JPEGFrame) -> Void

    private let lock = NSLock()
    private var pending: (CVPixelBuffer, CMTime)?
    private var running = false
    private var invalidated = false

    /// - Parameter quality: 0...1 (높을수록 선명하고 크다)
    init(quality: Double, onEncoded: @escaping (JPEGFrame) -> Void) {
        self.quality = min(max(quality, 0.3), 0.95)
        self.onEncoded = onEncoded
    }

    func encode(_ pixelBuffer: CVPixelBuffer, pts: CMTime) {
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
    }

    /// 한 장을 바로 압축한다. (테스트용으로도 쓴다)
    func jpegData(from pixelBuffer: CVPixelBuffer) -> Data? {
        let key = CIImageRepresentationOption(rawValue: kCGImageDestinationLossyCompressionQuality as String)
        return context.jpegRepresentation(of: CIImage(cvPixelBuffer: pixelBuffer), colorSpace: colorSpace,
                                          options: [key: quality])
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

            autoreleasepool {
                guard let data = jpegData(from: pixelBuffer) else { return }
                let seconds = pts.isValid ? pts.seconds : 0
                onEncoded(JPEGFrame(timestampNs: UInt64(max(0, seconds) * 1_000_000_000), data: data))
            }
        }
    }
}
