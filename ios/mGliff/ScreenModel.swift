import CoreGraphics
import Metal
import QuartzCore

/// The computer's screen as it is drawn: its last picture, its pointer, and
/// where on the view they go. Pictures come from the decoder's thread and
/// touches from the main one; drawing has a queue of its own.
final class ScreenModel: @unchecked Sendable {
    private let renderer: VideoRenderer
    private let queue = DispatchQueue(label: "draw", qos: .userInteractive)
    private let lock = NSLock()

    // Under `lock`.
    private var pending: Picture?
    private var drawing = false
    private var redraw = false
    private var geometry = Geometry()
    private var cursor = Cursor()
    private var drawn = 0
    private var dropped = 0
    private var gaps = Gaps()

    // On `queue`.
    private var layer: CAMetalLayer?
    private var cursorImage: CursorImage?
    private var cursorTexture: MTLTexture?
    private var arrowScale = 0.0

    struct Cursor {
        /// None is the arrow this device draws itself.
        var image: CursorImage?
        var changed = true
        var position = CGPoint.zero
        var visible = false
        /// When this device last moved it.
        var movedHere = 0.0
    }

    /// How long the screen went without a new picture.
    struct Gaps {
        var last = 0.0
        var longest = 0.0
    }

    init?() {
        guard let renderer = VideoRenderer() else { return nil }
        self.renderer = renderer
    }

    var device: MTLDevice { renderer.device }

    func attach(_ layer: CAMetalLayer?) {
        queue.async { self.layer = layer }
        invalidate()
    }

    func show(_ picture: Picture) {
        lock.withLock {
            if pending != nil { dropped += 1 }
            pending = picture
            geometry.video = CGSize(width: Int(picture.info.width), height: Int(picture.info.height))
            geometry.picture = CGSize(
                width: Int(picture.info.viewWidth), height: Int(picture.info.viewHeight))
            geometry.scale = picture.info.scale
        }
        invalidate()
    }

    func setCursor(_ image: CursorImage?) {
        lock.withLock {
            cursor.image = image
            cursor.changed = true
        }
        invalidate()
    }

    /// The pointer follows this device's own input at once. What the computer
    /// says about it is a round trip old by then, so it waits its turn.
    func moveCursor(to position: CGPoint, visible: Bool, local: Bool) {
        let now = CACurrentMediaTime()
        lock.withLock {
            if local {
                cursor.movedHere = now
                cursor.position = position
                cursor.visible = true
            } else {
                cursor.visible = visible
                if now - cursor.movedHere > 0.25 { cursor.position = position }
            }
        }
        invalidate()
    }

    /// Change where the picture is, and draw it there.
    @discardableResult
    func place<T>(_ change: (inout Geometry) -> T) -> T {
        let result = lock.withLock { change(&geometry) }
        invalidate()
        return result
    }

    var current: Geometry { lock.withLock { geometry } }

    /// See `Geometry.cover`.
    func cover(_ height: CGFloat) {
        let position = lock.withLock { cursor.position }
        place { $0.cover(height, showing: position) }
    }

    /// Pictures drawn and skipped, and the longest gap in ms, since last asked.
    func counters() -> String {
        lock.withLock {
            defer { (drawn, dropped, gaps.longest) = (0, 0, 0) }
            return "drawn \(drawn) dropped \(dropped) gap \(Int(gaps.longest * 1000)) ms"
        }
    }

    private func invalidate() {
        let start = lock.withLock {
            redraw = true
            defer { drawing = true }
            return !drawing
        }
        if start { queue.async { self.drawUntilCurrent() } }
    }

    private func drawUntilCurrent() {
        while true {
            let work: (Picture?, Geometry, Cursor)? = lock.withLock {
                guard redraw else {
                    drawing = false
                    return nil
                }
                defer {
                    redraw = false
                    pending = nil
                    cursor.changed = false
                }
                if pending != nil {
                    let now = CACurrentMediaTime()
                    if gaps.last > 0 { gaps.longest = max(gaps.longest, now - gaps.last) }
                    gaps.last = now
                    drawn += 1
                }
                return (pending, geometry, cursor)
            }
            guard let (picture, geometry, cursor) = work else { return }
            autoreleasepool { draw(picture, geometry, cursor) }
        }
    }

