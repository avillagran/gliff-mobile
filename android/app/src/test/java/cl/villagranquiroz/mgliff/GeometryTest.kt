package cl.villagranquiroz.mgliff

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

/** The same cases as the iPad app's. */
class GeometryTest {
    private fun geometry(view: Size, video: Size, scale: Double = 1.0) =
        Geometry(view = view, video = video, picture = video, scale = scale)

    private val square = Size(1000.0, 1000.0)

    @Test
    fun aPictureOfAnotherShapeIsCentred() {
        val g = geometry(Size(2360.0, 1640.0), Size(1920.0, 1080.0))
        assertEquals(Placement(0.0, 156.0, 2360.0, 1328.0), g.placement)
    }

    @Test
    fun aPointIsInTheComputersCoordinates() {
        val g = geometry(square, Size(2000.0, 1000.0), scale = 2.0)
        assertEquals(Point(500.0, 250.0), g.remote(500.0, 500.0))
        // Beside the picture counts as its edge.
        assertEquals(Point(0.0, 0.0), g.remote(-50.0, 0.0))
        assertEquals(Point(999.5, 499.5), g.remote(1000.0, 1000.0))
        assertEquals(Point(500.0, 500.0), g.local(Point(500.0, 250.0)))
    }

    @Test
    fun nothingToPointAtBeforeThereIsVideo() = assertNull(Geometry().remote(0.0, 0.0))

    @Test
    fun zoomKeepsWhatIsUnderTheFingers() {
        val g = geometry(square, square).zoomed(2.0, 300.0, 600.0, 0.0, 0.0)
        assertEquals(2.0, g.zoom, 0.0)
        val under = g.remote(300.0, 600.0)!!
        assertEquals(300.0, under.x, 0.01)
        assertEquals(600.0, under.y, 0.01)
    }

    @Test
    fun theKeyboardLeavesTheTypingInSight() {
        val g = geometry(square, square, scale = 2.0)
        assertFalse(g.canMove)
        val covered = g.covered(400.0, Point(0.0, 450.0))
        assertEquals(-400.0, covered.placement.y, 0.0)
        assertTrue(covered.canMove)
        assertEquals(g, covered.covered(0.0, Point(0.0, 0.0)))
    }

    @Test
    fun theViewStaysOnThePicture() {
        val g = geometry(square, square).zoomed(2.0, 0.0, 0.0, 5000.0, -5000.0)
        assertEquals(Placement(0.0, -1000.0, 2000.0, 2000.0), g.placement)
        val out = g.zoomed(0.1, 0.0, 0.0, 0.0, 0.0)
        assertEquals(Placement(0.0, 0.0, 1000.0, 1000.0), out.placement)
    }
}
