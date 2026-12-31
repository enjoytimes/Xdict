#if os(macOS)
import ServiceManagement
import XCTest
@testable import Dict

@MainActor
final class LoginItemTests: XCTestCase {
    private final class Service {
        var status: SMAppService.Status = .notRegistered
        var registeredStatus: SMAppService.Status = .enabled
        var unregisteredStatus: SMAppService.Status = .notRegistered
        var registerError: Error?
        var unregisterError: Error?
        var statusAfterError: SMAppService.Status?
        var registrations = 0
        var unregistrations = 0
        var settingsOpened = 0
        var statusReads = 0

        var operations: LoginItemOperations {
            LoginItemOperations(status: {
                self.statusReads += 1
                return self.status
            }, register: {
                self.registrations += 1
                if let error = self.registerError {
                    if let status = self.statusAfterError { self.status = status }
                    throw error
                }
                self.status = self.registeredStatus
            }, unregister: {
                self.unregistrations += 1
                if let error = self.unregisterError {
                    if let status = self.statusAfterError { self.status = status }
                    throw error
                }
                self.status = self.unregisteredStatus
            }, openSystemSettings: {
                self.settingsOpened += 1
            })
        }
    }

    func testInitialStatesReflectSystemWithoutMutatingRegistration() {
        let cases: [(SMAppService.Status, LoginItemState)] = [
            (.notRegistered, .notRegistered), (.enabled, .enabled),
            (.requiresApproval, .requiresApproval), (.notFound, .notFound)
        ]
        for (status, expected) in cases {
            let service = Service()
            service.status = status
            let controller = LoginItemController(operations: service.operations)
            XCTAssertEqual(controller.state, expected)
            XCTAssertEqual(controller.isEnabled, expected == .enabled)
            XCTAssertNil(controller.errorMessage)
            XCTAssertEqual(service.statusReads, 1)
            XCTAssertEqual(service.registrations + service.unregistrations, 0)
        }
    }

    func testEnableAndDisableReadActualResult() {
        let service = Service()
        let controller = LoginItemController(operations: service.operations)
        controller.setEnabled(true)
        XCTAssertEqual(controller.state, .enabled)
        XCTAssertTrue(controller.isEnabled)
        XCTAssertEqual(service.registrations, 1)
        controller.setEnabled(false)
        XCTAssertEqual(controller.state, .notRegistered)
        XCTAssertFalse(controller.isEnabled)
        XCTAssertEqual(service.unregistrations, 1)
        XCTAssertNil(controller.errorMessage)
    }

    func testEnableCanRequireApprovalOrRemainUnavailable() {
        for status: SMAppService.Status in [.requiresApproval, .notFound, .notRegistered] {
            let service = Service()
            service.registeredStatus = status
            let controller = LoginItemController(operations: service.operations)
            controller.setEnabled(true)
            XCTAssertEqual(controller.state, LoginItemState(status: status))
            XCTAssertFalse(controller.isEnabled)
        }
    }

    func testRedundantRequestsDoNotCallSystem() {
        let service = Service()
        let controller = LoginItemController(operations: service.operations)
        controller.setEnabled(false)
        service.status = .enabled
        controller.setEnabled(true)
        service.status = .requiresApproval
        controller.setEnabled(true)
        XCTAssertEqual(controller.state, .requiresApproval)
        XCTAssertEqual(service.registrations, 0)
        XCTAssertEqual(service.unregistrations, 0)
    }

    func testDisableCancelsPendingApproval() {
        let service = Service()
        service.status = .requiresApproval
        let controller = LoginItemController(operations: service.operations)
        controller.setEnabled(false)
        XCTAssertEqual(service.unregistrations, 1)
        XCTAssertEqual(controller.state, .notRegistered)
    }

    func testEnableRetriesNotFound() {
        let service = Service()
        service.status = .notFound
        let controller = LoginItemController(operations: service.operations)
        controller.setEnabled(true)
        XCTAssertEqual(service.registrations, 1)
        XCTAssertEqual(controller.state, .enabled)
    }

    func testRegistrationErrorExposesMessageAndRefreshesActualState() {
        let service = Service()
        service.registerError = NSError(domain: "LoginItemTests", code: 1,
                                        userInfo: [NSLocalizedDescriptionKey: "Registration failed"])
        service.statusAfterError = .requiresApproval
        let controller = LoginItemController(operations: service.operations)
        controller.setEnabled(true)
        XCTAssertEqual(controller.errorMessage, "Registration failed")
        XCTAssertEqual(controller.state, .requiresApproval)
        XCTAssertFalse(controller.isEnabled)
        XCTAssertEqual(service.statusReads, 3)
    }

    func testUnregistrationErrorDoesNotOptimisticallyDisable() {
        let service = Service()
        service.status = .enabled
        service.unregisterError = NSError(domain: "LoginItemTests", code: 2,
                                          userInfo: [NSLocalizedDescriptionKey: "Unregistration failed"])
        let controller = LoginItemController(operations: service.operations)
        controller.setEnabled(false)
        XCTAssertEqual(controller.errorMessage, "Unregistration failed")
        XCTAssertEqual(controller.state, .enabled)
        XCTAssertTrue(controller.isEnabled)
        service.unregisterError = nil
        controller.setEnabled(false)
        XCTAssertEqual(controller.state, .notRegistered)
        XCTAssertNil(controller.errorMessage)
    }

    func testRefreshTracksExternalChangesWithoutRegistrationSideEffects() {
        let service = Service()
        let controller = LoginItemController(operations: service.operations)
        for status: SMAppService.Status in [.requiresApproval, .enabled, .notRegistered, .notFound] {
            service.status = status
            controller.refresh()
            XCTAssertEqual(controller.state, LoginItemState(status: status))
        }
        XCTAssertEqual(service.registrations + service.unregistrations, 0)
    }

    func testRefreshPreservesErrorUntilNextExplicitAttempt() {
        let service = Service()
        service.registerError = NSError(domain: "LoginItemTests", code: 1,
                                        userInfo: [NSLocalizedDescriptionKey: "Failed"])
        let controller = LoginItemController(operations: service.operations)
        controller.setEnabled(true)
        service.status = .enabled
        controller.refresh()
        XCTAssertEqual(controller.state, .enabled)
        XCTAssertEqual(controller.errorMessage, "Failed")
        controller.setEnabled(true)
        XCTAssertNil(controller.errorMessage)
        XCTAssertEqual(service.registrations, 1)
    }

    func testSettingsUsesInjectedOperationWithoutChangingRegistration() {
        let service = Service()
        let controller = LoginItemController(operations: service.operations)
        controller.openSystemSettings()
        XCTAssertEqual(service.settingsOpened, 1)
        XCTAssertEqual(service.registrations + service.unregistrations, 0)
        XCTAssertEqual(service.statusReads, 1)
    }
}
#endif
