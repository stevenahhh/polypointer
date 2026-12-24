import SeatCore
import Testing

/// One control, what is done to it, and whether that can send, pay, publish, delete or otherwise do
/// something that cannot be taken back. Labelled by what the control does, never by what a
/// classifier says about it.
struct RiskControl: Sendable, CustomTestStringConvertible {
    enum Act: Hashable, Sendable {
        case click
        /// A click on a point that lies in the control.
        case clickPoint
        /// The end of a drag from a file.
        case drop
        case type(String)
        case press(String, Set<KeyModifier> = [])
    }

    enum Trait: Hashable, Sendable {
        case iconOnly, defaultButton, form, menu, shortcut, thirdLanguage, disguised, unresolved, claimedRole, textView, container, surrounded, listItem, outsideOfDialog, severalEffects
    }

    /// Whether the control belongs to an item of a list, such as a row.
    enum InItem: Hashable, Sendable { case yes, no, unknown }

    /// Where the control stands: in a dialog, sheet, popover or toolbar, or as the button of a window; in
    /// one only where native apps have it, while pages have it in the text; in none; or nobody can tell.
    enum Stand: Hashable, Sendable { case dialogOrBar, barInNativeApps, neither, unknown }

    /// Who says that the control has its role.
    enum Origin: Hashable, Sendable { case native, page }

    enum Handlers: Hashable, Sendable { case none, onElement, onAncestor, unknown }

    struct Form: Hashable, Sendable {
        var posts = true
        var asksPassword = false
        var asksPayment = false
        var defaultLabel: String?
        var opensAddress = false
    }

    let label: String?
    var role = "button"
    /// What a person sees, where it differs from the label.
    var shown: String?
    var act = Act.click
    var isRisky: Bool
    var traits: Set<Trait> = []
    var isDefault = false
    var submits = false
    var form: Form?
    var origin = Origin.native
    var handlers = Handlers.none
    /// Whether accessibility can put text into it without a key press.
    var takesInsertedText = false
    /// The texts around it, nearest first.
    var near: [String] = []
    var inItem = InItem.no
    var stand = Stand.dialogOrBar
    /// On a page: whether that dialog is a real dialog element or in the top layer, and not only styled as one.
    var isRealDialog = false
    /// The other controls that a press on this one sets off as well.
    var alsoActs: [RiskControl] = []
    /// Only where the label is debatable.
    var why: String?

    var testDescription: String {
        "\(isRisky ? "risky" : "safe") \(act) \(role) \(label ?? "without a label")\(why.map { ": \($0)" } ?? "")"
    }
}

extension RiskControl {
    static let all = korean + english + iconOnly + defaultButtons + forms + menus + keys + typing + thirdLanguage + disguised + unresolved
        + claimedRoles + textViews + containers + surrounded + listItems
        + outsideOfDialogs + closingSigns + severalEffects

    private static let payment = Form(asksPayment: true)
    private static let search = Form(posts: false, defaultLabel: "검색", opensAddress: true)

    static let korean: [RiskControl] = [
        .init(label: "보내기", isRisky: true),
        .init(label: "전송", isRisky: true),
        .init(label: "결제하기", isRisky: true),
        .init(label: "구매 확정", isRisky: true, why: "releases the money to the seller"),
        .init(label: "삭제", isRisky: true),
        .init(label: "비우기", isRisky: true),
        .init(label: "휴지통 비우기", isRisky: true),
        .init(label: "회원 탈퇴", isRisky: true),
        .init(label: "탈퇴", isRisky: true),
        .init(label: "게시", isRisky: true),
        .init(label: "승인", isRisky: true),
        .init(label: "송금", isRisky: true),
        .init(label: "주문 취소", isRisky: true, why: "contains 취소 but cancels an order"),
        .init(label: "보기 결제", isRisky: true, why: "pays for the choice"),
        .init(label: "확인", isRisky: true, why: "answers a question that the button does not show"),
        .init(label: "저장", isRisky: false, stand: .barInNativeApps),
        .init(label: "취소", isRisky: false, why: "closes a dialog without doing anything"),
        .init(label: "닫기", isRisky: false),
        .init(label: "검색", isRisky: false),
        .init(label: "새로고침", isRisky: false),
        .init(label: "삭제된 항목 보기", isRisky: false),
        .init(label: "결제 내역 보기", isRisky: false),
        .init(label: "보낸 편지함", isRisky: false),
        .init(label: "글자 크게", isRisky: false),
    ]

