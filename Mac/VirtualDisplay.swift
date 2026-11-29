import CoreGraphics
import Foundation

/// 아이패드 크기에 맞춘 가상 디스플레이. 이 객체가 살아 있는 동안 맥에 두 번째 모니터로 나타난다.
final class VirtualDisplay {
    private let display: CGVirtualDisplay
    let displayID: CGDirectDisplayID

    /// - Parameters:
    ///   - pointWidth/pointHeight: 아이패드 화면 크기 (포인트)
    ///   - scale: 아이패드 화면 배율 (보통 2)
    init?(name: String, pointWidth: Int, pointHeight: Int, scale: Double) {
        // 가상 디스플레이를 붙이면 macOS가 메인 화면이나 해상도를 바꿔 버릴 수 있어서, 지금 상태를 기억해 둔다.
        let originalMain = CGMainDisplayID()
        self.originalMain = originalMain
        self.originalMainMode = CGDisplayCopyDisplayMode(originalMain)

        let pixelWidth = Int(Double(pointWidth) * scale)
        let pixelHeight = Int(Double(pointHeight) * scale)

        let descriptor = CGVirtualDisplayDescriptor()
        descriptor.dispatchQueue = DispatchQueue.main
        descriptor.name = name
        descriptor.maxPixelsWide = UInt32(pixelWidth)
        descriptor.maxPixelsHigh = UInt32(pixelHeight)
        // 실제 크기를 대략 아이패드(약 264ppi)에 맞춰 둔다. macOS가 기본 배율을 고를 때 참고한다.
        descriptor.sizeInMillimeters = CGSize(width: Double(pixelWidth) / 264 * 25.4,
                                              height: Double(pixelHeight) / 264 * 25.4)
        descriptor.vendorID = 0x5343   // "SC"
        descriptor.productID = 0x4C4B  // "LK"
        descriptor.serialNum = UInt32(pixelWidth * 10_000 + pixelHeight)

        guard let display = CGVirtualDisplay(descriptor: descriptor) else { return nil }

        let settings = CGVirtualDisplaySettings()
        settings.hiDPI = scale > 1 ? 1 : 0
        settings.modes = [
            CGVirtualDisplayMode(width: UInt32(pixelWidth), height: UInt32(pixelHeight), refreshRate: 60),
            CGVirtualDisplayMode(width: UInt32(pointWidth), height: UInt32(pointHeight), refreshRate: 60),
        ]
        guard display.apply(settings) else { return nil }

        self.display = display
        self.displayID = display.displayID
        self.pointWidth = pointWidth
        self.pixelWidth = pixelWidth
    }

    private let pointWidth: Int
    private let pixelWidth: Int
    private let originalMain: CGDirectDisplayID
    private let originalMainMode: CGDisplayMode?

