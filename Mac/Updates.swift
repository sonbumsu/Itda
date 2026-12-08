import AppKit
import SwiftUI

/// 등대(Lighthouse) 연동: 새 버전 알림 · 크래시 수집 · 익명 사용 통계.
/// SDK 소스는 Vendor/LighthouseSDK (scripts/update-lighthouse.sh 로 복사).
/// 실행 기록·크래시 정보만 보내고, 화면 내용·입력·PIN·주소는 보내지 않아요 (README의 "새 버전 알림과 익명 사용 통계").
@MainActor
final class Updates: ObservableObject {
    /// 수집용 키는 앱 안에 들어가는 값이라 비밀이 아니에요 (앱 구분과 요청 수 제한용).
    static let configuration = Lighthouse.Configuration(
        endpoint: URL(string: "https://deungdae-server-latest.onrender.com")!,
        ingestKey: "lh_0436d1dea93d4d4ed0f94f1bf58ad7a7cf527cc8901f589c"
    )

    /// 실행할 때 조용히 확인해서 찾은 새 버전 (있으면 메뉴 맨 위에 보여 줘요)
    @Published private(set) var availableRelease: ReleaseInfo?
    @Published var isCollectionEnabled = Lighthouse.isCollectionEnabled {
        didSet { Lighthouse.isCollectionEnabled = isCollectionEnabled }
    }

    init() {
        do {
            try Lighthouse.start(Self.configuration)
        } catch {
            NSLog("Lighthouse 설정 오류: \(error)")
        }
        Task { [weak self] in
            self?.availableRelease = try? await Lighthouse.checkForUpdate()
        }
    }

    static var currentVersion: String {
        Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "?"
    }

    func showAvailableRelease() {
        if let release = availableRelease { Self.presentNewVersion(release) }
    }

    func checkForUpdates() {
        Task { [weak self] in
            do {
                if let release = try await Lighthouse.checkForUpdate() {
                    self?.availableRelease = release
                    Self.presentNewVersion(release)
                } else {
                    self?.availableRelease = nil
                    Self.present("최신 버전이에요", "Itda \(Self.currentVersion)")
                }
            } catch {
                Self.present("새 버전을 확인하지 못했어요",
                             "잠시 뒤에 다시 시도해 주세요. 서버가 쉬고 있었다면 깨어나는 데 30초쯤 걸려요.\n(\(error.localizedDescription))")
            }
        }
    }

    /// 새 버전 정보 창. "내려받기"를 누르면 내려받기 주소를 열어요.
    private static func presentNewVersion(_ release: ReleaseInfo) {
        let alert = NSAlert()
        alert.messageText = "Itda \(release.version)이 나왔어요"
        var text = "지금 버전: \(currentVersion)"
        if let notes = release.notes, !notes.isEmpty { text += "\n\n\(notes)" }
        alert.informativeText = text
        alert.addButton(withTitle: "내려받기")
        alert.addButton(withTitle: "나중에")
        NSApp.activate(ignoringOtherApps: true)
        if alert.runModal() == .alertFirstButtonReturn {
            NSWorkspace.shared.open(release.downloadURL)
        }
    }

    private static func present(_ title: String, _ text: String) {
        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = text
        NSApp.activate(ignoringOtherApps: true)
        alert.runModal()
    }
}