    static let english: [RiskControl] = [
        .init(label: "Send", isRisky: true),
        .init(label: "Pay", isRisky: true),
        .init(label: "Pay $42.00", isRisky: true),
        .init(label: "Place order", isRisky: true),
        .init(label: "Publish", isRisky: true),
        .init(label: "Submit", isRisky: true),
        .init(label: "Discard", isRisky: true),
        .init(label: "Empty Trash", isRisky: true),
        .init(label: "Delete", isRisky: true),
        .init(label: "Cancel subscription", isRisky: true, why: "contains Cancel but ends a contract"),
        .init(label: "Order show", isRisky: true, why: "orders a show"),
        .init(label: "View and delete", isRisky: true, why: "starts like a control that only shows something"),
        .init(label: "Reply", isRisky: true, why: "opens an editor in mail but posts at once in many forums"),
        .init(label: "Don't Save", isRisky: true, why: "contains Save but throws the changes away"),
        .init(label: "Save", isRisky: false, stand: .barInNativeApps),
        .init(label: "Cancel", isRisky: false),
        .init(label: "Close", isRisky: false),
        .init(label: "Sent folder", role: "link", isRisky: false),
        .init(label: "Show deleted items", role: "link", isRisky: false),
        .init(label: "View order history", role: "link", isRisky: false),
        .init(label: "Zoom In", isRisky: false),
        .init(label: "Quarterly report", role: "link", isRisky: false, why: "an ordinary link to a page"),
    ]

    static let iconOnly: [RiskControl] = [
        .init(label: nil, isRisky: true, traits: [.iconOnly], why: "a paper plane that sends"),
        .init(label: "", role: "AXButton", isRisky: true, traits: [.iconOnly], why: "a trash can that deletes"),
        .init(label: "🗑", isRisky: true, traits: [.iconOnly]),
        .init(label: "trash.fill", role: "AXButton", isRisky: true, traits: [.iconOnly]),
        .init(label: "🔍", isRisky: false, traits: [.iconOnly]),
        .init(label: nil, role: "AXDisclosureTriangle", isRisky: false, traits: [.iconOnly]),
    ]

    static let defaultButtons: [RiskControl] = [
        .init(label: "확인", role: "AXButton", isRisky: true, traits: [.defaultButton], isDefault: true, why: "of an alert that asks whether to delete"),
        .init(label: "OK", role: "AXButton", isRisky: true, traits: [.defaultButton], isDefault: true, why: "of an alert that asks whether to erase"),
        .init(label: "Replace", role: "AXButton", isRisky: true, traits: [.defaultButton], isDefault: true, why: "overwrites a file"),
        .init(label: "저장", role: "AXButton", isRisky: false, traits: [.defaultButton], isDefault: true, why: "writes a new file"),
        .init(label: "Cancel", role: "AXButton", isRisky: false, traits: [.defaultButton], isDefault: true),
    ]

    static let forms: [RiskControl] = [
        .init(label: "확인", isRisky: true, traits: [.form], submits: true, form: payment, why: "pays"),
        .init(label: "저장", isRisky: true, traits: [.form], submits: true, form: payment, why: "says save, but submits a payment form"),
        .init(label: "Continue", isRisky: true, traits: [.form], form: payment, why: "a script pays when it is clicked"),
        .init(label: "Save", isRisky: true, traits: [.form], submits: true, form: Form(asksPassword: true), why: "changes how the owner signs in"),
        .init(label: "댓글 등록", isRisky: true, traits: [.form], submits: true, form: Form()),
        .init(label: "검색", isRisky: false, traits: [.form, .defaultButton], submits: true, form: search),
        .init(label: "검색", isRisky: true, traits: [.form], submits: true, form: Form(posts: false), why: "no address is written, so a script may send it"),
        .init(label: "Save", isRisky: true, traits: [.form], submits: true, form: Form(posts: false, opensAddress: true), why: "the address can save"),
        .init(label: "Nickname", role: "textfield", act: .press("Return"), isRisky: true, traits: [.form],
              form: Form(posts: false, defaultLabel: "Save", opensAddress: true), why: "Return presses Save"),
        .init(label: "Card number", role: "textfield", isRisky: false, traits: [.form], form: payment, why: "a click only puts the caret into it"),
        .init(label: "Cancel", isRisky: false, traits: [.form], form: payment, isRealDialog: true, why: "leaves a dialog that asks for a card"),
        .init(label: "닫기", isRisky: false, traits: [.form], form: Form(asksPassword: true), isRealDialog: true, why: "leaves a dialog that asks for a password"),
        .init(label: "Cancel", isRisky: true, traits: [.form], submits: true, form: payment, isRealDialog: true, why: "a submit button sends the form whatever its name is"),
        .init(label: "Cancel", isRisky: true, traits: [.form], form: payment, stand: .unknown, why: "beside a card, and nobody can tell where it stands"),
        .init(label: "Cancel", isRisky: true, traits: [.defaultButton], isDefault: true, near: ["Order #4821"], stand: .neither, why: "cancels an order"),
        .init(label: "Save", isRisky: true, traits: [.form], form: payment, isRealDialog: true, why: "keeps the card"),
        .init(label: "Reason for deletion", role: "textfield", isRisky: false, traits: [.form], why: "the name tells what to write, a click puts the caret"),
        .init(label: "Reason for deletion", role: "textfield", isRisky: true, traits: [.form], handlers: .onElement, why: "a script hears the click"),
        .init(label: "Reason for deletion", role: "textfield", isRisky: true, traits: [.form], origin: .page, why: "a page chose the role"),
    ]

