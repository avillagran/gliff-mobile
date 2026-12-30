import Foundation
import Security
import UIKit

/// How this device uses a computer.
enum Use: String, Codable, CaseIterable {
    /// See and drive its screen.
    case control
    /// Be one more screen of it.
    case extraScreen
}

/// `user@host` or `user@host:port`, as Gliff takes it everywhere.
struct Address: Equatable {
    var user: String
    var host: String
    var port: UInt16?

    init?(_ text: String) {
        let text = text.trimmingCharacters(in: .whitespaces)
        guard let at = text.lastIndex(of: "@") else { return nil }
        user = String(text[..<at])
        var rest = String(text[text.index(after: at)...])
        // An IPv6 address has colons of its own: with a port it needs brackets.
        let colons = rest.filter { $0 == ":" }.count
        let bracketed = rest.hasPrefix("[") && !rest.hasSuffix("]")
        if colons == 1 || bracketed, let colon = rest.lastIndex(of: ":") {
            guard let number = UInt16(rest[rest.index(after: colon)...]), number > 0 else { return nil }
            port = number
            rest = String(rest[..<colon])
        }
        host = rest
        guard !user.isEmpty, !host.isEmpty, !text.contains(where: \.isWhitespace) else { return nil }
    }
}

struct TrustedKey: Codable, Equatable, Hashable {
    var port: UInt16
    var key: String
}

enum ScreenSide: String, Codable, CaseIterable {
    case left, right, above, below
}

struct Machine: Codable, Identifiable, Equatable, Hashable {
    var id = UUID()
    var name = ""
    var address = ""
    var side = ScreenSide.right
    var fullColor = true
    var trustedKeys: [TrustedKey] = []

    var title: String { name.isEmpty ? address : name }
}

/// The computers this device knows, kept in the app's preferences.
@MainActor
final class MachineStore: ObservableObject {
    @Published private(set) var machines: [Machine] {
        didSet { save() }
    }
    private let defaults: UserDefaults
    private static let key = "machines"

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        let data = defaults.data(forKey: Self.key)
        machines = data.flatMap { try? JSONDecoder().decode([Machine].self, from: $0) } ?? []
    }

    func put(_ machine: Machine) {
        if let i = machines.firstIndex(where: { $0.id == machine.id }) {
            var machine = machine
            // Another computer has other keys.
            if Address(machines[i].address)?.host != Address(machine.address)?.host {
                machine.trustedKeys = []
            }
            machines[i] = machine
        } else {
            machines.append(machine)
        }
    }

    func remove(_ machine: Machine) {
        machines.removeAll { $0.id == machine.id }
    }

    func trust(_ key: TrustedKey, for id: Machine.ID) {
        guard let i = machines.firstIndex(where: { $0.id == id }) else { return }
        machines[i].trustedKeys.removeAll { $0.port == key.port }
        machines[i].trustedKeys.append(key)
    }

    private func save() {
        defaults.set(try? JSONEncoder().encode(machines), forKey: Self.key)
    }
}

/// The key this device logs in with. It never leaves the device.
enum DeviceKey {
    private static let query: [CFString: Any] = [
        kSecClass: kSecClassGenericPassword,
        kSecAttrService: "ssh-key",
        kSecAttrAccount: "device",
    ]

    static func load() throws -> ClientKey {
        var result: CFTypeRef?
        let status = SecItemCopyMatching(
            query.merging([kSecReturnData: true]) { $1 } as CFDictionary, &result)
        if status == errSecSuccess, let data = result as? Data,
            let lines = try? JSONDecoder().decode([String].self, from: data), lines.count == 2
        {
            return ClientKey(privateKey: lines[0], publicKey: lines[1])
        }
        // Any other failure is no reason to replace a key machines trust.
        guard status == errSecItemNotFound else {
            throw NSError(domain: NSOSStatusErrorDomain, code: Int(status))
        }
        let key = try generateClientKey(comment: "mGliff-\(UIDevice.current.model)")
        let item: [CFString: Any] = [
            kSecValueData: try JSONEncoder().encode([key.privateKey, key.publicKey]),
            kSecAttrAccessible: kSecAttrAccessibleWhenUnlockedThisDeviceOnly,
        ]
        let added = SecItemAdd(query.merging(item) { $1 } as CFDictionary, nil)
        guard added == errSecSuccess else {
            throw NSError(domain: NSOSStatusErrorDomain, code: Int(added))
        }
        return key
    }
}
