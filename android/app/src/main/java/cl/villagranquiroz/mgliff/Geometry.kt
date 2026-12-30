package cl.villagranquiroz.mgliff

import kotlin.math.abs
import kotlin.math.max
import kotlin.math.min
import kotlin.math.round

data class Point(val x: Double, val y: Double)

data class Size(val width: Double = 0.0, val height: Double = 0.0)

data class Placement(val x: Double, val y: Double, val width: Double, val height: Double)

/**
 * Where the computer's screen is on the view, all in the view's pixels unless
 * it says otherwise. The iPad app has the same in `ScreenModel.swift`.
 */
data class Geometry(
    val view: Size = Size(),
    /** How much of the view's bottom the on-screen keyboard takes. */
    val covered: Double = 0.0,
    /** The video's own size, and the size the computer means it to have. */
    val video: Size = Size(),
    val picture: Size = Size(),
    /** Video pixels per unit of the computer's coordinates. */
    val scale: Double = 1.0,
    /** 1 shows the whole screen. */
    val zoom: Double = 1.0,
    /** What is at the centre of the free part of the view, from 0 to 1 across the picture. */
    val center: Point = Point(0.5, 0.5),
) {
    private val free get() = Size(view.width, max(view.height - covered, 1.0))

    private val fitted: Size
        get() {
            if (picture.width <= 0 || picture.height <= 0) return Size()
            val fit = min(view.width / picture.width, view.height / picture.height)
            return Size(snap(picture.width * fit, view.width), snap(picture.height * fit, view.height))
        }

    /** A picture that misses the view by a pixel or two is meant to fill it. */
    private fun snap(length: Double, full: Double) = if (abs(length - full) <= 2) full else round(length)

    val placement: Placement
        get() {
            val size = Size(fitted.width * zoom, fitted.height * zoom)
            return Placement(
                origin(size.width, free.width, center.x),
                origin(size.height, free.height, center.y),
                size.width,
                size.height,
            )
        }

    /** Centred while it fits, and never past its own edge otherwise. */
    private fun origin(length: Double, view: Double, center: Double) =
        if (length <= view) round((view - length) / 2)
        else min(0.0, max(view - length, view / 2 - center * length))

    /** Whether some of the picture is out of sight. */
    val canMove get() = placement.width > free.width || placement.height > free.height

    /** The computer's coordinates for a point on the view, kept inside. */
    fun remote(x: Double, y: Double): Point? {
        val p = placement
        if (p.width <= 0 || p.height <= 0 || scale <= 0) return null
        val across = ((x - p.x) / p.width).coerceIn(0.0, 1.0) * video.width
        val down = ((y - p.y) / p.height).coerceIn(0.0, 1.0) * video.height
        return Point(min(across, video.width - 1) / scale, min(down, video.height - 1) / scale)
    }

    /** Where on the view a position in the computer's coordinates is. */
    fun local(position: Point): Point {
        val p = placement
        return Point(
            p.x + position.x * scale * p.width / max(video.width, 1.0),
            p.y + position.y * scale * p.height / max(video.height, 1.0),
        )
    }

    /** Zoom by [factor] keeping what is under the anchor there, then move by the offset. */
    fun zoomed(factor: Double, anchorX: Double, anchorY: Double, offsetX: Double, offsetY: Double): Geometry {
        val before = placement
        if (before.width <= 0 || before.height <= 0) return this
        val atX = (anchorX - before.x) / before.width
        val atY = (anchorY - before.y) / before.height
        val zoom = (zoom * factor).coerceIn(1.0, MAX_ZOOM)
        val size = Size(fitted.width * zoom, fitted.height * zoom)
        return copy(
            zoom = zoom,
            center = Point(
                inside(atX + (free.width / 2 - anchorX - offsetX) / size.width, free.width, size.width),
                inside(atY + (free.height / 2 - anchorY - offsetY) / size.height, free.height, size.height),
            ),
        )
    }

    private fun inside(center: Double, view: Double, length: Double): Double {
        val half = min(view / length / 2, 0.5)
        return center.coerceIn(half, 1 - half)
    }

    fun unzoomed() = copy(zoom = 1.0, center = Point(0.5, 0.5))

    /** Make room for the keyboard, keeping [position], in the computer's coordinates, in sight. */
    fun covered(height: Double, position: Point): Geometry {
        if (height == covered) return this
        var y = center.y
        if (height > covered && video.height > 0) y = (position.y * scale / video.height).coerceIn(0.0, 1.0)
        if (height == 0.0 && zoom == 1.0) y = 0.5
        return copy(covered = height, center = center.copy(y = y))
    }

    companion object {
        const val MAX_ZOOM = 6.0
    }
}
