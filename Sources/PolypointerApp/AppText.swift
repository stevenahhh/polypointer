import Foundation
import MCPHost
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

    private func line(_ english: (String, String), _ korean: (String, String)) -> Line {
        let (title, detail) = isKorean ? korean : english
        return Line(title: title, detail: detail)
    }

    var quit: String { pick("Quit Polypointer", "Polypointer 종료") }
    var openBrowser: String { pick("Open Agent Browser", "에이전트 브라우저 열기") }

    func problem(_ failure: AgentBrowser.Failure) -> String {
        switch failure {
        case .notStarted: pick("Google Chrome could not be started. Check that it is installed.", "Google Chrome을 실행하지 못했습니다. 설치되어 있는지 확인하세요.")
        case .notReachable: pick("Google Chrome started, but Polypointer cannot connect to it.", "Google Chrome을 실행했지만 연결하지 못했습니다.")
        }
    }

    var features: String { pick("Optional features", "선택 기능") }

    var cannotAct: Line {
        line(
            ("Agents can only look", "This version cannot click or type in any window."),
            ("에이전트는 보기만 가능", "이 버전에는 클릭이나 입력 기능이 없습니다.")
        )
    }

    @MainActor
    func problem(_ connections: AppMenu.Connections) -> Line? {
        switch connections {
        case .starting, .open: nil
        case .refused(.notHardened):
            line(
                ("Agents cannot connect", "Other programs could use the permissions of this copy of Polypointer."),
                ("에이전트 연결 불가", "다른 프로그램이 이 Polypointer의 권한을 사용할 수 있습니다.")
            )
        case .refused(.notSigned):
            line(
                ("Agents cannot connect", "This copy of Polypointer has no developer signature."),
                ("에이전트 연결 불가", "이 Polypointer에는 개발자 서명이 없습니다.")
            )
        case .failed:
            line(
                ("Agents cannot connect", "The connection for agents could not be opened."),
                ("에이전트 연결 불가", "에이전트용 연결을 열지 못했습니다.")
            )
        }
    }

    func missing(_ permission: Permission) -> Line {
        switch permission {
        case .accessibility:
            line(
                ("Accessibility is not allowed", "Polypointer cannot tell where you type, so it refuses every action."),
                ("손쉬운 사용 권한 없음", "사용자가 입력 중인 창을 알 수 없어 모든 작업을 거부합니다.")
            )
        case .screenRecording:
            line(
                ("Screen Recording is not allowed", "Agents get no pictures and no window titles."),
                ("화면 기록 권한 없음", "에이전트가 창의 이미지와 제목을 받지 못합니다.")
            )
        case .inputMonitoring:
            line(
                ("Input Monitoring is not allowed", "The second mouse does not work without it."),
                ("입력 모니터링 권한 없음", "두 번째 마우스가 작동하지 않습니다.")
            )
        }
    }

    func feature(_ gate: Gate, _ off: Features.Off?) -> Line {
        guard gate == .otherAppFirstMouseClick, off == nil else { return Line(title: name(gate), detail: state(off)) }
        return Line(title: name(gate), detail: pick(
            "On. A click makes its window the main one of that app, so your keys may go there when you return.",
            "켜짐. 클릭한 창이 그 앱의 주 창이 되므로 돌아갔을 때 키 입력이 그 창으로 들어갈 수 있습니다."
        ))
    }

    private func name(_ gate: Gate) -> String {
        switch gate {
        case .sameAppFocus: pick("Acting in the app you use", "사용 중인 앱에서 작업")
        case .sameAppFocusPrivate: pick("Acting in the app you use, faster", "사용 중인 앱에서 더 빠르게 작업")
        case .keyHold: pick("Holding your keys for a moment", "키 입력을 잠시 보관")
        case .keyHoldPrivate: pick("Holding your keys for a shorter moment", "키 입력을 더 짧게 보관")
        case .browserBackground: pick("Browser in the background", "백그라운드 브라우저")
        case .mouseSeize: pick("Second mouse", "두 번째 마우스")
        case .otherAppFirstMouseClick:
            pick("Clicking in other apps, where a view accepts the first click", "첫 클릭을 받는 다른 앱의 뷰에서 클릭")
        }
    }

    func state(_ off: Features.Off?) -> String {
        switch off {
        case nil: pick("On", "켜짐")
        case .forcedOff: pick("Off: Polypointer was started with public features only.", "꺼짐: 공개 기능만 사용하도록 실행했습니다.")
        case .buildNotMeasured: pick("Off: not tested on this version of macOS.", "꺼짐: 이 macOS 버전에서 시험하지 않았습니다.")
        case .notMeasured: pick("Off: not tested yet.", "꺼짐: 아직 시험하지 않았습니다.")
        case .failed: pick("Off: the test on this version of macOS failed.", "꺼짐: 이 macOS 버전의 시험을 통과하지 못했습니다.")
        case .notIncluded: pick("Off: not part of this version.", "꺼짐: 이 버전에는 없는 기능입니다.")
        }
    }
}
