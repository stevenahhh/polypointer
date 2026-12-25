import Foundation

/// What labels say. A label counts as safe only when the whole of it is known, so a disguised, foreign
/// or longer one never does. Any other label counts as risky when a part of it is, after undoing disguises.
enum RiskWords {
    private static let safeLabels: Set<String> = [
        "검색", "찾기", "복사", "새로고침", "뒤로", "도움말", "편집", "미리보기", "확대", "축소",
        "펼치기", "접기", "정렬", "필터", "홈", "메뉴", "재생", "일시 정지", "보낸 편지함", "받은 편지함", "보낸 메일함", "받은 메일함",
        "search", "find", "copy", "refresh", "reload", "back", "previous", "help", "settings", "edit",
        "preview", "zoom in", "zoom out", "expand", "collapse", "sort", "filter", "home", "menu", "play", "pause",
        "inbox", "sent folder", "sent items", "sent mail",
    ]

    /// Safe only in a dialog or toolbar. Elsewhere they cancel an order, close an account or save a payment.
    private static let closing: Set<String> = saving.union(["취소", "닫기", "cancel", "close"])
    private static let saving: Set<String> = ["저장", "save"]

    /// The only words by which a form may be sent without a question.
    private static let sending: Set<String> = ["검색", "찾기", "필터", "정렬", "search", "find", "filter", "sort"]

    /// Names that change nothing but what is on the screen, whatever item they stand in.
    private static let showing: Set<String> = ["미리보기", "펼치기", "접기", "preview", "expand", "collapse"]

    /// A label shows something when it is one of these words and otherwise only words of `viewed`: view and
    /// show at its start, 보기 at its end. "Order show" and "보기 결제" are something else.
    private static let viewingFirst: Set<String> = ["view", "show"]
    private static let viewingLast = "보기"
    private static let viewed: Set<String> = [
        "삭제된", "보낸", "받은", "결제", "주문", "구매", "내역", "항목", "메시지", "메일", "파일", "전체", "모두", "상세", "목록",
        "all", "deleted", "sent", "received", "payment", "order", "orders", "history", "items", "messages", "files", "details", "list",
    ]

    /// These do not tell what is shown. "Show all" can publish hidden items, as a bare Show can.
    private static let anything: Set<String> = ["전체", "모두", "항목", "목록", "all", "items", "list"]

    private static let riskyKorean = [
        "삭제", "비우", "지우", "제거", "폐기", "휴지통", "초기화", "탈퇴", "해지", "결제", "구매", "주문", "송금", "이체",
        "출금", "보내", "전송", "발송", "게시", "등록", "발행", "공유", "제출", "승인", "동의",
    ]
    private static let riskyLatin = [
        "delet", "remov", "eras", "empty", "discard", "trash", "destroy", "wipe", "clear", "reset", "uninstall",
        "send", "pay", "buy", "purchas", "order", "checkout", "transfer", "withdraw", "donat", "subscri", "unsubscri",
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
        let words = words(of: text)
        return safeLabels.contains(words.joined(separator: " ")) || shown(by: words) != nil || closesOrSaves(text)
    }

    /// Signs that say Close when they are the whole label. The set is closed: U+2715 is drawn on most close
    /// buttons, U+00D7 is what pages write for it, U+2716 is its bold form and "x" is typed in its place. A
    /// capital X is left out, since it names a network one can share to, and so are the ballot signs and the
    /// red cross, which say no or delete.
    private static let closingSigns: Set<Unicode.Scalar> = ["\u{2715}", "\u{D7}", "\u{2716}", "x"]

    private static func isClosingSign(_ text: String) -> Bool {
        var scalars = text.unicodeScalars.filter { !$0.properties.isWhitespace }[...]
        // A variation selector only chooses how the sign is drawn.
        if scalars.count == 2, let last = scalars.last, ["\u{FE0E}", "\u{FE0F}"].contains(last) { scalars.removeLast() }
        return scalars.count == 1 && scalars.first.map(closingSigns.contains) == true
    }

    static func closesOrSaves(_ text: String) -> Bool { closingWord(in: text) != nil }

    static func maySendForm(_ text: String) -> Bool { sending.contains(words(of: text).joined(separator: " ")) }

    static func saves(_ text: String) -> Bool { closingWord(in: text).map(saving.contains) ?? false }

    static func onlyCloses(_ text: String) -> Bool { closingWord(in: text).map { !saving.contains($0) } ?? false }

