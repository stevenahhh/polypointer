import AppKit

/// Names for the parts of a prompt, so that a test can find them whatever the layout and the texts are.
package enum PromptPart {
    package static let panel = NSUserInterfaceItemIdentifier("prompt")
    package static let approve = NSUserInterfaceItemIdentifier("prompt.approve")
    package static let deny = NSUserInterfaceItemIdentifier("prompt.deny")

    static func button(_ choice: PromptChoice) -> NSUserInterfaceItemIdentifier {
        switch choice {
        case .approve: approve
        case .deny: deny
        }
    }
}
