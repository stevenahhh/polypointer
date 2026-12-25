import AppKit
import SeatCore
import Testing
@testable import OverlayUI

/// A field around the target is one text, "label: value", and the value can be the amount that the person approves.
@MainActor
struct FieldTests {
    nonisolated static let texts = [
        "How much do you\u{2026}: 1,250,000 won", "보내실금액을숫자로만입력하세\u{2026}: 1,250,000원", "WWWWWWWWWWWWWWW\u{2026}: 1 250 000 €",
        "Amount: in total: 1,250,000 won", "금액: 1,250,000원 (수수료: 0원)", "Room 12,500 on floor 30: 1,250,000 won",
        "Total to be paid by the end of this month 1,250,000 won", "Account of Kim at the First Bank 110 234 567890", String(repeating: "125", count: 40),
    ]

    /// Each with the signs between its digits.
    private func numbers(_ text: String) -> [String] { text.matches(of: /[0-9]+([^\p{L}\p{N}][0-9]+)*/).map { String($0.output.0) } }

    /// At every width. A part of a number would be another number.
    @Test(arguments: texts)
    func aNumberIsShownWholeOrNotAtAll(raw: String) {
        let whole = Set(numbers(raw)), font = NSFont.systemFont(ofSize: 13)
        for width in stride(from: CGFloat(40), through: 330, by: 5) {
            let field = UntrustedText.quotedField(raw, width: width, font: font).inner
            let name = UntrustedText.quotedName(raw, width: width, lines: 2, font: font)
            for shown in [field, name] { #expect(whole.isSuperset(of: numbers(shown)), "\(width): \(shown)") }
        }
    }

    /// "1.5" is not "1.5 million", and "만원" is not "50만원".
    @Test(arguments: [
        ("Pay the seller of the house 1.5 million won by Friday", "1.5 million"), ("집주인에게 이번 달 보증금 1억 5000만원 바로 송금하기", "1억 5000만원"),
        ("보내실금액은50만원이며확인뒤에는되돌릴수없습니다", "50만"), ("TransferToTheSellerOfTheHouse1.5MillionWonByFriday", "1.5M"),
    ])
    func anAmountKeepsItsUnit(raw: String, amount: String) {
        let parts = amount.matches(of: /[0-9.]+|\p{L}+/).map { String($0.output) }, font = NSFont.systemFont(ofSize: 13)
        for width in stride(from: CGFloat(40), through: 330, by: 5) {
            let field = UntrustedText.quotedField(raw, width: width, font: font).inner
            let name = UntrustedText.quotedName(raw, width: width, lines: 2, font: font)
            for shown in [field, name] where !shown.contains(amount) {
                #expect(!parts.contains { shown.contains("\u{2026}\($0)") || shown.contains("\u{2026} \($0)") || shown.contains(/[0-9]/) }, "\(width): \(shown)")
            }
        }
    }

    /// The sign, the currency and all its words, at every width and wherever it stands. With one of them alone it is another amount.
    @Test(arguments: ["- 1,250,000 won", "\u{2212}1,250,000", "USD 1,250.50", "KRW 1,250,000", "$ 1,250.50", "US$1,250.50", "1 250 000 €", "5 hundred thousand won",
                      "1억 5000만 원", "1,250,000 USD", "12.5 %"])
    func anAmountKeepsItsSignItsCurrencyAndItsWords(amount: String) {
        let font = NSFont.systemFont(ofSize: 13), parts = amount.split { $0 == " " }.map(String.init)
        for raw in ["\(amount) go to the seller of the house by the end of this month", "Pay the seller of the house by the end of this month \(amount)",
                    "Pay the seller \(amount) for the house by the end of this month", "Balance after the payment: \(amount)"] {
            for width in stride(from: CGFloat(40), through: 330, by: 5) {
                let field = UntrustedText.quotedField(raw, width: width, font: font).inner
                let name = UntrustedText.quotedName(raw, width: width, lines: 2, font: font)
                for shown in [field, name] where !shown.contains(amount) {
                    #expect(!parts.contains { shown.contains($0) } && !shown.contains { $0.isNumber }, "\(width): \(shown)")
                }
            }
        }
    }

    /// What follows the first colon is the value or holds it, so nothing of it goes while any of the label is there to go.
    @Test(arguments: texts.filter { $0.contains(": ") })
    func theLabelGivesWayBeforeTheValue(raw: String) throws {
        let font = NSFont.systemFont(ofSize: 13), colon = try #require(raw.range(of: ": ")), value = String(raw[colon.lowerBound...])
        for width in stride(from: CGFloat(40), through: 330, by: 5) {
            let shown = UntrustedText.quotedField(raw, width: width, font: font)
            #expect(UntrustedText.isDrawn(shown.text, width: width, lines: 1, font: font) || width < 80, "\(width): \(shown.inner)")
            guard UntrustedText.isDrawn(UntrustedText.quote("\u{2026}\(value)"), width: width, lines: 1, font: font) else { continue }
            #expect(shown.inner == raw || shown.inner.hasSuffix("\u{2026}\(value)"), "\(width): \(shown.inner)")
        }
    }

    /// The end that the prompt gets of a long text is not the real one.
    @Test func aTextThatWasCutBeforeGoesOnAndEndsWithNoAmount() throws {
        let around = Surroundings([String(repeating: "Transfers are final. ", count: 9) + "Fee: 12,500,000 won"])
        try #require(around.texts?.first?.hasSuffix("Fee:\u{2026}") == true)
        let content = PromptContent(
            .action(Fixture.request(label: "Transfer", surroundings: around)),
            names: SeatNames(directory: FakeDirectory(), text: Localizer(preferences: ["en"])), styles: TextStyles()
        )
        let text = try #require(content.box?.rows[1].texts.first), whole = try #require(text.whole)
        for told in [text.shown, text.spoken, whole] { #expect(told.contains("Fee:\u{2026}") && !told.contains("12"), "\(told)") }
    }

    /// Beside three controls our labels are the longest, so the texts have the least place. The amount comes last.
    @Test(arguments: [("en", "1,250,000 won"), ("ko", "1,250,000원")], [1, 1.3] as [CGFloat])
    func theAmountIsWholeInTheNarrowestPrompt(_ prompt: (language: String, amount: String), scale: CGFloat) throws {
        for label in ["How much do you\u{2026}", "보내실금액을숫자로만입력하세\u{2026}", "WWWWWWWWWWWWWWW\u{2026}"] {
            let around = Surroundings(["To: Kim 110-234", "Memo: lunch", "\(label): \(prompt.amount)"], leftOut: 1)
            for names in [[], ["Transfer", "Save", "Print"]] {
                let content = PromptContent(
                    .action(Fixture.request(label: "Transfer", names: names, surroundings: around)),
                    names: SeatNames(directory: FakeDirectory(), text: Localizer(preferences: [prompt.language])), styles: TextStyles(scale: scale)
                )
                let shown = try #require(content.box?.rows[names.isEmpty ? 1 : 2].texts.last).shown
                #expect(shown.hasSuffix(": \(prompt.amount)\u{2069}\u{201D}"), "\(shown)")
            }
        }
    }
}