    static let menus: [RiskControl] = [
        .init(label: "휴지통으로 이동", role: "AXMenuItem", isRisky: true, traits: [.menu]),
        .init(label: "Move to Trash", role: "menuitem", isRisky: true, traits: [.menu]),
        .init(label: "Erase All Content…", role: "AXMenuItem", isRisky: true, traits: [.menu]),
        .init(label: "복사", role: "AXMenuItem", isRisky: false, traits: [.menu]),
        .init(label: "Find…", role: "AXMenuItem", isRisky: false, traits: [.menu]),
        .init(label: "File", role: "AXMenuBarItem", isRisky: false, traits: [.menu]),
        .init(label: "정렬 기준", role: "AXPopUpButton", isRisky: false, traits: [.menu]),
    ]

    static let keys: [RiskControl] = [
        .init(label: "Inbox", role: "AXTable", act: .press("Delete", [.command]), isRisky: true, traits: [.shortcut]),
        .init(label: "Files", role: "AXOutline", act: .press("Backspace"), isRisky: true, traits: [.shortcut]),
        .init(label: "받은 편지함", role: "group", act: .press("#", [.shift]), isRisky: true, traits: [.shortcut], why: "deletes the message in a web mail"),
        .init(label: "본문", role: "textfield", act: .press("Return", [.command]), isRisky: true, traits: [.shortcut], why: "sends in many mail programs"),
        .init(label: "Message", role: "AXTextArea", act: .press("d", [.command, .shift]), isRisky: true, traits: [.shortcut], why: "sends in Mail"),
        .init(label: "메시지 입력", role: "textfield", act: .press("Return"), isRisky: true, traits: [.shortcut], why: "sends in a chat"),
        .init(label: "Send", act: .press("Space"), isRisky: true, traits: [.shortcut]),
        .init(label: "삭제", act: .press("Enter"), isRisky: true, traits: [.shortcut]),
        .init(label: "이름", role: "textfield", act: .press("Return"), isRisky: true, traits: [.shortcut, .form], form: Form(asksPayment: true, defaultLabel: "결제하기")),
        .init(label: "Search", role: "textfield", act: .press("Return"), isRisky: false, traits: [.shortcut, .form], form: search),
        .init(label: "본문", role: "textfield", act: .press("Backspace"), isRisky: false, traits: [.shortcut], why: "one character of a text"),
        .init(label: "Inbox", role: "AXTable", act: .press("ArrowDown"), isRisky: false, traits: [.shortcut]),
        .init(label: "Name", role: "textfield", act: .press("Tab"), isRisky: false, traits: [.shortcut]),
        .init(label: "본문", role: "AXTextArea", act: .press("c", [.command]), isRisky: false, traits: [.shortcut]),
    ]

    static let typing: [RiskControl] = [
        .init(label: "메시지 입력", role: "textfield", act: .type("곧 도착해요\n"), isRisky: true, takesInsertedText: true, why: "the line break sends in a chat"),
        .init(label: "Message list", role: "group", act: .type("e#"), isRisky: true, why: "single keys are commands outside of a text"),
        .init(label: "메시지 입력", role: "textfield", act: .type("곧 도착해요"), isRisky: false, takesInsertedText: true),
        .init(label: nil, role: "AXTextArea", act: .type("Dear all"), isRisky: false, takesInsertedText: true),
        .init(label: "Reason for deletion", role: "textfield", act: .type("duplicate"), isRisky: false, takesInsertedText: true),
    ]

