import AppKit

/// 메뉴 막대 아이콘: 앱 아이콘처럼 맥북과 아이패드를 한 줄기 물결이 가로지른다.
/// 템플릿 이미지라서 메뉴 막대 색(밝은/어두운 모드)에 맞춰 자동으로 칠해진다.
/// 연결 중이면 화면이 꽉 찬 모양(물결은 뚫어서 보이게), 기다리는 중이면 테두리만.
@MainActor
enum MenuBarIcon {
    static let waiting = make(connected: false)
    static let connected = make(connected: true)

    private static func make(connected: Bool) -> NSImage {
        let image = NSImage(size: NSSize(width: 24, height: 18), flipped: true) { _ in
            guard let ctx = NSGraphicsContext.current?.cgContext else { return false }
            NSColor.black.set()

            let mac = NSRect(x: 1.5, y: 2, width: 13.5, height: 10.5)
            let pad = NSRect(x: 17, y: 4, width: 6.5, height: 10.8)
            let macScreen = NSBezierPath(roundedRect: mac, xRadius: 1.6, yRadius: 1.6)
            let padScreen = NSBezierPath(roundedRect: pad, xRadius: 1.4, yRadius: 1.4)

            // 맥북 아랫면
            NSBezierPath(roundedRect: NSRect(x: 0, y: 13, width: 16.5, height: 1.8), xRadius: 0.8, yRadius: 0.8).fill()

            if connected {
                macScreen.fill()
                padScreen.fill()
                ctx.setBlendMode(.destinationOut)      // 물결을 뚫어서 보이게
            } else {
                for screen in [macScreen, padScreen] {
                    screen.lineWidth = 1.3
                    screen.stroke()
                }
            }

            // 물결: 하나의 사인 곡선을 두 화면 안에서만 보이게 그려서, 틈을 건너 이어지는 것처럼
            ctx.saveGState()
            NSBezierPath(rect: mac.insetBy(dx: 1.2, dy: 1.2)).addClip()
            wave().stroke()
            ctx.restoreGState()
            ctx.saveGState()
            NSBezierPath(rect: pad.insetBy(dx: 1.1, dy: 1.2)).addClip()
            wave().stroke()
            ctx.restoreGState()
            return true
        }
        image.isTemplate = true
        image.accessibilityDescription = "잇다"
        return image
    }

    private static func wave() -> NSBezierPath {
        let path = NSBezierPath()
        for i in 0...60 {
            let x = CGFloat(i) * 0.4
            let y = 8 + 2.3 * sin(2 * .pi * (x - 2.5) / 11)
            if i == 0 { path.move(to: NSPoint(x: x, y: y)) } else { path.line(to: NSPoint(x: x, y: y)) }
        }
        path.lineWidth = 1.6
        path.lineCapStyle = .round
        path.lineJoinStyle = .round
        return path
    }
}
