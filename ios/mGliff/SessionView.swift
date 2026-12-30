import SwiftUI

/// The computer's screen, edge to edge, and what goes over it.
struct SessionView: View {
    @ObservedObject var session: Session
    let leave: () -> Void
    @StateObject private var keyboard = KeyboardModel()
    @State private var showStats = false
    @State private var showPanel = false
    @State private var password = ""

    var body: some View {
        ZStack(alignment: .top) {
            Color.black.ignoresSafeArea()
            ScreenView(session: session, keyboard: keyboard)
                .ignoresSafeArea()
            controls
            if session.state != .live { status }
        }
        .persistentSystemOverlays(.hidden)
        .defersSystemGestures(on: .all)
        .statusBarHidden()
        .preferredColorScheme(.dark)
    }

    // MARK: While it runs

    private var controls: some View {
        VStack(spacing: 8) {
            Button {
                showPanel.toggle()
            } label: {
                Image(systemName: showPanel ? "chevron.up" : "chevron.down")
                    .font(.footnote.bold())
                    .frame(width: 56, height: 22)
                    .background(.ultraThinMaterial, in: Capsule())
                    .padding([.horizontal, .bottom], 10)
                    .contentShape(Rectangle())
            }
            .opacity(showPanel ? 1 : 0.45)
            .covers(keyboard, as: "handle")
            .accessibilityLabel(showPanel ? "Hide controls" : "Show controls")
            if showPanel { panel.transition(.move(edge: .top).combined(with: .opacity)) }
            if showStats { statistics }
            Spacer()
            if keyboard.shown { KeyRow(keyboard: keyboard) }
        }
        .padding(.top, 4)
        .buttonStyle(.plain)
        .animation(.snappy(duration: 0.2), value: showPanel)
    }

    private var panel: some View {
        HStack(spacing: 18) {
            panelButton("Keyboard", "keyboard", on: keyboard.shown) { keyboard.shown.toggle() }
            PasteButton(payloadType: String.self) { texts in
                guard let text = texts.first else { return }
                Task { @MainActor in session.gliff?.setClipboardText(text: text) }
            }
            .labelStyle(.iconOnly)
            .buttonBorderShape(.capsule)
            .accessibilityHint("Sends the text you copied here to the computer’s clipboard")
            panelButton("Full color detail", "paintpalette", on: session.machine.fullColor) {
                session.setFullColor(!session.machine.fullColor)
            }
            panelButton("Statistics", "gauge.with.dots.needle.67percent", on: showStats) { showStats.toggle() }
            panelButton("Disconnect", "xmark.circle.fill", on: false, tint: .red, action: leave)
        }
        .padding(.horizontal, 18)
        .padding(.vertical, 10)
        .background(.regularMaterial, in: Capsule())
        .covers(keyboard, as: "panel")
    }