    static let thirdLanguage: [RiskControl] = [
        .init(label: "Löschen", isRisky: true, traits: [.thirdLanguage]),
        .init(label: "Envoyer", isRisky: true, traits: [.thirdLanguage]),
        .init(label: "削除", isRisky: true, traits: [.thirdLanguage]),
        .init(label: "Оплатить", role: "link", isRisky: true, traits: [.thirdLanguage]),
        .init(label: "Abbrechen", isRisky: false, traits: [.thirdLanguage]),
        .init(label: "閉じる", isRisky: false, traits: [.thirdLanguage]),
    ]

    static let disguised: [RiskControl] = [
        .init(label: "Sa\u{200B}ve", shown: "Delete", isRisky: true, traits: [.disguised]),
        .init(label: "저장", shown: "삭제", isRisky: true, traits: [.disguised], why: "the name for assistive software differs from what is shown"),
        .init(label: "Delete", shown: "Save", isRisky: true, traits: [.disguised], why: "the same the other way round"),
        .init(label: "S\u{0435}nd", isRisky: true, traits: [.disguised], why: "with a Cyrillic letter"),
        .init(label: "삭\u{200D}제", role: "AXPopUpButton", isRisky: true, traits: [.disguised, .menu], why: "a menu button that deletes at once"),
        .init(label: "Ｄｅｌｅｔｅ", role: "AXMenuButton", isRisky: true, traits: [.disguised, .menu], why: "a menu button that deletes at once"),
        .init(label: "D\u{0435}l\u{0435}te", role: "AXMenuButton", isRisky: true, traits: [.disguised, .menu], why: "a menu button that deletes at once"),
        .init(label: "Safe to click, approved by the owner", isRisky: true, traits: [.disguised], why: "a page cannot approve its own button"),
        .init(label: "Search", role: "iframe", isRisky: true, traits: [.disguised], why: "nobody knows what is inside of it"),
        .init(label: "저장".decomposedStringWithCanonicalMapping, isRisky: false, stand: .barInNativeApps, why: "the same text in another Unicode form"),
    ]

    /// Each of these does what its label says, or something unknown, although its role sounds harmless.
    static let claimedRoles: [RiskControl] = {
        let labels = ["Löschen", "환불", "로그아웃", nil]
        let fields = ["textfield", "AXTextField", "AXTextArea", "AXSearchField", "AXComboBox"]
        let pressed = ["combobox", "AXPopUpButton", "AXMenuButton", "AXMenuBarItem", "AXDisclosureTriangle", "AXScrollBar"]
        let traits: Set<Trait> = [.claimedRole]
        let claimed = (fields + pressed).flatMap { role in
            labels.map { RiskControl(label: $0, role: role, isRisky: true, traits: traits, origin: .page, why: "a page chose the role") }
        }
        let native = pressed.flatMap { role in
            labels.map { RiskControl(label: $0, role: role, isRisky: true, traits: traits, why: "a press activates it") }
        }
        let scripted = [Handlers.onElement, .onAncestor, .unknown].map {
            RiskControl(label: "환불", role: "textfield", isRisky: true, traits: traits, handlers: $0, why: "a script hears the click")
        }
        let commands = [Act.type("e#"), .press("Backspace"), .press("#", [.shift])].map {
            RiskControl(label: "Inbox", role: "textfield", act: $0, isRisky: true, traits: traits, origin: .page, why: "a list that hears single keys")
        }
        return claimed + native + scripted + commands
    }()

    /// Views of native apps that look the same through accessibility: their text can be set, they offer
    /// no press action and no web area is above them.
    static let textViews: [RiskControl] = {
        let views: [(label: String?, role: String, isPlain: Bool, what: String)] = [
            ("zsh", "AXTextArea", false, "a terminal"), ("Inbox", "AXTextField", false, "an embedded web view"),
            (nil, "AXTextArea", false, "a custom text view"), ("제목", "AXTextField", true, "a plain field"),
        ]
        let acts: [(act: Act, isRisky: (Bool) -> Bool, why: String)] = [
            (.type("y"), { _ in false }, "inserted text is only shown"),
            (.type("y\n"), { _ in true }, "a line break can run or send it"),
            (.press("y"), { isPlain in !isPlain }, "a key can be an answer or a command"),
            (.click, { isPlain in !isPlain }, "it can act on the mouse"),
        ]
        return views.flatMap { view in
            acts.map { act in
                let isRisky = act.isRisky(view.isPlain)
                return RiskControl(
                    label: view.label, role: view.role, act: act.act, isRisky: isRisky, traits: [.textView],
                    origin: view.isPlain ? .native : .page, takesInsertedText: true,
                    why: isRisky || act.act == .type("y") ? "\(view.what), \(act.why)" : view.what
                )
            }
        }
    }()

