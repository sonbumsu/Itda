// 잇다(Itda) 앱 아이콘을 코드로 그린다: 맥 화면과 아이패드가 나란히 있고,
// 한 줄기 물결이 두 화면을 가로질러 이어진다 (= 화면이 아이패드로 이어짐).
//
//   swiftc -O Tools/make_icon.swift -o /tmp/make_icon && /tmp/make_icon
//   (프로젝트 루트에서 실행)
//
// 결과물
//   Mac/AppIcon.icns   앱 아이콘
//   docs/icon.png      README용 (1024, 투명 배경)
import AppKit

let fm = FileManager.default
let root = URL(fileURLWithPath: fm.currentDirectoryPath)

func rgb(_ hex: UInt32, _ a: CGFloat = 1) -> CGColor {
    CGColor(srgbRed: CGFloat((hex >> 16) & 0xFF) / 255, green: CGFloat((hex >> 8) & 0xFF) / 255,
            blue: CGFloat(hex & 0xFF) / 255, alpha: a)
}

func gradient(_ colors: [CGColor]) -> CGGradient {
    CGGradient(colorsSpace: CGColorSpace(name: CGColorSpace.sRGB)!, colors: colors as CFArray, locations: nil)!
}

func rounded(_ r: CGRect, _ radius: CGFloat) -> CGPath {
    CGPath(roundedRect: r, cornerWidth: radius, cornerHeight: radius, transform: nil)
}

/// 1024 기준 좌표(왼쪽 위 원점)로 그린 아이콘을 `size` 픽셀로 만든다.
func appIcon(size: Int) -> CGImage {
    let s = CGFloat(size)
    let ctx = CGContext(data: nil, width: size, height: size, bitsPerComponent: 8, bytesPerRow: 0,
                        space: CGColorSpace(name: CGColorSpace.sRGB)!,
                        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
    ctx.translateBy(x: 0, y: s)
    ctx.scaleBy(x: s / 1024, y: -s / 1024)
    ctx.setShouldAntialias(true)
    ctx.interpolationQuality = .high

    // 몸체 (macOS 아이콘 격자: 1024 캔버스 안에 824 둥근 사각형)
    let body = CGRect(x: 100, y: 100, width: 824, height: 824)
    let bodyPath = rounded(body, 824 * 0.225)
    ctx.saveGState()
    ctx.setShadow(offset: CGSize(width: 0, height: 10), blur: 20, color: rgb(0x000000, 0.3))
    ctx.addPath(bodyPath)
    ctx.setFillColor(rgb(0x3A47C9))
    ctx.fillPath()
    ctx.restoreGState()

    ctx.saveGState()
    ctx.addPath(bodyPath)
    ctx.clip()
    ctx.drawLinearGradient(gradient([rgb(0x6A8DFF), rgb(0x4453D8), rgb(0x2E2F9E)]),
                           start: CGPoint(x: 512, y: 100), end: CGPoint(x: 512, y: 924), options: [])
    // 위쪽에 은은한 빛
    ctx.drawRadialGradient(gradient([rgb(0xFFFFFF, 0.22), rgb(0xFFFFFF, 0)]),
                           startCenter: CGPoint(x: 300, y: 150), startRadius: 0,
                           endCenter: CGPoint(x: 300, y: 150), endRadius: 600, options: [])
    ctx.restoreGState()

    // 기기 모양
    let macScreen = CGRect(x: 168, y: 348, width: 468, height: 318)
    let macBase = CGRect(x: 130, y: 666, width: 544, height: 34)
    let pad = CGRect(x: 676, y: 390, width: 196, height: 276)
    let macInner = macScreen.insetBy(dx: 22, dy: 22)
    let padInner = pad.insetBy(dx: 18, dy: 20)

    ctx.saveGState()
    ctx.setShadow(offset: CGSize(width: 0, height: 14), blur: 28, color: rgb(0x0B0E40, 0.45))
    ctx.setFillColor(rgb(0xF4F6FF))
    ctx.addPath(rounded(macScreen, 30)); ctx.fillPath()
    ctx.addPath(rounded(pad, 34)); ctx.fillPath()
    ctx.restoreGState()

    // 맥북 아랫면 (가운데 홈)
    ctx.addPath(rounded(macBase, 17))
    ctx.setFillColor(rgb(0xD9DEF7))
    ctx.fillPath()
    ctx.addPath(rounded(CGRect(x: 352, y: 666, width: 100, height: 14), 7))
    ctx.setFillColor(rgb(0xB7BEE8))
    ctx.fillPath()

    // 화면 안쪽 (어두운 남색)
    let screens = CGMutablePath()
    screens.addPath(rounded(macInner, 12))
    screens.addPath(rounded(padInner, 14))
    ctx.addPath(screens)
    ctx.setFillColor(rgb(0x161B4D))
    ctx.fillPath()

    // 두 화면을 가로지르는 물결: 화면 안쪽에만 보이게 잘라서, 맥에서 아이패드로 이어지는 것처럼
    ctx.saveGState()
    ctx.addPath(screens)
    ctx.clip()
    // 하나의 사인 곡선이라 화면 사이 틈을 건너도 높이가 그대로 이어진다.
    let wave = CGMutablePath()
    for x in stride(from: CGFloat(150), through: 900, by: 4) {
        let y = 530 - 78 * sin(2 * .pi * (x - 150) / 620)
        if x == 150 { wave.move(to: CGPoint(x: x, y: y)) } else { wave.addLine(to: CGPoint(x: x, y: y)) }
    }
    // 굵은 띠 → 그라데이션으로 칠하기 위해 윤곽선으로 바꾼다
    let band = wave.copy(strokingWithWidth: 64, lineCap: .round, lineJoin: .round, miterLimit: 10)
    ctx.addPath(band)
    ctx.clip()
    ctx.drawLinearGradient(gradient([rgb(0x5CF2C6), rgb(0x8BE8FF), rgb(0xFFD66B)]),
                           start: CGPoint(x: 190, y: 0), end: CGPoint(x: 860, y: 0), options: [])
    ctx.restoreGState()

    // 아이패드 홈 인디케이터 느낌의 작은 막대
    ctx.addPath(rounded(CGRect(x: 744, y: 642, width: 60, height: 8), 4))
    ctx.setFillColor(rgb(0xFFFFFF, 0.55))
    ctx.fillPath()

    return ctx.makeImage()!
}

func savePNG(_ image: CGImage, _ url: URL) {
    try! NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:])!.write(to: url)
}

try! fm.createDirectory(at: root.appendingPathComponent("docs"), withIntermediateDirectories: true)
savePNG(appIcon(size: 1024), root.appendingPathComponent("docs/icon.png"))

let iconset = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("ItdaAppIcon.iconset")
try? fm.removeItem(at: iconset)
try! fm.createDirectory(at: iconset, withIntermediateDirectories: true)
for pt in [16, 32, 128, 256, 512] {
    savePNG(appIcon(size: pt), iconset.appendingPathComponent("icon_\(pt)x\(pt).png"))
    savePNG(appIcon(size: pt * 2), iconset.appendingPathComponent("icon_\(pt)x\(pt)@2x.png"))
}
let iconutil = Process()
iconutil.executableURL = URL(fileURLWithPath: "/usr/bin/iconutil")
iconutil.arguments = ["-c", "icns", iconset.path, "-o", root.appendingPathComponent("Mac/AppIcon.icns").path]
try! iconutil.run()
iconutil.waitUntilExit()
print(iconutil.terminationStatus == 0 ? "완료: Mac/AppIcon.icns, docs/icon.png" : "iconutil 실패")
