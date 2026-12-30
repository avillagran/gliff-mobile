import SwiftUI
import UIKit

/// The computer's screen, with every way this device has to drive it.
struct ScreenView: UIViewRepresentable {
    let session: Session
    let keyboard: KeyboardModel

    func makeUIView(context: Context) -> ScreenUIView {
        ScreenUIView(session: session, keyboard: keyboard)
    }

    func updateUIView(_ view: ScreenUIView, context: Context) {}

    static func dismantleUIView(_ view: ScreenUIView, coordinator: ()) {
        view.detach()
    }
}

/// Linux's codes for the buttons of a mouse.
private enum Button: UInt32 {
    case left = 272
    case right = 273
    case middle = 274
}

/// What the keyboard panel and the screen share.
@MainActor
final class KeyboardModel: ObservableObject {
    /// The on-screen keyboard is up.
    @Published var shown = false { didSet { view?.showKeyboard(shown) } }
    /// Keys of the panel held for the next one.
    @Published var held: Set<UInt32> = []
    /// What covers the screen, by name, in the window's coordinates.
    var covers: [String: CGRect] = [:]
    weak var view: ScreenUIView?

    /// Type `code` with the held keys, and let go of those.
    func press(_ code: UInt32) {
        guard let gliff = view?.session.gliff else { return }
        let keys = held.sorted()
        held = []
        keys.forEach { gliff.key(keycode: $0, pressed: true) }
        gliff.key(keycode: code, pressed: true)
        gliff.key(keycode: code, pressed: false)
        keys.reversed().forEach { gliff.key(keycode: $0, pressed: false) }
    }

    func type(_ text: String) {
        guard !held.isEmpty, let key = usKey(text: text.lowercased()) else {
            held = []
            view?.session.gliff?.typeText(text: text)
            return
        }
        press(key.keycode)
    }
}

final class ScreenUIView: UIView, UIKeyInput, UIGestureRecognizerDelegate, UIPointerInteractionDelegate {
    override class var layerClass: AnyClass { CAMetalLayer.self }

    let session: Session
    private let keyboard: KeyboardModel
    private var screen: ScreenModel { session.screen }
    private var metal: CAMetalLayer { layer as! CAMetalLayer }

