#if DEBUG
    import ImageIO
    import SwiftUI
    import UniformTypeIdentifiers

    /// Lets a test start a session from the command line, with nobody at the
    /// device: `-connect user@host -use extraScreen -trust YES`. `-server`
    /// runs another server there, and `-snapshot 5` saves the picture as
    /// Documents/snapshot.png that often, in seconds.
    @MainActor
    enum TestDrive {
        static func run(store: MachineStore, open: (Machine, Use) -> Session?) async {
            let defaults = UserDefaults.standard
            if let key = try? DeviceKey.load() {
                print("key \(key.publicKey)")
                try? key.publicKey.write(
                    to: .documentsDirectory.appending(path: "key.pub"), atomically: true, encoding: .utf8)
            }
            guard let address = defaults.string(forKey: "connect") else { return }
            var machine = store.machines.first { $0.address == address } ?? Machine(address: address)
            if let color = defaults.object(forKey: "color") as? String { machine.fullColor = color == "YES" }
            store.put(machine)
            let use = defaults.string(forKey: "use").flatMap(Use.init) ?? .control
            guard let session = open(machine, use) else { return }
            var trusts = defaults.bool(forKey: "trust")
            let every = defaults.double(forKey: "snapshot")
            var last = Session.State.connecting
            var waited = 0.0
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(0.25))
                if session.state != last {
                    last = session.state
                    print("state \(last)")
                }
                if trusts, case .ended(.hostKeyUnknown) = session.state {
                    trusts = false
                    session.trustHostKey()
                }
                waited += 0.25
                if every > 0, waited >= every {
                    waited = 0
                    save(session.screen.snapshot())
                }
            }
        }

        private static func save(_ image: CGImage?) {
            let url = URL.documentsDirectory.appending(path: "snapshot.png")
            guard let image,
                let file = CGImageDestinationCreateWithURL(url as CFURL, UTType.png.identifier as CFString, 1, nil)
            else { return }
            CGImageDestinationAddImage(file, image, nil)
            CGImageDestinationFinalize(file)
            print("snapshot \(image.width)x\(image.height)")
        }
    }
#endif
