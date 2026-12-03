import CoreGraphics
import CoreVideo
import Foundation

/// 마지막으로 보낸 화면을 기억해 두고, 새 화면에서 바뀐 부분을 사각형 몇 개로 찾는다. (브라우저 뷰어용)
///
/// 화면을 `tileSize` 칸으로 나눠 칸마다 바이트를 비교한다. 420v(NV12) 픽셀 버퍼만 다룬다.
struct FrameDiff {
    static let tileSize = 64
    /// 바뀐 칸이 이 비율을 넘으면 나누지 않고 화면 전체를 보낸다.
    static let fullFrameRatio = 0.6
    /// 사각형이 이보다 많으면 가까운 것끼리 합친다. (조각마다 JPEG 머리말이 붙는다)
    static let maxRects = 12

    /// 마지막 `changedRects` 호출에서 바뀐 칸의 비율 (0...1). 처음이거나 크기가 바뀌면 1이다.
    private(set) var changedRatio: Double = 0

    private var width = 0
    private var height = 0
    private var luma: [UInt8] = []
    private var chroma: [UInt8] = []

    /// 다음 화면은 전체를 보내게 한다.
    mutating func reset() {
        width = 0
        height = 0
        luma = []
        chroma = []
    }

    /// 앞 화면과 달라진 영역(왼쪽 위 기준 픽셀 좌표)을 돌려주고, 이 화면을 새 기준으로 기억한다.
    /// 바뀐 곳이 없으면 빈 배열이다.
    mutating func changedRects(in pb: CVPixelBuffer) -> [CGRect] {
        CVPixelBufferLockBaseAddress(pb, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(pb, .readOnly) }

        let w = CVPixelBufferGetWidth(pb), h = CVPixelBufferGetHeight(pb)
        let full = [CGRect(x: 0, y: 0, width: w, height: h)]
        guard CVPixelBufferGetPlaneCount(pb) == 2,
              let yBase = CVPixelBufferGetBaseAddressOfPlane(pb, 0),
              let cBase = CVPixelBufferGetBaseAddressOfPlane(pb, 1) else {
            reset()
            changedRatio = 1
            return full
        }
        let yStride = CVPixelBufferGetBytesPerRowOfPlane(pb, 0)
        let cStride = CVPixelBufferGetBytesPerRowOfPlane(pb, 1)
        let cRows = CVPixelBufferGetHeightOfPlane(pb, 1)
        let cBytes = min(cStride, CVPixelBufferGetWidthOfPlane(pb, 1) * 2)
        let src0 = yBase.assumingMemoryBound(to: UInt8.self)
        let src1 = cBase.assumingMemoryBound(to: UInt8.self)

        // 처음이거나 크기가 바뀌면 전체를 보낸다.
        guard w == width, h == height, luma.count == w * h, chroma.count == cBytes * cRows else {
            width = w
            height = h
            luma = [UInt8](repeating: 0, count: w * h)
            chroma = [UInt8](repeating: 0, count: cBytes * cRows)
            luma.withUnsafeMutableBufferPointer { dst in
                for y in 0..<h { memcpy(dst.baseAddress! + y * w, src0 + y * yStride, w) }
            }
            chroma.withUnsafeMutableBufferPointer { dst in
                for y in 0..<cRows { memcpy(dst.baseAddress! + y * cBytes, src1 + y * cStride, cBytes) }
            }
            changedRatio = 1
            return full
        }

        let t = Self.tileSize
        let cols = (w + t - 1) / t, rows = (h + t - 1) / t
        var dirty = [Bool](repeating: false, count: cols * rows)

        // 줄마다 칸별로 비교하고, 비교한 줄은 바로 기준 화면에 복사한다.
        func scan(_ src: UnsafeMutablePointer<UInt8>, stride: Int, ref: inout [UInt8], lineBytes: Int,
                  lines: Int, rowOf: (Int) -> Int) {
            ref.withUnsafeMutableBufferPointer { refBuf in
                let refBase = refBuf.baseAddress!
                for y in 0..<lines {
                    let s = src + y * stride, r = refBase + y * lineBytes
                    let row = rowOf(y) * cols
                    if memcmp(s, r, lineBytes) == 0 { continue }
                    for c in 0..<cols where !dirty[row + c] {
                        let x0 = c * t
                        guard x0 < lineBytes else { break }
                        if memcmp(s + x0, r + x0, min(t, lineBytes - x0)) != 0 { dirty[row + c] = true }
                    }
                    memcpy(r, s, lineBytes)
                }
            }
        }
        scan(src0, stride: yStride, ref: &luma, lineBytes: w, lines: h) { $0 / t }
        // 색 평면은 세로가 절반이고, 한 줄의 바이트 수는 가로 픽셀 수와 같다(Cb, Cr이 번갈아 있음).
        scan(src1, stride: cStride, ref: &chroma, lineBytes: cBytes, lines: cRows) { min(rows - 1, $0 * 2 / t) }

        let dirtyCount = dirty.reduce(0) { $1 ? $0 + 1 : $0 }
        changedRatio = Double(dirtyCount) / Double(dirty.count)
        if dirtyCount == 0 { return [] }
        if Double(dirtyCount) >= Double(dirty.count) * Self.fullFrameRatio { return full }

        let tileRects = Self.mergeTiles(dirty, cols: cols, rows: rows)
        return tileRects.map { r in
            let x = Int(r.minX) * t, y = Int(r.minY) * t
            return CGRect(x: x, y: y, width: min(Int(r.maxX) * t, w) - x, height: min(Int(r.maxY) * t, h) - y)
        }
    }

