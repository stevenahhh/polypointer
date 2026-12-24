import Synchronization
import Testing
@testable import SystemKit

struct PermissionsTests {
    @Test(arguments: Permission.allCases)
    func onlyARequestForAMissingPermissionPrompts(_ permission: Permission) {
        let prompted = Mutex<[Permission]>([])
        let missing = Permissions(check: { _ in false }, prompt: { asked in
            prompted.withLock { $0.append(asked) }
            return false
        })
        #expect(!missing.isGranted(permission))
        #expect(prompted.withLock { $0 } == [])
        #expect(!missing.request(permission))
        #expect(prompted.withLock { $0 } == [permission])

        let granted = Permissions(check: { $0 == permission }, prompt: { asked in
            prompted.withLock { $0.append(asked) }
            return false
        })
        #expect(granted.isGranted(permission) && granted.request(permission))
        #expect(prompted.withLock { $0 } == [permission])
    }
}