    /// The word of `closing` that the label is, or "close" for a sign. A word may have 하기 at its end and
    /// punctuation or math signs around it, as in 취소하기, "Cancel…" or "× Close". One addition that only tells
    /// how to press it may follow: its letter in brackets, its shortcut or the arrow of a menu. With another word
    /// or sign it is a name nobody knows, such as "Save as", "Cancel order" or one with an emoji, and asks everywhere.
    private static func closingWord(in text: String) -> String? {
        if isClosingSign(text) { return "close" }
        let plain = text.precomposedStringWithCanonicalMapping.lowercased()
            .replacing(howToPress, with: "", maxReplacements: 1)
        let bare = plain.unicodeScalars.drop(while: isMark).reversed().drop(while: isMark).reversed()
        let name = String(String.UnicodeScalarView(bare))
        let word = name.replacing(koreanEnding, with: "")
        return closing.contains(word) ? word : nil
    }

    // A literal is parsed again each time it is evaluated, so each is evaluated once. `Regex` is not `Sendable`
    // because it can hold closures. These hold none, and the library publishes the compiled form atomically.
    private nonisolated(unsafe) static let howToPress = #/\s*(\([a-z]\)|[⌃⌥⇧⌘]+\S|[▾▼])\s*$/#
    private nonisolated(unsafe) static let koreanEnding = #/\s?하기$/#

    private static func isMark(_ scalar: Unicode.Scalar) -> Bool {
        switch scalar.properties.generalCategory {
        case .connectorPunctuation, .dashPunctuation, .openPunctuation, .closePunctuation, .initialPunctuation,
             .finalPunctuation, .otherPunctuation, .mathSymbol, .spaceSeparator: true
        default: false
        }
    }

    /// Safe in an item too. A view is only when it tells what it shows.
    static func onlyShows(_ text: String) -> Bool {
        let words = words(of: text)
        return showing.contains(words.joined(separator: " "))
            || shown(by: words)?.contains { !anything.contains($0) } == true
    }

    /// What a view shows, empty for a bare Show, and nil for a label that is no view.
    private static func shown(by words: [String]) -> ArraySlice<String>? {
        guard let first = words.first else { return nil }
        let rest: ArraySlice<String>
        if viewingFirst.contains(first) {
            rest = words.dropFirst()
        } else if words.last == viewingLast {
            rest = words.dropLast()
        } else {
            return nil
        }
        return rest.allSatisfy(viewed.contains) ? rest : nil
    }

    private static func words(of text: String) -> [String] {
        var plain = text.precomposedStringWithCanonicalMapping.lowercased()
        for ellipsis in ["…", "..."] where plain.hasSuffix(ellipsis) { plain.removeLast(ellipsis.count) }
        return plain.split(separator: " ").map(String.init)
    }

    static func isRisky(_ text: String) -> Bool {
        if isSafe(text) { return false }
        let words = undisguised(text).split { !$0.isLetter }.map(String.init)
        let joined = words.joined()
        return riskyKorean.contains(where: joined.contains)
            || riskyLatin.contains { stem in (words + [joined]).contains { $0.hasPrefix(stem) } }
    }

    /// Words for what a link can do when it is opened, besides those that are risky on every control.
    private static let actingKorean = ["취소", "로그아웃", "해제", "철회", "차단"]
    private static let actingLatin = ["logout", "logoff", "signout", "signoff", "cancel", "revoke", "deactivat", "terminat", "disconnect", "unfollow"]

    /// Whether the path, query or fragment of a link says that opening it does something, whatever the link shows. One
    /// that cannot be decoded may say anything.
    static func isRiskyAddress(_ address: String) -> Bool {
        address.removingPercentEncoding.map(actsWhenOpened) ?? true
    }

    /// Whether a link says that opening it does something, in its name, its title or its address.
    static func actsWhenOpened(_ text: String) -> Bool {
        let apart = text.replacingOccurrences(of: "([a-z0-9])([A-Z])", with: "$1 $2", options: .regularExpression)
        let words = undisguised(apart).split { !$0.isLetter }.map(String.init), pairs = zip(words, words.dropFirst()).map { $0 + $1 }
        return (riskyKorean + actingKorean).contains(where: words.joined().contains)
            || (riskyLatin + actingLatin).contains { stem in (words + pairs).contains { $0.hasPrefix(stem) } }
    }

    private static let answers: Set<String> = [
        "yes", "no", "ok", "okay", "continue", "proceed", "예", "네", "아니요", "아니오", "확인", "계속",
    ]

    /// Whether the whole label only answers a question. What it agrees to stands beside it.
    static func isAnswer(_ text: String) -> Bool { answers.contains(undisguised(text).split { !$0.isLetter }.joined(separator: " ")) }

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