    /// 만든 직후에는 디스플레이 모드가 아직 준비되지 않았을 수 있어서 잠깐 기다린 뒤 모드를 고른다.
    /// - Returns: 실제 픽셀 크기. 시간 안에 준비되지 않으면 nil
    @MainActor
    func waitUntilReady(timeout: TimeInterval = 3) async -> (width: Int, height: Int)? {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            // 미러링 중에는 가상 디스플레이의 모드가 비어 있어서, 모드를 기다리기 전에 먼저 미러링을 푼다.
            if needsArrangement { arrange() }
            if CGDisplayCopyDisplayMode(displayID) != nil {
                Self.selectMode(displayID: displayID, pointWidth: pointWidth, pixelWidth: pixelWidth)
                await keepExtended()
                let size = pixelSize
                if size.width > 0 && size.height > 0 { return size }
            }
            try? await Task.sleep(nanoseconds: 100_000_000)
        }
        return nil
    }

    /// 미러링이 아니라 확장 디스플레이로 붙게 한다.
    ///
    /// macOS는 새 디스플레이를 미러링으로 붙이고 그쪽을 메인 화면으로 삼기도 한다. 그러면 맥 화면 해상도가
    /// 아이패드에 맞춰 바뀌고, 아이패드에는 맥 화면이 그대로 보인다. 이런 설정을 늦게 거는 경우도 있어서
    /// 잠시 지켜보면서 다시 바로잡는다.
    @MainActor
    private func keepExtended() async {
        var stableChecks = 0
        for _ in 0..<12 where stableChecks < 3 {
            if needsArrangement {
                arrange()
                stableChecks = 0
            } else {
                stableChecks += 1
            }
            try? await Task.sleep(nanoseconds: 200_000_000)
        }
    }

    private var needsArrangement: Bool {
        CGDisplayIsInMirrorSet(displayID) != 0
            || CGMainDisplayID() != originalMain
            || overlapsOtherDisplay
    }

    private var overlapsOtherDisplay: Bool {
        let mine = CGDisplayBounds(displayID)
        return Self.onlineDisplays().contains { $0 != displayID && CGDisplayBounds($0).intersects(mine) }
    }

    private func arrange() {
        let others = Self.onlineDisplays().filter { $0 != displayID }

        // 1. 미러링 해제 (가상 디스플레이와 원래 화면 모두)
        var config: CGDisplayConfigRef?
        if CGBeginDisplayConfiguration(&config) == .success {
            for id in [displayID] + others where CGDisplayIsInMirrorSet(id) != 0 {
                CGConfigureDisplayMirrorOfDisplay(config, id, kCGNullDirectDisplay)
            }
            CGCompleteDisplayConfiguration(config, .forSession)
        }

        // 2. 원래 메인 화면을 메인(원점)으로, 해상도도 원래대로
        // 3. 가상 디스플레이가 다른 화면과 겹치면 원래 메인 화면 오른쪽에 둔다. (겹치지 않으면 사용자가 정한 배치를 따른다)
        guard CGBeginDisplayConfiguration(&config) == .success else { return }
        if CGMainDisplayID() != originalMain {
            CGConfigureDisplayOrigin(config, originalMain, 0, 0)
        }
        if let mode = originalMainMode, let current = CGDisplayCopyDisplayMode(originalMain),
           current.width != mode.width || current.height != mode.height || current.pixelWidth != mode.pixelWidth {
            CGConfigureDisplayWithDisplayMode(config, originalMain, mode, nil)
        }
        if overlapsOtherDisplay || CGMainDisplayID() != originalMain {
            let mainWidth = originalMainMode?.width ?? Int(CGDisplayBounds(originalMain).width)
            CGConfigureDisplayOrigin(config, displayID, Int32(mainWidth), 0)
        }
        CGCompleteDisplayConfiguration(config, .forSession)
    }

    private static func onlineDisplays() -> [CGDirectDisplayID] {
        var ids = [CGDirectDisplayID](repeating: 0, count: 16)
        var count: UInt32 = 0
        guard CGGetOnlineDisplayList(UInt32(ids.count), &ids, &count) == .success else { return [] }
        return Array(ids.prefix(Int(count)))
    }

    /// 포인트 크기는 아이패드와 같고, 픽셀은 Retina로 렌더링되는 모드를 고른다.
    private static func selectMode(displayID: CGDirectDisplayID, pointWidth: Int, pixelWidth: Int) {
        let options = [kCGDisplayShowDuplicateLowResolutionModes: true] as CFDictionary
        guard let modes = CGDisplayCopyAllDisplayModes(displayID, options) as? [CGDisplayMode] else { return }
        let best = modes.first { $0.width == pointWidth && $0.pixelWidth == pixelWidth }
            ?? modes.first { $0.width == pointWidth }
        guard let best else { return }

        var config: CGDisplayConfigRef?
        guard CGBeginDisplayConfiguration(&config) == .success else { return }
        CGConfigureDisplayWithDisplayMode(config, displayID, best, nil)
        CGCompleteDisplayConfiguration(config, .forSession)
    }

    /// 현재 모드의 실제 픽셀 크기. 캡처 해상도로 쓴다.
    var pixelSize: (width: Int, height: Int) {
        guard let mode = CGDisplayCopyDisplayMode(displayID) else { return (0, 0) }
        return (mode.pixelWidth, mode.pixelHeight)
    }
}
