import QuartzCore
import SwiftUI
import UIKit

/// One connection to a computer and what the screen shows of it.
@MainActor
final class Session: ObservableObject, Identifiable {
    enum State: Equatable {
        case connecting
        case live
        /// The link broke; trying again by itself.
        case reconnecting
        /// In the background, where iOS stops the app.
        case paused
        case ended(EndReason)
    }

    @Published private(set) var state = State.connecting
    @Published private(set) var stats = StreamStats(fps: 0, mbit: 0)
    @Published private(set) var decodeMs = 0.0
    @Published private(set) var info: StreamInfo?

    let use: Use
    private(set) var machine: Machine
    let screen: ScreenModel
    private let store: MachineStore
    private var connection: Connection?
    private var password: String?
    private var retries = 0
    private var retry: Task<Void, Never>?
    private var size: (width: UInt32, height: UInt32, scale: Float)?

    private var started = 0.0
    /// When the first attempt began that iOS did not let out.
    private var heldBack: Double?

    private static let maxRetries = 6

    init?(machine: Machine, use: Use, store: MachineStore) {
        guard let screen = ScreenModel() else { return nil }
        self.machine = machine
        self.use = use
        self.store = store
        self.screen = screen
    }

    var gliff: GliffSession? { state == .live ? connection?.gliff : nil }

    func connect(password: String? = nil) {
        if let password { self.password = password }
        retry?.cancel()
        connection?.close()
        guard let address = Address(machine.address) else {
            state = .ended(.failed(message: String(localized: "The address is not valid.")))
            return
        }
        let key: ClientKey
        do {
            key = try DeviceKey.load()
        } catch {
            state = .ended(.failed(message: error.localizedDescription))
            return
        }
        if state != .reconnecting { state = .connecting }
        let options = ConnectOptions(
            host: address.host, port: address.port, user: address.user, privateKey: key.privateKey,
            password: self.password, installPublicKey: self.password == nil ? nil : key.publicKey,
            knownHostKeys: machine.trustedKeys.map { KnownHostKey(port: $0.port, key: $0.key) },
            mode: use == .control ? .control(output: nil) : .extraScreen(side: machine.side.core),
            fullColor: machine.fullColor, lengthPrefixed: true, serverCommand: Self.serverCommand)
        let connection = Connection(screen: screen)
        connection.owner = self
        self.connection = connection
        started = CACurrentMediaTime()
        connection.start(options)
    }

    /// Accept the key the last attempt was shown, and go on.
    func trustHostKey() {
        guard case .ended(let reason) = state else { return }
        switch reason {
        case .hostKeyUnknown(let port, let key, _), .hostKeyChanged(let port, let key, _):
            let trusted = TrustedKey(port: port, key: key)
            machine.trustedKeys.removeAll { $0.port == port }
            machine.trustedKeys.append(trusted)
            store.trust(trusted, for: machine.id)
            connect()
        default:
            break
        }
    }

    func close() {
        retry?.cancel()
        connection?.close()
        connection = nil
    }

    func pause() {
        switch state {
        case .connecting, .live, .reconnecting:
            close()
            state = .paused
        case .paused, .ended:
            break
        }
    }

    func resume() {
        guard state == .paused else { return }
        retries = 0
        state = .reconnecting
        connect()
    }

    func setFullColor(_ on: Bool) {
        guard machine.fullColor != on else { return }
        machine.fullColor = on
        store.put(machine)
        state = .reconnecting
        connect()
    }

    /// The size to draw at, in pixels.
    func resize(width: CGFloat, height: CGFloat, scale: CGFloat) {
        let new = (width: UInt32(width), height: UInt32(height), scale: Float(scale))
        guard new.width > 1, new.height > 1, size.map({ $0 != new }) ?? true else { return }
        size = new
        sendSize()
    }

    private func sendSize() {
        guard let size else { return }
        gliff?.resize(width: size.width, height: size.height, scale: size.scale)
    }

    // MARK: What the connection tells

    fileprivate func onStream(_ info: StreamInfo, from connection: Connection) {
        guard connection === self.connection else { return }
        self.info = info
        if state != .live {
            state = .live
            retries = 0
            // It has done its work: from here on the key opens.
            password = nil
            sendSize()
        }
    }

    fileprivate func onStats(_ stats: StreamStats, decodeMs: Double, from connection: Connection) {
        guard connection === self.connection else { return }
        self.stats = stats
        self.decodeMs = decodeMs
    }

