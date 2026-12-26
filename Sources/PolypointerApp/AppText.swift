import Foundation
import MCPHost
import OverlayUI
import SystemKit

/// The app's own texts, in Korean or English.
struct AppText: Sendable {
    struct Line: Equatable {
        let title: String
        let detail: String
    }

    private let isKorean: Bool

    /// `languages` in the order the person prefers.
    init(languages: [String] = Locale.preferredLanguages) {
        isKorean = Bundle.preferredLocalizations(from: ["en", "ko"], forPreferences: languages).first == "ko"
    }

    private func pick(_ english: String, _ korean: String) -> String { isKorean ? korean : english }

    private func problem(_ english: (String, String), _ korean: (String, String)) -> AppProblem {
        let (title, detail) = isKorean ? korean : english
        return AppProblem(title: title, detail: detail)
    }

    var quit: String { pick("Quit Polypointer", "Polypointer 종료") }

    var cannotAct: AppProblem {
        problem(
            ("Agents can only look", "This version cannot click or type in any window."),
            ("에이전트는 보기만 가능", "이 버전에는 클릭이나 입력 기능이 없습니다.")
        )
    }

    @MainActor
    func problem(_ connections: AppMenu.Connections) -> AppProblem? {
        switch connections {
        case .starting, .open: nil
        case .refused(.notHardened):
            problem(
                ("Agents cannot connect", "Other programs could use the permissions of this copy. Install Polypointer again."),
                ("에이전트 연결 불가", "다른 프로그램이 이 Polypointer의 권한을 사용할 수 있습니다. 다시 설치하세요.")
            )
        case .refused(.notSigned):
            problem(
                ("Agents cannot connect", "This copy has no developer signature. Install a signed one."),
                ("에이전트 연결 불가", "이 Polypointer에는 개발자 서명이 없습니다. 서명된 버전을 설치하세요.")
            )
        case .failed:
            problem(
                ("Agents cannot connect", "The connection for agents could not be opened. Quit Polypointer and open it again."),
                ("에이전트 연결 불가", "에이전트용 연결을 열지 못했습니다. Polypointer를 종료했다가 다시 여세요.")
            )
        }
    }
}