    private func draw(_ picture: Picture?, _ geometry: Geometry, _ cursor: Cursor) {
        let work = picture.flatMap(renderer.load)
        if cursor.changed || (cursor.image == nil && arrowScale != geometry.scale) {
            arrowScale = geometry.scale
            cursorImage = cursor.image ?? .arrow(scale: geometry.scale)
            cursorTexture = cursorImage.flatMap(renderer.texture)
        }
        guard let layer, layer.drawableSize.width > 1 else {
            work?.commit()
            return
        }
        var pointer: Pointer?
        if cursor.visible, let cursorImage, let cursorTexture {
            pointer = Pointer(texture: cursorTexture, frame: geometry.frame(of: cursorImage, at: cursor.position))
        }
        renderer.draw(on: layer, at: geometry.placement, pointer: pointer, after: work)
    }

    /// The last picture, for tests.
    func snapshot() -> CGImage? {
        queue.sync {
            guard let image = renderer.image else { return nil }
            var bytes = [UInt8](repeating: 0, count: image.width * image.height * 4)
            image.getBytes(
                &bytes, bytesPerRow: image.width * 4,
                from: MTLRegionMake2D(0, 0, image.width, image.height), mipmapLevel: 0)
            let info = CGBitmapInfo.byteOrder32Little.rawValue | CGImageAlphaInfo.noneSkipFirst.rawValue
            return CGContext(
                data: &bytes, width: image.width, height: image.height, bitsPerComponent: 8,
                bytesPerRow: image.width * 4, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                bitmapInfo: info
            )?.makeImage()
        }
    }
}

/// Where the computer's screen is on the view, all in the view's pixels
/// unless it says otherwise.
struct Geometry: Equatable {
    var view = CGSize.zero
    /// How much of the view's bottom the on-screen keyboard takes.
    private(set) var covered: CGFloat = 0
    /// The video's own size, and the size the computer means it to have.
    var video = CGSize.zero
    var picture = CGSize.zero
    /// Video pixels per unit of the computer's coordinates.
    var scale = 1.0
    /// 1 shows the whole screen.
    private(set) var zoom: CGFloat = 1
    /// What is at the centre of the free part of the view, from 0 to 1 across
    /// the picture.
    private(set) var center = CGPoint(x: 0.5, y: 0.5)

    static let maxZoom: CGFloat = 6

    private var free: CGSize { CGSize(width: view.width, height: max(view.height - covered, 1)) }

    /// Whether some of the picture is out of sight.
    var canMove: Bool {
        let size = placement.size
        return size.width > free.width || size.height > free.height
    }

    private var fitted: CGSize {
        guard picture.width > 0, picture.height > 0 else { return .zero }
        let fit = min(view.width / picture.width, view.height / picture.height)
        // A picture that misses the view by a pixel or two is meant to fill it.
        return CGSize(width: snap(picture.width * fit, view.width), height: snap(picture.height * fit, view.height))
    }

    private func snap(_ length: CGFloat, _ full: CGFloat) -> CGFloat {
        abs(length - full) <= 2 ? full : length.rounded()
    }

    var placement: Placement {
        let size = CGSize(width: fitted.width * zoom, height: fitted.height * zoom)
        let origin = { (length: CGFloat, view: CGFloat, center: CGFloat) -> CGFloat in
            // Centred while it fits, and never past its own edge otherwise.
            length <= view ? ((view - length) / 2).rounded() : min(0, max(view - length, view / 2 - center * length))
        }
        return Placement(
            origin: CGPoint(
                x: origin(size.width, free.width, center.x), y: origin(size.height, free.height, center.y)),
            size: size)
    }