    fileprivate func onEnded(_ reason: EndReason, from connection: Connection) {
        guard connection === self.connection else { return }
        self.connection = nil
        if waitsForPermission(reason) {
            retry = Task { [weak self] in
                try? await Task.sleep(for: .seconds(1))
                if !Task.isCancelled { self?.connect() }
            }
            return
        }
        heldBack = nil
        // Only a link that worked is worth trying again on its own.
        let dropped = state == .live || state == .reconnecting
        switch reason {
        case .failed, .unreachable:
            guard dropped, retries < Self.maxRetries else { break }
            let wait = min(8, pow(2, Double(retries)) / 2)
            retries += 1
            state = .reconnecting
            retry = Task { [weak self] in
                try? await Task.sleep(for: .seconds(wait))
                if !Task.isCancelled { self?.connect() }
            }
            return
        default:
            break
        }
        password = nil
        state = .ended(reason)
    }

    /// While iOS asks whether this app may use the local network, it fails
    /// every connection at once, as if there were no route. A computer that is
    /// off takes seconds to fail.
    private func waitsForPermission(_ reason: EndReason) -> Bool {
        guard state == .connecting, case .unreachable(let message) = reason,
            message.contains("os error \(EHOSTUNREACH)")
        else { return false }
        let now = CACurrentMediaTime()
        guard now - started < 0.5 else { return false }
        let since = heldBack ?? now
        heldBack = since
        return now - since < 30
    }

    /// Another server to run, for tests.
    private static var serverCommand: String? {
        #if DEBUG
            UserDefaults.standard.string(forKey: "server")
        #else
            nil
        #endif
    }
}

extension ScreenSide {
    var core: Side {
        switch self {
        case .left: .left
        case .right: .right
        case .above: .above
        case .below: .below
        }
    }
}

/// Carries a connection's calls, which come on its own thread, to the screen
/// and the session.
private final class Connection: SessionListener, @unchecked Sendable {
    @MainActor weak var owner: Session?
    private(set) var gliff: GliffSession?
    private let screen: ScreenModel
    private let decoder = VideoDecoder()
    private let lock = NSLock()
    private var decodeSeconds = (total: 0.0, frames: 0)

    init(screen: ScreenModel) {
        self.screen = screen
    }

    @MainActor
    func start(_ options: ConnectOptions) {
        // Frames decode only after the session exists, but its first calls
        // may come before `connect` returns.
        lock.lock()
        defer { lock.unlock() }
        decoder.onPicture = { [weak self] id, picture, seconds in
            guard let self else { return }
            self.session?.frameDecoded(frameId: id)
            self.lock.withLock {
                self.decodeSeconds.total += seconds
                self.decodeSeconds.frames += 1
            }
            self.screen.show(picture)
        }
        decoder.onSkipped = { [weak self] in self?.session?.frameDecoded(frameId: $0) }
        decoder.onLost = { [weak self] in self?.session?.requestKeyframe() }
        gliff = GliffSession.connect(options: options, listener: self)
    }

    @MainActor
    func close() {
        gliff?.disconnect()
    }

    private var session: GliffSession? { lock.withLock { gliff } }

    private func tell(_ what: @escaping @MainActor (Session, Connection) -> Void) {
        DispatchQueue.main.async {
            MainActor.assumeIsolated {
                if let owner = self.owner { what(owner, self) }
            }
        }
    }

    func onLoggedIn(port: UInt16) {}

    func onStream(info: StreamInfo) {
        decoder.configure(info)
        tell { $0.onStream(info, from: $1) }
    }

    func onVideo(packet: VideoPacket) {
        decoder.decode(packet)
    }

    func onCursor(image: CursorImage?) {
        screen.setCursor(image)
    }

    func onCursorMoved(x: Double, y: Double, visible: Bool) {
        screen.moveCursor(to: CGPoint(x: x, y: y), visible: visible, local: false)
    }

    func onClipboardText(text: String) {
        DispatchQueue.main.async { UIPasteboard.general.string = text }
    }

    func onStats(stats: StreamStats) {
        let (total, frames) = lock.withLock {
            defer { decodeSeconds = (0, 0) }
            return decodeSeconds
        }
        let ms = frames == 0 ? 0 : total / Double(frames) * 1000
        #if DEBUG
            print(String(format: "stats %.1f fps %.2f Mbit/s decode %.2f ms", stats.fps, stats.mbit, ms),
                  screen.counters())
        #endif
        tell { $0.onStats(stats, decodeMs: ms, from: $1) }
    }

    func onEnded(reason: EndReason) {
        decoder.invalidate()
        #if DEBUG
            print("ended \(reason)")
        #endif
        tell { $0.onEnded(reason, from: $1) }
    }
}
