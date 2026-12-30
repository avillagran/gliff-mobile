import XCTest

@testable import mGliff

final class GeometryTests: XCTestCase {
    private func geometry(view: CGSize, video: CGSize, scale: Double = 1) -> Geometry {
        var g = Geometry()
        (g.view, g.video, g.picture, g.scale) = (view, video, video, scale)
        return g
    }

    func testAPictureOfAnotherShapeIsCentred() {
        let g = geometry(view: CGSize(width: 2360, height: 1640), video: CGSize(width: 1920, height: 1080))
        XCTAssertEqual(g.placement.size, CGSize(width: 2360, height: 1328))
        XCTAssertEqual(g.placement.origin, CGPoint(x: 0, y: 156))
    }

    func testAPointIsInTheComputersCoordinates() {
        let g = geometry(view: CGSize(width: 1000, height: 1000), video: CGSize(width: 2000, height: 1000), scale: 2)
        XCTAssertEqual(g.remote(CGPoint(x: 500, y: 500)), CGPoint(x: 500, y: 250))
        // Beside the picture counts as its edge.
        XCTAssertEqual(g.remote(CGPoint(x: -50, y: 0)), CGPoint(x: 0, y: 0))
        XCTAssertEqual(g.remote(CGPoint(x: 1000, y: 1000)), CGPoint(x: 999.5, y: 499.5))
    }

    func testNothingToPointAtBeforeThereIsVideo() {
        XCTAssertNil(Geometry().remote(.zero))
    }

    func testZoomKeepsWhatIsUnderTheFingers() {
        var g = geometry(view: CGSize(width: 1000, height: 1000), video: CGSize(width: 1000, height: 1000))
        let finger = CGPoint(x: 300, y: 600)
        g.zoom(by: 2, around: finger, offset: .zero)
        XCTAssertEqual(g.zoom, 2)
        let under = g.remote(finger)!
        XCTAssertEqual(under.x, 300, accuracy: 0.01)
        XCTAssertEqual(under.y, 600, accuracy: 0.01)
    }

    func testTheKeyboardLeavesTheTypingInSight() {
        var g = geometry(view: CGSize(width: 1000, height: 1000), video: CGSize(width: 1000, height: 1000), scale: 2)
        XCTAssertFalse(g.canMove)
        g.cover(400, showing: CGPoint(x: 0, y: 450))
        XCTAssertEqual(g.placement.origin, CGPoint(x: 0, y: -400))
        XCTAssertTrue(g.canMove)
        g.cover(0, showing: .zero)
        XCTAssertEqual(g.placement.origin, .zero)
    }

    func testTheViewStaysOnThePicture() {
        var g = geometry(view: CGSize(width: 1000, height: 1000), video: CGSize(width: 1000, height: 1000))
        g.zoom(by: 2, around: .zero, offset: CGPoint(x: 5000, y: -5000))
        XCTAssertEqual(g.placement.origin, CGPoint(x: 0, y: -1000))
        g.zoom(by: 0.1, around: .zero, offset: .zero)
        XCTAssertEqual(g.zoom, 1)
        XCTAssertEqual(g.placement.origin, .zero)
    }
}

final class AddressTests: XCTestCase {
    func testAddresses() {
        let expect: [(String, String, String, UInt16?)] = [
            ("me@box", "me", "box", nil),
            (" me@192.168.1.31:2222 ", "me", "192.168.1.31", 2222),
            ("me@fe80::1", "me", "fe80::1", nil),
            ("me@[fe80::1]:22", "me", "[fe80::1]", 22),
            ("me@corp@box", "me@corp", "box", nil),
        ]
        for (text, user, host, port) in expect {
            let address = Address(text)
            XCTAssertEqual(address?.user, user, text)
            XCTAssertEqual(address?.host, host, text)
            XCTAssertEqual(address?.port, port, text)
        }
        for text in ["", "box", "@box", "me@", "me@box:", "me@box:0", "me@box:99999", "me@my box"] {
            XCTAssertNil(Address(text), text)
        }
    }
}

@MainActor
final class MachineStoreTests: XCTestCase {
    func testAnotherComputerDoesNotInheritTrust() {
        let defaults = UserDefaults(suiteName: "tests")!
        defaults.removePersistentDomain(forName: "tests")
        let store = MachineStore(defaults: defaults)
        var machine = Machine(address: "me@one")
        store.put(machine)
        store.trust(TrustedKey(port: 22, key: "k"), for: machine.id)
        XCTAssertEqual(MachineStore(defaults: defaults).machines.first?.trustedKeys.count, 1)
        machine = store.machines[0]
        machine.name = "One"
        store.put(machine)
        XCTAssertEqual(store.machines[0].trustedKeys.count, 1)
        machine.address = "me@two"
        store.put(machine)
        XCTAssertEqual(store.machines[0].trustedKeys, [])
    }
}
