import Foundation

/// What labels say. A label counts as safe only when the whole of it is known, so a disguised, foreign
/// or longer one never does. Any other label counts as risky when a part of it is, after undoing disguises.
enum RiskWords {
    private static let safeLabels: Set<String> = [
        "저장", "취소", "닫기", "검색", "찾기", "복사", "새로고침", "뒤로", "이전", "도움말", "설정", "편집", "미리보기", "확대", "축소",
        "펼치기", "접기", "정렬", "필터", "홈", "메뉴", "재생", "일시 정지", "보낸 편지함", "받은 편지함", "보낸 메일함", "받은 메일함",
        "save", "cancel", "close", "search", "find", "copy", "refresh", "reload", "back", "previous", "help", "settings", "edit",
        "preview", "zoom in", "zoom out", "expand", "collapse", "sort", "filter", "home", "menu", "play", "pause",
        "inbox", "sent folder", "sent items", "sent mail",
    ]

    /// A label made only of these words, with at least one of `viewing`, shows something.
    private static let viewing: Set<String> = ["보기", "view", "show"]
    private static let viewed: Set<String> = [
        "삭제된", "보낸", "받은", "결제", "주문", "구매", "내역", "항목", "메시지", "메일", "파일", "전체", "모두", "상세", "목록",
        "all", "deleted", "sent", "received", "payment", "order", "orders", "history", "items", "messages", "files", "details", "list",
    ]

    private static let riskyKorean = [
        "삭제", "비우", "지우", "제거", "폐기", "휴지통", "초기화", "탈퇴", "해지", "결제", "구매", "주문", "송금", "이체",
        "보내", "전송", "발송", "게시", "등록", "발행", "공유", "제출", "승인", "동의",
    ]
    private static let riskyLatin = [
        "delet", "remov", "eras", "empty", "discard", "trash", "destroy", "wipe", "clear", "reset", "uninstall",
        "send", "pay", "buy", "purchas", "order", "checkout", "transfer", "donat", "subscri", "unsubscri",
        "publish", "post", "submit", "share", "approv", "confirm", "authori", "accept", "agree",
    ]

    /// Lowercase Cyrillic and Greek letters that look like Latin ones.
    private static let lookAlikes: [Unicode.Scalar: Unicode.Scalar] = [
        "а": "a", "в": "b", "с": "c", "ԁ": "d", "е": "e", "һ": "h", "і": "i", "ј": "j", "к": "k", "ӏ": "l", "м": "m",
        "н": "h", "о": "o", "р": "p", "ԛ": "q", "ѕ": "s", "т": "t", "ս": "u", "ѵ": "v", "ԝ": "w", "х": "x", "у": "y",
        "α": "a", "ε": "e", "ι": "i", "κ": "k", "ν": "v", "ο": "o", "ρ": "p", "τ": "t", "υ": "u", "χ": "x",
        "ı": "i",
    ]

    static func isSafe(_ text: String) -> Bool {
        var plain = text.precomposedStringWithCanonicalMapping.lowercased()
        for ellipsis in ["…", "..."] where plain.hasSuffix(ellipsis) { plain.removeLast(ellipsis.count) }
        let words = plain.split(separator: " ").map(String.init)
        return safeLabels.contains(words.joined(separator: " "))
            || (words.contains(where: viewing.contains) && words.allSatisfy { viewing.contains($0) || viewed.contains($0) })
    }

    static func isRisky(_ text: String) -> Bool {
        if isSafe(text) { return false }
        let words = undisguised(text).split { !$0.isLetter }.map(String.init)
        let joined = words.joined()
        return riskyKorean.contains(where: joined.contains)
            || riskyLatin.contains { stem in (words + [joined]).contains { $0.hasPrefix(stem) } }
    }

    private static func undisguised(_ text: String) -> String {
        var kept = String.UnicodeScalarView()
        for scalar in text.decomposedStringWithCompatibilityMapping.lowercased().unicodeScalars {
            let properties = scalar.properties
            if properties.isDefaultIgnorableCodePoint || properties.generalCategory == .nonspacingMark { continue }
            kept.append(lookAlikes[scalar] ?? scalar)
        }
        return String(kept).precomposedStringWithCanonicalMapping
    }
}