    init(session: Session, keyboard: KeyboardModel) {
        self.session = session
        self.keyboard = keyboard
        super.init(frame: .zero)
        keyboard.view = self
        isMultipleTouchEnabled = true
        backgroundColor = .black
        metal.device = screen.device
        metal.pixelFormat = .bgra8Unorm
        metal.framebufferOnly = true
        metal.isOpaque = true
        metal.colorspace = CGColorSpace(name: CGColorSpace.sRGB)
        screen.attach(metal)
        isAccessibilityElement = true
        accessibilityTraits = .allowsDirectInteraction
        accessibilityLabel = String(localized: "The computer’s screen")
        accessibilityIdentifier = "screen"
        addGestures()
        addInteraction(UIPointerInteraction(delegate: self))
        inputAssistantItem.leadingBarButtonGroups = []
        inputAssistantItem.trailingBarButtonGroups = []
        NotificationCenter.default.addObserver(
            self, selector: #selector(keyboardMoved), name: UIResponder.keyboardWillChangeFrameNotification,
            object: nil)
        NotificationCenter.default.addObserver(
            self, selector: #selector(keyboardHides), name: UIResponder.keyboardWillHideNotification, object: nil)
        for name in [UIApplication.willResignActiveNotification, UIScene.willDeactivateNotification] {
            NotificationCenter.default.addObserver(
                self, selector: #selector(releaseEverything), name: name, object: nil)
        }
    }

    /// The keyboard has a key of its own that puts it away.
    @objc private func keyboardHides() {
        if keyboard.shown { keyboard.shown = false }
    }

    @objc private func keyboardMoved(_ note: Notification) {
        guard let window, let end = note.userInfo?[UIResponder.keyboardFrameEndUserInfoKey] as? CGRect else { return }
        let frame = convert(window.convert(end, from: window.screen.coordinateSpace), from: window)
        let taken = keyboard.shown ? max(0, bounds.maxY - frame.minY) : 0
        // The row of keys sits on top of it.
        screen.cover(taken > 0 ? (taken + KeyRow.height) * metal.contentsScale : 0)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("not from a storyboard") }

    func detach() {
        releaseEverything()
        screen.attach(nil)
    }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        if window != nil { becomeFirstResponder() }
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        let scale = window?.screen.nativeScale ?? traitCollection.displayScale
        metal.contentsScale = scale
        let size = CGSize(width: (bounds.width * scale).rounded(), height: (bounds.height * scale).rounded())
        guard size.width > 1, size.height > 1 else { return }
        metal.drawableSize = size
        screen.place { $0.view = size }
        sendSize()
    }

    /// Ask for the size the picture is drawn at. Zoomed in, that is a larger
    /// picture, as far as the computer's screen has the detail.
    private func sendSize() {
        let geometry = screen.current
        let zoom = session.use == .control ? geometry.zoom : 1
        let longest = max(geometry.view.width, geometry.view.height)
        let factor = min(zoom, 4096 / longest)
        session.resize(
            width: geometry.view.width * factor, height: geometry.view.height * factor,
            scale: metal.contentsScale)
    }

    // MARK: Pointer

    /// The controls over the picture are drawn by SwiftUI and are no views
    /// of their own, so touches meant for them would end up here.
    override func point(inside point: CGPoint, with event: UIEvent?) -> Bool {
        let at = convert(point, to: nil)
        return super.point(inside: point, with: event) && !keyboard.covers.values.contains { $0.contains(at) }
    }

    private var buttons: Set<UInt32> = []
    private var scrolled = false
    /// Omarchy slows its own trackpads down to less than half, because its
    /// terminals speed scrolling up. That setting does not reach input from
    /// another device.
    private static let scrollSpeed = 0.5

    private func pixels(_ point: CGPoint) -> CGPoint {
        CGPoint(x: point.x * metal.contentsScale, y: point.y * metal.contentsScale)
    }

    private func move(to point: CGPoint) {
        guard let gliff = session.gliff, let at = screen.current.remote(pixels(point)) else { return }
        gliff.pointerMoved(x: at.x, y: at.y)
        screen.moveCursor(to: at, visible: true, local: true)
    }

    private func press(_ button: Button, _ down: Bool) {
        guard down ? buttons.insert(button.rawValue).inserted : buttons.remove(button.rawValue) != nil
        else { return }
        session.gliff?.pointerButton(button: button.rawValue, pressed: down)
    }

    private func click(_ button: Button, at point: CGPoint) {
        move(to: point)
        press(button, true)
        press(button, false)
    }

    private func scroll(_ translation: CGPoint, ended: Bool) {
        // Content follows the fingers, so the wheel turns the other way.
        if translation != .zero {
            scrolled = true
            let speed = Self.scrollSpeed
            session.gliff?.scroll(dx: -translation.x * speed, dy: -translation.y * speed)
        }
        if ended, scrolled {
            scrolled = false
            session.gliff?.scrollEnded()
        }
    }

    /// The system's own pointer gives way to the computer's.
    func pointerInteraction(_: UIPointerInteraction, styleFor _: UIPointerRegion) -> UIPointerStyle? {
        session.gliff == nil ? nil : .hidden()
    }

    // MARK: Mouse, trackpad and Pencil, which press where they are

    private func isPointer(_ touch: UITouch) -> Bool {
        touch.type == .indirectPointer || touch.type == .pencil
    }

    private func follow(_ touches: Set<UITouch>, _ event: UIEvent?) {
        guard let touch = touches.first(where: isPointer) else { return }
        for step in event?.coalescedTouches(for: touch) ?? [touch] {
            move(to: step.preciseLocation(in: self))
        }
        guard touch.type == .indirectPointer else {
            press(.left, true)
            return
        }
        let mask = event?.buttonMask ?? .primary
        press(.left, mask.contains(.primary))
        press(.right, mask.contains(.secondary))
        press(.middle, mask.contains(.button(3)))
    }

    private func lift(_ touches: Set<UITouch>, _ event: UIEvent?) {
        guard let touch = touches.first(where: isPointer) else { return }
        move(to: touch.preciseLocation(in: self))
        releaseButtons()
    }

    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent?) {
        if !isFirstResponder { becomeFirstResponder() }
        follow(touches, event)
    }

    override func touchesMoved(_ touches: Set<UITouch>, with event: UIEvent?) {
        follow(touches, event)
    }

