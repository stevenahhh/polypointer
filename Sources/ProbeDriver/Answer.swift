import SeatCore
import SeatEngine

/// What one action through the engine came back with.
struct Answer {
    var isDone = false
    var refusal: Refusal?
    /// The receipt says that nothing of the person was changed.
    var isClean = false
    var receipt = ""
}

extension Answer {
    init(_ receipt: ActionReceipt) {
        self.init(isClean: receipt.guardReport == .clean, receipt: "\(receipt.outcome)")
        if case .done = receipt.outcome { isDone = true }
        if case .refused(let refusal) = receipt.outcome { self.refusal = refusal }
    }
}