    /// The computer's coordinates for a point on the view, kept inside.
    func remote(_ point: CGPoint) -> CGPoint? {
        let p = placement
        guard p.size.width > 0, p.size.height > 0, scale > 0 else { return nil }
        let x = min(max((point.x - p.origin.x) / p.size.width, 0), 1) * video.width
        let y = min(max((point.y - p.origin.y) / p.size.height, 0), 1) * video.height
        return CGPoint(x: min(x, video.width - 1) / scale, y: min(y, video.height - 1) / scale)
    }

    /// Where a pointer image goes for a position in the computer's coordinates.
    func frame(of image: CursorImage, at position: CGPoint) -> CGRect {
        let p = placement
        let (sx, sy) = (p.size.width / max(video.width, 1), p.size.height / max(video.height, 1))
        return CGRect(
            x: p.origin.x + (position.x * scale - CGFloat(image.hotX)) * sx,
            y: p.origin.y + (position.y * scale - CGFloat(image.hotY)) * sy,
            width: CGFloat(image.width) * sx, height: CGFloat(image.height) * sy)
    }

    /// Zoom by `factor` keeping what is under `anchor` there, then move by
    /// `offset`.
    mutating func zoom(by factor: CGFloat, around anchor: CGPoint, offset: CGPoint) {
        let before = placement
        guard before.size.width > 0, before.size.height > 0 else { return }
        let at = CGPoint(
            x: (anchor.x - before.origin.x) / before.size.width,
            y: (anchor.y - before.origin.y) / before.size.height)
        zoom = min(max(zoom * factor, 1), Self.maxZoom)
        let size = CGSize(width: fitted.width * zoom, height: fitted.height * zoom)
        let clamp = { (center: CGFloat, view: CGFloat, length: CGFloat) -> CGFloat in
            let half = min(view / length / 2, 0.5)
            return min(max(center, half), 1 - half)
        }
        center = CGPoint(
            x: clamp(at.x + (free.width / 2 - anchor.x - offset.x) / size.width, free.width, size.width),
            y: clamp(at.y + (free.height / 2 - anchor.y - offset.y) / size.height, free.height, size.height))
    }

    /// Make room for the keyboard, keeping `position`, in the computer's
    /// coordinates, in sight.
    mutating func cover(_ height: CGFloat, showing position: CGPoint) {
        guard height != covered else { return }
        if height > covered, video.height > 0 {
            center.y = min(max(position.y * scale / video.height, 0), 1)
        }
        covered = height
        if height == 0, zoom == 1 { center.y = 0.5 }
    }

    mutating func resetZoom() {
        zoom = 1
        center = CGPoint(x: 0.5, y: 0.5)
    }
}

extension CursorImage {
    /// A plain arrow, for pointers the computer sends no picture of.
    static func arrow(scale: Double) -> CursorImage? {
        let scale = min(max(scale, 1), 4)
        let (width, height) = (Int(14 * scale), Int(21 * scale))
        var bytes = [UInt8](repeating: 0, count: width * height * 4)
        let info = CGBitmapInfo.byteOrder32Little.rawValue | CGImageAlphaInfo.premultipliedFirst.rawValue
        guard
            let context = CGContext(
                data: &bytes, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
                space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: info)
        else { return nil }
        context.translateBy(x: 0, y: CGFloat(height))
        context.scaleBy(x: scale, y: -scale)
        let outline: [(CGFloat, CGFloat)] = [
            (1, 1), (1, 16), (4.6, 12.8), (7, 18.6), (9.6, 17.5), (7.2, 11.8), (12, 11.6),
        ]
        context.addLines(between: outline.map { CGPoint(x: $0.0, y: $0.1) })
        context.closePath()
        context.setFillColor(gray: 0, alpha: 1)
        context.setStrokeColor(gray: 1, alpha: 1)
        context.setLineWidth(1.2)
        context.setLineJoin(.round)
        context.drawPath(using: .fillStroke)
        return CursorImage(
            width: UInt32(width), height: UInt32(height), hotX: Int32(scale), hotY: Int32(scale), bgra: Data(bytes))
    }
}