    override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent?) {
        lift(touches, event)
    }

    override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent?) {
        lift(touches, event)
    }

    // MARK: Fingers

    private func addGestures() {
        let hover = UIHoverGestureRecognizer(target: self, action: #selector(onHover))
        addGestureRecognizer(hover)

        let wheel = UIPanGestureRecognizer(target: self, action: #selector(onWheel))
        wheel.allowedScrollTypesMask = .all
        wheel.allowedTouchTypes = []
        addGestureRecognizer(wheel)

        let fingers = [NSNumber(value: UITouch.TouchType.direct.rawValue)]
        let add = { (gesture: UIGestureRecognizer) in
            gesture.allowedTouchTypes = fingers
            gesture.delegate = self
            self.addGestureRecognizer(gesture)
        }
        let tap = UITapGestureRecognizer(target: self, action: #selector(onTap))
        add(tap)
        let twoTap = UITapGestureRecognizer(target: self, action: #selector(onTwoFingerTap))
        twoTap.numberOfTouchesRequired = 2
        add(twoTap)
        let threeTap = UITapGestureRecognizer(target: self, action: #selector(onThreeFingerTap))
        threeTap.numberOfTouchesRequired = 3
        add(threeTap)
        let hold = UILongPressGestureRecognizer(target: self, action: #selector(onHold))
        hold.minimumPressDuration = 0.35
        add(hold)
        let pan = UIPanGestureRecognizer(target: self, action: #selector(onPan))
        pan.maximumNumberOfTouches = 1
        add(pan)
        // One recognizer for two fingers: they scroll, or zoom once they part.
        add(pinch)
        let twoPan = UIPanGestureRecognizer(target: self, action: #selector(onTwoFingerPan))
        twoPan.minimumNumberOfTouches = 2
        twoPan.maximumNumberOfTouches = 2
        add(twoPan)
        self.twoPan = twoPan
    }

    private lazy var pinch = UIPinchGestureRecognizer(target: self, action: #selector(onPinch))
    private weak var twoPan: UIPanGestureRecognizer?
    private var lastTap = (at: CGPoint.zero, time: 0.0)
    private var zooming = false

    func gestureRecognizer(
        _ a: UIGestureRecognizer, shouldRecognizeSimultaneouslyWith b: UIGestureRecognizer
    ) -> Bool {
        (a === pinch && b === twoPan) || (a === twoPan && b === pinch)
    }

    @objc private func onHover(_ gesture: UIHoverGestureRecognizer) {
        guard gesture.state == .began || gesture.state == .changed else { return }
        move(to: gesture.location(in: self))
    }

    @objc private func onWheel(_ gesture: UIPanGestureRecognizer) {
        let step = gesture.translation(in: self)
        gesture.setTranslation(.zero, in: self)
        scroll(step, ended: gesture.isOver)
    }

    @objc private func onTap(_ gesture: UITapGestureRecognizer) {
        var at = gesture.location(in: self)
        let now = CACurrentMediaTime()
        // The second tap of a double click counts where the first one was.
        if now - lastTap.time < 0.4, hypot(at.x - lastTap.at.x, at.y - lastTap.at.y) < 30 { at = lastTap.at }
        lastTap = (at, now)
        click(.left, at: at)
    }

    @objc private func onTwoFingerTap(_ gesture: UITapGestureRecognizer) {
        click(.right, at: gesture.location(in: self))
    }

    @objc private func onThreeFingerTap(_ gesture: UITapGestureRecognizer) {
        click(.middle, at: gesture.location(in: self))
    }

    /// Hold, then drag, as with a button down.
    @objc private func onHold(_ gesture: UILongPressGestureRecognizer) {
        move(to: gesture.location(in: self))
        if gesture.state == .began {
            UIImpactFeedbackGenerator(style: .medium).impactOccurred()
            press(.left, true)
        } else if gesture.isOver {
            press(.left, false)
        }
    }

    @objc private func onPan(_ gesture: UIPanGestureRecognizer) {
        if gesture.state == .began { move(to: gesture.location(in: self)) }
        let step = gesture.translation(in: self)
        gesture.setTranslation(.zero, in: self)
        scroll(step, ended: gesture.isOver)
    }

    @objc private func onTwoFingerPan(_ gesture: UIPanGestureRecognizer) {
        let step = gesture.translation(in: self)
        gesture.setTranslation(.zero, in: self)
        if zooming || screen.current.canMove {
            screen.place { $0.zoom(by: 1, around: .zero, offset: pixels(step)) }
        } else {
            if gesture.state == .began { move(to: gesture.location(in: self)) }
            scroll(step, ended: gesture.isOver)
        }
    }

    @objc private func onPinch(_ gesture: UIPinchGestureRecognizer) {
        switch gesture.state {
        case .began, .changed:
            // Two fingers that scroll never keep quite the same distance.
            if !zooming {
                guard abs(gesture.scale - 1) > 0.08 else { return }
                zooming = true
                gesture.scale = 1
            }
            let (factor, anchor) = (gesture.scale, pixels(gesture.location(in: self)))
            gesture.scale = 1
            screen.place { $0.zoom(by: factor, around: anchor, offset: .zero) }
        default:
            guard zooming else { return }
            zooming = false
            screen.place { if $0.zoom < 1.05 { $0.resetZoom() } }
            sendSize()
        }
    }

    // MARK: Keyboard

    override var canBecomeFirstResponder: Bool { true }
    var hasText: Bool { true }
    var autocorrectionType: UITextAutocorrectionType = .no
    var autocapitalizationType: UITextAutocapitalizationType = .none
    var spellCheckingType: UITextSpellCheckingType = .no
    var smartQuotesType: UITextSmartQuotesType = .no
    var smartDashesType: UITextSmartDashesType = .no
    var smartInsertDeleteType: UITextSmartInsertDeleteType = .no

    /// An empty view in the keyboard's place keeps it away while this view
    /// still gets the keys of a real one.
    private let noKeyboard = UIView()
    override var inputView: UIView? { keyboard.shown ? nil : noKeyboard }

    func showKeyboard(_: Bool) {
        if !isFirstResponder { becomeFirstResponder() }
        reloadInputViews()
    }

    override func resignFirstResponder() -> Bool {
        releaseEverything()
        return super.resignFirstResponder()
    }

    func insertText(_ text: String) {
        composing = false
        keyboard.type(text)
    }

    func deleteBackward() {
        keyboard.press(14)
    }

    /// The hardware keys that are down, and the code each was sent as.
    private var keys: [UIKeyboardHIDUsage: UInt32] = [:]
    /// A dead key was pressed, and iOS holds the accent for the next letter.
    private var composing = false

    override func pressesBegan(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
        var system = Set<UIPress>()
        for press in presses {
            guard let key = press.key, session.gliff != nil else {
                system.insert(press)
                continue
            }
            if let code = code(for: key) {
                keys[key.keyCode] = code
                session.gliff?.key(keycode: code, pressed: true)
            } else if key.isText {
                // It comes back as text, with any accent already on it.
                composing = true
                system.insert(press)
            }
        }
        if !system.isEmpty { super.pressesBegan(system, with: event) }
    }

    override func pressesEnded(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
        releaseKeys(presses)
        super.pressesEnded(presses, with: event)
    }

    override func pressesCancelled(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
        releaseKeys(presses)
        super.pressesCancelled(presses, with: event)
    }

    private func releaseKeys(_ presses: Set<UIPress>) {
        for press in presses {
            guard let key = press.key, let code = keys.removeValue(forKey: key.keyCode) else { continue }
            session.gliff?.key(keycode: code, pressed: false)
        }
    }

    /// The code to send for a key. None for one the computer, which reads
    /// codes as a US keyboard's, would take for something else.
    private func code(for key: UIKey) -> UInt32? {
        let code = hidKeyCode(usage: UInt32(key.keyCode.rawValue))
        switch key.keyCode {
        case .keyboardCapsLock, .keyboardRightAlt:
            // These only choose the character, which arrives as text.
            return nil
        default:
            guard key.isText else { return code }
        }
        // With Control, Command or the left Option it is a shortcut, named by
        // the letter on the key wherever the layout has it.
        let shortcut = [UIKeyboardHIDUsage.keyboardLeftControl, .keyboardRightControl, .keyboardLeftGUI,
            .keyboardRightGUI, .keyboardLeftAlt,
        ].contains { keys[$0] != nil }
        if shortcut { return usKey(text: key.charactersIgnoringModifiers.lowercased())?.keycode ?? code }
        guard !composing, let us = usKey(text: key.characters) else { return nil }
        return us.keycode == code && us.shift == key.modifierFlags.contains(.shift) ? code : nil
    }

    // MARK: Letting go

    private func releaseButtons() {
        for button in [Button.left, .right, .middle] { press(button, false) }
    }

    /// Nothing may stay pressed on the computer once this app stops hearing
    /// about it.
    @objc private func releaseEverything() {
        releaseButtons()
        keys.values.forEach { session.gliff?.key(keycode: $0, pressed: false) }
        keys = [:]
        composing = false
    }
}

extension UIGestureRecognizer {
    fileprivate var isOver: Bool { [.ended, .cancelled, .failed].contains(state) }
}

extension UIKey {
    /// Whether it types something, as arrows, F1, Return and Escape do not.
    fileprivate var isText: Bool {
        let first = charactersIgnoringModifiers.isEmpty ? characters : charactersIgnoringModifiers
        guard !first.hasPrefix("UIKeyInput"), !modifierOnly else { return false }
        // A dead key has no character of its own.
        guard let scalar = first.unicodeScalars.first else { return true }
        return scalar.value > 0x20 && scalar.value != 0x7F && !(0xF700...0xF8FF).contains(scalar.value)
    }

    private var modifierOnly: Bool {
        (UIKeyboardHIDUsage.keyboardLeftControl.rawValue...UIKeyboardHIDUsage.keyboardRightGUI.rawValue)
            .contains(keyCode.rawValue)
    }
}

extension View {
    /// Keep the computer's screen from taking the touches meant for this.
    func covers(_ keyboard: KeyboardModel, as name: String) -> some View {
        background {
            GeometryReader { place in
                let frame = place.frame(in: .global)
                Color.clear
                    .onAppear { keyboard.covers[name] = frame }
                    .onChange(of: frame) { keyboard.covers[name] = $1 }
                    .onDisappear { keyboard.covers[name] = nil }
            }
        }
    }
}
