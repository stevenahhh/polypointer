import MCP
import SeatCore
import Testing
@testable import MCPHost

@Suite struct ElementFieldsTests {
    private func fields(isNameUnanswered: Bool, label: String? = nil) -> [String: Value] {
        let element = ObservedElement(
            ref: ElementRef(token: "e1"), role: "AXTextArea", label: label, value: nil, frame: nil, isNameUnanswered: isNameUnanswered)
        guard case .object(let fields) = element.fields else { return [:] }
        return fields
    }

    @Test func anElementWhoseNameCannotBeReadSaysSoAndHasNoLabel() {
        let found = fields(isNameUnanswered: true)
        #expect(found["name_unreadable"] == .bool(true) && found["label"] == nil)
    }

    @Test func anElementWithAnotherNameOrNoneIsNotToldSo() {
        #expect(fields(isNameUnanswered: false)["name_unreadable"] == nil)
        #expect(fields(isNameUnanswered: false, label: "Notes")["label"] == .string("Notes"))
    }
}
