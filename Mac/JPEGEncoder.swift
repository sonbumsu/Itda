import CoreImage
import CoreVideo
import Foundation

/// 화면(또는 그 일부)을 JPEG로 압축한다. (브라우저 뷰어용)
///
/// 스레드에 안전하지 않다. 한 큐에서만 쓴다. 언제 무엇을 보낼지는 `BrowserEncoder`가 정한다.
final class JPEGEncoder {
    private let context = CIContext(options: [.cacheIntermediates: false])
    private let colorSpace = CGColorSpace(name: CGColorSpace.sRGB)!
    private let quality: Double

    /// - Parameter quality: 0...1 (높을수록 선명하고 크다)
    init(quality: Double) {
        self.quality = min(max(quality, 0.3), 0.95)
    }

    /// 화면 전체 한 장
    func jpegData(from pixelBuffer: CVPixelBuffer) -> Data? {
        jpegData(of: CIImage(cvPixelBuffer: pixelBuffer))
    }

    /// 주어진 영역(왼쪽 위 기준 픽셀 좌표)들을 조각으로 압축한다. 하나라도 실패하면 nil.
    func tiles(from pixelBuffer: CVPixelBuffer, rects: [CGRect]) -> [JPEGTile]? {
        let image = CIImage(cvPixelBuffer: pixelBuffer)
        let height = image.extent.height
        var tiles: [JPEGTile] = []
        for rect in rects {
            // Core Image는 왼쪽 아래가 원점이다.
            let ciRect = CGRect(x: rect.minX, y: height - rect.maxY, width: rect.width, height: rect.height)
            let part = image.cropped(to: ciRect)
                .transformed(by: CGAffineTransform(translationX: -ciRect.minX, y: -ciRect.minY))
            guard let data = jpegData(of: part) else { return nil }
            tiles.append(JPEGTile(x: UInt16(rect.minX), y: UInt16(rect.minY), data: data))
        }
        return tiles
    }

    private func jpegData(of image: CIImage) -> Data? {
        let key = CIImageRepresentationOption(rawValue: kCGImageDestinationLossyCompressionQuality as String)
        return context.jpegRepresentation(of: image, colorSpace: colorSpace, options: [key: quality])
    }
}