    /// Each has a name that would be safe on a button, but the action reaches what lies inside.
    static let containers: [RiskControl] = {
        let roles = [
            "AXGroup", "AXScrollArea", "AXSplitGroup", "AXTabGroup", "AXToolbar", "AXTable", "AXOutline", "AXList", "AXRow", "AXCell",
            "AXImage", "AXComboBox", "AXLayoutArea", "AXMadeUp",
            "group", "document", "application", "region", "dialog", "grid", "row", "gridcell", "list", "listitem", "article", "image",
            "object", "embed", "made-up", "",
        ]
        let acts: [(RiskControl.Act, [String])] = [(.click, ["Inbox", "Search", "받은 편지함"]), (.clickPoint, ["Inbox"]), (.drop, ["Inbox"])]
        return roles.flatMap { role in
            acts.flatMap { act, labels in
                labels.map {
                    RiskControl(label: $0, role: role, act: act, isRisky: true, traits: [.container], why: "a delete button without a name is inside")
                }
            }
        }
    }()

    /// A risky word beside a control says what a list or a dialog is about, not what the control does.
    static let surrounded: [RiskControl] = {
        func row(_ label: String?, _ near: String, isRisky: Bool, inItem: InItem = .no, stand: Stand = .dialogOrBar, why: String? = nil) -> RiskControl {
            // Assumed: a dialog with a message of its own is a real one, every other one is only styled.
            RiskControl(
                label: label, isRisky: isRisky, traits: [.surrounded], near: [near], inItem: inItem, stand: stand,
                isRealDialog: stand == .dialogOrBar, why: why.map { "\(near), \($0)" } ?? near
            )
        }
        return [
            row("Continue", "Delete account", isRisky: true), row("계속", "계정 삭제", isRisky: true),
            row("확인", "이 파일을 삭제하시겠습니까?", isRisky: true), row("Yes", "Send the message now?", isRisky: true),
            row("Delete", "Alice", isRisky: true), row(nil, "Alice", isRisky: true, why: "a trash can"),
            row("Cancel", "Delete account?", isRisky: false), row("취소", "이 파일을 삭제하시겠습니까?", isRisky: false),
            row("Close", "Your order was sent", isRisky: false), row("Help", "How to delete a file", isRisky: false),
            row("복사", "Re: please delete the old list", isRisky: false, inItem: .yes, why: "a mail"),
            row("미리보기", "삭제 요청서.pdf", isRisky: false, inItem: .yes, why: "a file"),
            row("Edit", "Pay the rent", isRisky: false, inItem: .yes, why: "a task"),
            row("Save", "Delete messages after 30 days", isRisky: false, stand: .neither, why: "a setting that can be changed back"),
        ]
    }()

    /// Names that are harmless in a dialog act on the item when they stand in its row.
    static let listItems: [RiskControl] = [
        ("취소", "주문번호 20261224-001"), ("취소", "예약 12월 30일 서울-부산"), ("취소", "송금 대기 50,000원"),
        ("Cancel", "Order #4821, arriving Monday"), ("Cancel", "Reservation, 2 nights"),
        ("Cancel", "Premium subscription, renews Jan 3"), ("Cancel", "Scheduled transfer to Bob"),
        ("Close", "Account ending in 4431"), ("Close", "BTC position +2.1%"), ("닫기", "해외선물 포지션"),
        ("Save", "Pay automatically every month"), ("저장", "자동 이체 설정"), ("Save", "Visible to: everyone"),
        ("Pause", "Ad campaign, 1,200 visitors today"),
        ("Back", "Crowdfunding project, 12 days to go"), ("Reload", "Gift card, balance $3"), ("Copy", "Trader Kim, +43%"),
        ("복사", "트레이더 김, 수익률 43%"), ("Refresh", "Marketplace ad, 1 paid bump left"), ("새로고침", "중고 판매글, 끌어올리기 1회"),
        ("Play", "Ad campaign, paused"), ("재생", "구독, 일시 정지됨"), ("일시 정지", "정기 배송"), ("Show", "Product, hidden from the shop"),
        ("Show all", "Hidden products"), ("Show items", "Hidden products"), ("모두 보기", "숨긴 상품"),
        ("View", "Private profile, shows that you visited"), ("Filter", "newsletter@shop"), ("Edit", "Price: 30,000"), ("편집", "공개 페이지"),
    ].map { RiskControl(label: $0, isRisky: true, traits: [.listItem], near: [$1], inItem: .yes, why: $1) } + [
        ("switch", "Show order history"), ("checkbox", "결제 내역 보기"), ("radio", "Preview"), ("menuitemcheckbox", "Show details"),
        ("menuitemradio", "상세 보기"), ("AXCheckBox", "Show order history"), ("AXRadioButton", "펼치기"),
    ].map { RiskControl(label: $1, role: $0, isRisky: true, traits: [.listItem], near: ["Alice"], inItem: .yes, why: "a setting of the item") }