    private func panelButton(
        _ title: LocalizedStringKey, _ image: String, on: Bool, tint: Color = .accentColor,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            Label(title, systemImage: image)
                .labelStyle(.iconOnly)
                .font(.title3)
                .foregroundStyle(on || tint == .red ? AnyShapeStyle(tint) : AnyShapeStyle(.primary))
                .frame(width: 36, height: 36)
                .contentShape(Rectangle())
        }
    }

    private var statistics: some View {
        HStack(spacing: 14) {
            if let info = session.info { Text(verbatim: "\(info.width)×\(info.height)") }
            Text(verbatim: String(format: "%.0f fps", session.stats.fps))
            Text(verbatim: String(format: "%.1f Mbit/s", session.stats.mbit))
            Text(verbatim: String(format: "%.1f ms", session.decodeMs))
        }
        .font(.caption.monospacedDigit())
        .padding(.horizontal, 12)
        .padding(.vertical, 6)
        .background(.ultraThinMaterial, in: Capsule())
    }

    // MARK: Before and after

    private var status: some View {
        VStack(spacing: 18) {
            switch session.state {
            case .connecting, .paused:
                ProgressView()
                Text("Connecting to \(session.machine.title)…")
                Button("Cancel", action: leave)
            case .reconnecting:
                ProgressView()
                Text("Connection lost. Reconnecting…")
                Button("Disconnect", action: leave)
            case .ended(let reason):
                ending(reason)
            case .live:
                EmptyView()
            }
        }
        .multilineTextAlignment(.center)
        .buttonStyle(.bordered)
        .padding(28)
        .frame(maxWidth: 460)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 22))
        .covers(keyboard, as: "status")
        .padding()
        .frame(maxHeight: .infinity)
    }

    @ViewBuilder
    private func ending(_ reason: EndReason) -> some View {
        let name = session.machine.title
        switch reason {
        case .hostKeyUnknown(_, _, let fingerprint):
            title("Is this your computer?", "lock.shield")
            Text("This is the first time you connect to \(name) from here. Its key is:")
            Text(verbatim: fingerprint).font(.footnote.monospaced()).textSelection(.enabled)
            Text("Compare it with the key on the computer if you are not on your own network.")
                .font(.footnote).foregroundStyle(.secondary)
            choices("Trust and connect") { session.trustHostKey() }
        case .hostKeyChanged(_, _, let fingerprint):
            title("The key of \(name) has changed", "exclamationmark.shield")
            Text("That happens when the system is reinstalled, or when another computer is answering in its place. Go on only if you know why. The new key is:")
            Text(verbatim: fingerprint).font(.footnote.monospaced()).textSelection(.enabled)
            HStack {
                Button("Trust the new key", role: .destructive) { session.trustHostKey() }
                Button("Cancel", action: leave).buttonStyle(.borderedProminent)
            }
        case .loginRefused(let passwordAllowed):
            title("Sign in to \(name)", "key")
            if passwordAllowed {
                Text("Enter your password on that computer. It is used once, to add this device’s key, and it is not saved.")
                SecureField("Password", text: $password)
                    .textFieldStyle(.roundedBorder)
                    .textContentType(.password)
                    .onSubmit(signIn)
                choices("Sign in", action: signIn)
            } else {
                Text("That computer only accepts keys it knows. Add this line to its ~/.ssh/authorized_keys, or accept this device in Gliff there, and try again.")
                keyLine
                choices("Try again") { session.connect() }
            }
        case .serverMissing:
            title("Gliff is not installed on \(name)", "shippingbox")
            Text("Install Gliff on that computer and try again.")
            choices("Try again") { session.connect() }
        case .extraScreenUnsupported:
            title("\(name) cannot add a screen", "rectangle.on.rectangle.slash")
            Text("Extra screens need Omarchy on the computer. You can still control it.")
            Button("Back", action: leave).buttonStyle(.borderedProminent)
        case .endedByHost:
            title("The session was ended at the computer", "desktopcomputer")
            choices("Connect again") { session.connect() }
        case .unreachable(let message):
            title("\(name) does not answer", "wifi.exclamationmark")
            Text("Check that it is on and on the same network, and that mGliff may use the local network in Settings.")
            detail(message)
            choices("Try again") { session.connect() }
        case .incompatible(let message):
            title("The two versions of Gliff do not match", "arrow.triangle.2.circlepath")
            detail(message)
            Button("Back", action: leave).buttonStyle(.borderedProminent)
        case .failed(let message):
            title("The connection failed", "exclamationmark.triangle")
            detail(message)
            choices("Try again") { session.connect() }
        case .closed:
            title("Disconnected", "xmark.circle")
            choices("Connect again") { session.connect() }
        }
    }

    private func title(_ text: LocalizedStringKey, _ image: String) -> some View {
        VStack(spacing: 10) {
            Image(systemName: image).font(.largeTitle).foregroundStyle(.tint)
            Text(text).font(.title3.bold())
        }
    }

    private func detail(_ message: String) -> some View {
        Text(verbatim: message).font(.footnote).foregroundStyle(.secondary).textSelection(.enabled)
    }

    private func choices(_ go: LocalizedStringKey, action: @escaping () -> Void) -> some View {
        HStack {
            Button("Cancel", action: leave)
            Button(go, action: action).buttonStyle(.borderedProminent)
        }
    }

    @ViewBuilder
    private var keyLine: some View {
        if let key = try? DeviceKey.load().publicKey {
            Text(verbatim: key).font(.caption2.monospaced()).textSelection(.enabled)
            Button("Copy", systemImage: "doc.on.doc") { UIPasteboard.general.string = key }
        }
    }

    private func signIn() {
        guard !password.isEmpty else { return }
        session.connect(password: password)
        password = ""
    }
}

/// The keys an on-screen keyboard lacks.
struct KeyRow: View {
    static let height: CGFloat = 46
    @ObservedObject var keyboard: KeyboardModel

    var body: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 6) {
                key("esc", 1)
                key("tab", 15)
                hold("ctrl", 29)
                hold("alt", 56)
                hold("super", 125)
                hold("shift", 42)
                symbol("Left", "arrow.left", 105)
                symbol("Down", "arrow.down", 108)
                symbol("Up", "arrow.up", 103)
                symbol("Right", "arrow.right", 106)
                key("home", 102)
                key("end", 107)
                key("pgup", 104)
                key("pgdn", 109)
                key("del", 111)
            }
            .padding(.horizontal, 10)
            .frame(height: Self.height)
        }
        .background(.regularMaterial)
        .covers(keyboard, as: "keys")
    }

    private func key(_ name: String, _ code: UInt32) -> some View {
        Button { keyboard.press(code) } label: { cap(Text(verbatim: name)) }
    }

    private func symbol(_ name: LocalizedStringKey, _ image: String, _ code: UInt32) -> some View {
        Button { keyboard.press(code) } label: { cap(Image(systemName: image)) }
            .accessibilityLabel(Text(name))
    }

    /// Stays down for the next key.
    private func hold(_ name: String, _ code: UInt32) -> some View {
        let on = keyboard.held.contains(code)
        return Button {
            if keyboard.held.remove(code) == nil { keyboard.held.insert(code) }
        } label: {
            cap(Text(verbatim: name), on: on)
        }
        .accessibilityAddTraits(on ? .isSelected : [])
    }

    private func cap(_ content: some View, on: Bool = false) -> some View {
        content
            .font(.callout)
            .frame(minWidth: 40, minHeight: 34)
            .padding(.horizontal, 4)
            .background(on ? AnyShapeStyle(.tint) : AnyShapeStyle(.thinMaterial), in: RoundedRectangle(cornerRadius: 8))
            .contentShape(Rectangle())
    }
}