    /// 바뀐 칸들을 칸 단위 사각형 몇 개로 묶는다.
    static func mergeTiles(_ dirty: [Bool], cols: Int, rows: Int) -> [CGRect] {
        // 1. 줄마다 이어진 칸을 묶고, 바로 위 줄과 가로 범위가 같으면 아래로 늘린다.
        var rects: [CGRect] = []
        var open: [Int: Int] = [:]   // (시작 칸 << 16 | 끝 칸) → rects 위치. 바로 위 줄에서 끝난 것만.
        for row in 0..<rows {
            var next: [Int: Int] = [:]
            var c = 0
            while c < cols {
                guard dirty[row * cols + c] else { c += 1; continue }
                let start = c
                while c < cols, dirty[row * cols + c] { c += 1 }
                let key = start << 16 | c
                if let i = open[key] {
                    rects[i].size.height += 1
                    next[key] = i
                } else {
                    rects.append(CGRect(x: start, y: row, width: c - start, height: 1))
                    next[key] = rects.count - 1
                }
            }
            open = next
        }

        // 2. 너무 많으면 하나로 (칸이 아주 흩어진 경우)
        if rects.count > 64 { return [rects.dropFirst().reduce(rects[0]) { $0.union($1) }] }

        // 3. 합쳐도 넓이가 별로 늘지 않거나 겹치는 것끼리 합친다. 그래도 많으면 가장 적게 늘어나는 쌍부터 합친다.
        func area(_ r: CGRect) -> CGFloat { r.width * r.height }
        while rects.count > 1 {
            var best: (Int, Int, CGFloat)?
            for i in 0..<rects.count {
                for j in (i + 1)..<rects.count {
                    let u = rects[i].union(rects[j])
                    let added = area(u) - area(rects[i]) - area(rects[j])
                    if best == nil || added < best!.2 { best = (i, j, added) }
                }
            }
            guard let (i, j, added) = best else { break }
            let cheap = added <= 2 || rects[i].intersects(rects[j])
            guard cheap || rects.count > maxRects else { break }
            rects[i] = rects[i].union(rects[j])
            rects.remove(at: j)
        }
        return rects
    }
}