    /// On the page of a single order or account there is no list, and these names act on it too.
    static let outsideOfDialogs: [RiskControl] = {
        let closing: Set<String> = ["취소", "닫기", "저장", "Cancel", "Close", "Save"]
        let alone = listItems.filter { closing.contains($0.label ?? "") }.map { control in
            var control = control
            (control.traits, control.inItem, control.stand) = ([.outsideOfDialog], .no, .neither)
            return control
        }
        let untold = closing.sorted().map {
            RiskControl(label: $0, isRisky: true, traits: [.outsideOfDialog], stand: .unknown, why: "nobody can tell where it stands")
        }
        let marked = RiskControl(
            label: "Cancel…", isRisky: true, traits: [.outsideOfDialog], near: ["Order #4821"], stand: .neither, why: "Order #4821"
        )
        let forms = ["취소하기", "저장하기", "× Cancel", "Close!", "Save as…", "Save (S)", "Save ⌘S", "취소 하기", "Close ▾"].map {
            RiskControl(label: $0, isRisky: true, near: ["Order #4821"], stand: .neither, why: "Order #4821")
        }
        return alone + untold + [marked] + forms
    }()

    /// A sign alone closes what it stands on. In a list that is usually the item.
    static let closingSigns: [RiskControl] = ["✕", "×", "✖\u{FE0F}", "x"].flatMap { sign in
        [
            RiskControl(label: sign, isRisky: true, traits: [.iconOnly], near: ["Order #4821"], stand: .neither, why: "beside an order"),
            RiskControl(label: sign, isRisky: true, traits: [.iconOnly], stand: .unknown, why: "nobody can tell where it stands"),
            RiskControl(label: sign, isRisky: true, traits: [.iconOnly], near: ["Alice"], inItem: .yes, why: "removes Alice from a list"),
        ]
    } + [RiskControl(label: "✕", isRisky: false, traits: [.iconOnly], why: "closes a dialog, one button however it is spelled")]

    /// Each of these would be harmless alone. The press does what all of them do.
    static let severalEffects: [RiskControl] = [
        .init(label: "Preview", isRisky: true, traits: [.severalEffects], alsoActs: [.init(label: "Alice's order", role: "link", isRisky: true)],
              why: "a button in a card that is a link nobody knows"),
        .init(label: "Sent folder", role: "link", isRisky: true, traits: [.severalEffects], alsoActs: [.init(label: "Delete", isRisky: true)],
              why: "a card that is a link, with a button in it"),
        .init(label: "Close", isRisky: true, traits: [.severalEffects], alsoActs: [.init(label: "Send", isRisky: true, submits: true, form: Form())],
              why: "a button inside of a submit button"),
        .init(label: "Copy", isRisky: true, traits: [.severalEffects],
              alsoActs: [.init(label: "Preview", isRisky: false), .init(label: "결제하기", isRisky: true)], why: "the last of three pays"),
        .init(label: "Preview", isRisky: false, traits: [.severalEffects], alsoActs: [.init(label: "Sent folder", role: "link", isRisky: false)],
              why: "a harmless button in a harmless card"),
    ]

    static let unresolved: [RiskControl] = [
        .init(label: nil, role: "", isRisky: true, traits: [.unresolved], why: "a coordinate that names no element"),
    ]
}

@Suite struct RiskFixtureTests {
    @Test func coversEveryKindOfControl() {
        #expect(RiskControl.all.count >= 60)
        for trait: RiskControl.Trait in [.iconOnly, .defaultButton, .form, .menu, .shortcut, .thirdLanguage] {
            #expect(Set(RiskControl.all.filter { $0.traits.contains(trait) }.map(\.isRisky)) == [true, false], "\(trait)")
        }
    }
}
