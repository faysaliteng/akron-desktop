import Foundation
import IOKit.pwr_mgt

/// Manages an IOKit power assertion to prevent macOS idle system sleep while active VMs run.
public final class SleepAssertionManager: @unchecked Sendable {
    public static let shared = SleepAssertionManager()

    private let lock = NSLock()
    public private(set) var isPreventingSleep: Bool = false
    public private(set) var assertionID: IOPMAssertionID = IOPMAssertionID(kIOPMNullAssertionID)

    public init() {}

    deinit {
        _ = setPreventSleep(false)
    }

    @discardableResult
    public func setPreventSleep(_ enabled: Bool, reason: String = "Akron Desktop Active Virtual Machine") -> Bool {
        lock.lock()
        defer { lock.unlock() }

        if enabled {
            if isPreventingSleep && assertionID != IOPMAssertionID(kIOPMNullAssertionID) {
                return true
            }
            var newID = IOPMAssertionID(kIOPMNullAssertionID)
            let result = IOPMAssertionCreateWithName(
                kIOPMAssertionTypePreventUserIdleSystemSleep as CFString,
                IOPMAssertionLevel(kIOPMAssertionLevelOn),
                reason as CFString,
                &newID
            )
            if result == kIOReturnSuccess {
                assertionID = newID
                isPreventingSleep = true
                return true
            }
            return false
        } else {
            if isPreventingSleep && assertionID != IOPMAssertionID(kIOPMNullAssertionID) {
                _ = IOPMAssertionRelease(assertionID)
            }
            assertionID = IOPMAssertionID(kIOPMNullAssertionID)
            isPreventingSleep = false
            return true
        }
    }
}
