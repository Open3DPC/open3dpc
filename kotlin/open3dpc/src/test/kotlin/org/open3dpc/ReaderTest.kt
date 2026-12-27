package org.open3dpc

import kotlinx.serialization.json.Json
import kotlinx.serialization.json.boolean
import kotlinx.serialization.json.int
import kotlinx.serialization.json.jsonArray
import kotlinx.serialization.json.jsonObject
import kotlinx.serialization.json.jsonPrimitive
import org.junit.Assert.assertArrayEquals
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertSame
import org.junit.Assert.assertTrue
import org.junit.Test
import java.io.File
import java.lang.management.ManagementFactory
import java.nio.ByteBuffer
import kotlin.math.cos
import kotlin.math.floor
import kotlin.math.hypot
import kotlin.math.sin

/** The whole path on images: proposals, registration, sampling, validation. */
class ReaderTest {
    private class Grey(val width: Int, val height: Int, val pixels: ByteArray) {
        fun frame() = Open3DPCFrame(pixels, width, height)

        /** Rotated about the centre on a white canvas. */
        fun turned(degrees: Double): Grey {
            if (degrees == 0.0) return this
            val a = Math.toRadians(degrees)
            val side = hypot(width.toDouble(), height.toDouble()).toInt() + 40
            val out = ByteArray(side * side) { -1 }
            for (y in 0 until side) for (x in 0 until side) {
                val dx = x - side / 2.0
                val dy = y - side / 2.0
                val sx = dx * cos(a) + dy * sin(a) + width / 2.0
                val sy = -dx * sin(a) + dy * cos(a) + height / 2.0
                val x0 = floor(sx).toInt()
                val y0 = floor(sy).toInt()
                if (x0 < 0 || y0 < 0 || x0 + 1 >= width || y0 + 1 >= height) continue
                val fx = sx - x0
                val fy = sy - y0
                fun p(px: Int, py: Int) = (pixels[py * width + px].toInt() and 255).toDouble()
                out[y * side + x] = swiftRound((p(x0, y0) * (1 - fx) + p(x0 + 1, y0) * fx) * (1 - fy) + (p(x0, y0 + 1) * (1 - fx) + p(x0 + 1, y0 + 1) * fx) * fy).toInt().toByte()
            }
            return Grey(side, side, out)
        }
        /** A bright screen or glare: a box blur [radius] pixels wide, lifted by [lift]. Dark parts come out thinner. */
        fun glared(radius: Int, lift: Int): Grey {
            val out = ByteArray(pixels.size)
            for (y in 0 until height) for (x in 0 until width) {
                var total = 0
                var count = 0
                for (sy in maxOf(0, y - radius)..minOf(height - 1, y + radius)) for (sx in maxOf(0, x - radius)..minOf(width - 1, x + radius)) {
                    total += pixels[sy * width + sx].toInt() and 255
                    count++
                }
                out[y * width + x] = minOf(255, (total + count / 2) / count + lift).toByte()
            }
            return Grey(width, height, out)
        }
        fun quarter() = Grey(height, width, ByteArray(pixels.size).also { for (y in 0 until height) for (x in 0 until width) it[x * height + height - 1 - y] = pixels[y * width + x] })
    }
    private class Fixture(val file: String, val payload: String, val rows: Int, val columns: Int, val mirrored: Boolean, val image: Grey)

    private val fixtures = fixturesOf("manifest.json")
    private fun fixturesOf(manifest: String) = Json.parseToJsonElement(File(specification, "fixtures/$manifest").readText()).jsonArray.map { it.jsonObject }.map { f ->
        val name = f.getValue("file").jsonPrimitive.content
        val data = File(specification, "fixtures/$name").readBytes()
        val ends = data.indices.filter { data[it] == 10.toByte() }.take(3)
        val (w, h) = String(data, ends[0] + 1, ends[1] - ends[0] - 1).split(" ").map(String::toInt)
        Fixture(name, f.getValue("payload").jsonPrimitive.content, f.getValue("h").jsonPrimitive.int, f.getValue("w").jsonPrimitive.int,
            f["mirrored"]?.jsonPrimitive?.boolean == true, Grey(w, h, data.copyOfRange(ends[2] + 1, data.size)))
    }
    private fun fixture(name: String) = fixtures.first { it.file == "$name.pgm" }

    /** The exact construction of spec/v2.md §3, [module] pixels per cell, one module of margin. */
    private fun drawn(payload: String, h: Int, w: Int, module: Int) = drawn(Open3DPC.encode(payload, h, w), module)
    private fun drawn(matrix: List<String>, module: Int): Grey {
        val code = ReferenceRaster.render(matrix, module)
        val width = code.width + 2 * module
        val height = code.height + 2 * module
        val out = ByteArray(width * height) { -1 }
        for (y in 0 until code.height) for (x in 0 until code.width) out[(y + module) * width + x + module] = code.rgba[(y * code.width + x) * 4]
        return Grey(width, height, out)
    }

    /** Told the shape, the reader takes the module from the frame itself, so glare cannot make a row of dark cells one row longer. */
    @Test fun acceptedShapesGiveTheModuleSoGlareCannotChangeTheShape() {
        var plain = 0
        var hinted = 0
        for ((payload, h, w) in listOf(Triple("1".repeat(14), 2, 11), Triple("1".repeat(14), 3, 7), Triple("1".repeat(14), 2, 9), Triple("10011100001111", 4, 5))) {
            for (module in listOf(6, 10)) for ((radius, lift) in listOf(1 to 40, 1 to 110, 3 to 40, 3 to 110)) {
                val frame = drawn(payload, h, w, module).glared(radius, lift).frame()
                val found = Open3DPCReader(geometries = setOf(Open3DPCGeometry(h, w))).read(frame)
                assertTrue("$h×$w at $module, glare $radius/$lift: $found", found.all { it.bits == payload && it.rows == h && it.columns == w })
                if (found.isNotEmpty()) hinted++
                if (Open3DPCReader().read(frame).any { it.bits == payload && it.rows == h && it.columns == w }) plain++
            }
        }
        println("glare: $hinted of 32 read with the shape, $plain without")
        assertTrue("$hinted with the shape, $plain without", hinted >= plain)
    }

    /** A shape one row or column off is the likeliest wrong guess: told only that one, the reader reads nothing. */
    @Test fun aShapeTheCodeDoesNotHaveIsNeverForcedOnIt() {
        for ((payload, h, w) in listOf(Triple("10011100001111", 4, 5), Triple("1".repeat(14), 2, 9), Triple("1".repeat(14), 3, 7))) {
            for ((dh, dw) in listOf(1 to 0, -1 to 0, 0 to 1, 0 to -1)) for ((radius, lift) in listOf(0 to 0, 2 to 80)) {
                var picture = drawn(payload, h, w, 8)
                if (radius > 0) picture = picture.glared(radius, lift)
                val found = Open3DPCReader(geometries = setOf(Open3DPCGeometry(h + dh, w + dw))).read(picture.turned(20.0).frame())
                assertEquals("$h×$w told ${h + dh}×${w + dw}, glare $radius", 0, found.size)
            }
        }
    }

    /** Every picture the generator drew, at seven angles and four turns; a wrong payload is never allowed. */
    @Test fun generatedCodesRead() {
        assertEquals(10, fixtures.size)
        for (f in fixtures) {
            var image = f.image
            for (turn in 0 until 4) {
                var read = 0
                for (angle in listOf(0.0, 3.0, 5.0, 8.0, 12.0, 20.0, 33.0)) {
                    val found = Open3DPCReader().read(image.turned(angle).frame())
                    assertTrue("${f.file} $angle $found", found.all { it.bits == f.payload && it.rows == f.rows && it.columns == f.columns })
                    if (found.size == 1) read++
                }
                println("read ${f.file} turn ${turn * 90}: $read of 7")
                if (f.rows > 2) assertTrue("${f.file} turn ${turn * 90}: $read of 7", read >= 4)
                image = image.quarter()
            }
        }
    }

    /** Two-sided codes from the front and from behind; a wrong payload or side is never allowed. */
    @Test fun twoSidedCodesReadFromBothSides() {
        val pictures = fixturesOf("manifest-v3.json")
        assertEquals(16, pictures.size)
        for (f in pictures) {
            var image = f.image
            var read = 0
            for (turn in 0 until 4) {
                for (angle in listOf(0.0, 3.0, 5.0, 8.0, 12.0, 20.0, 33.0)) {
                    val found = Open3DPCReader(requireTwoSided = true).read(image.turned(angle).frame())
                    assertTrue("${f.file} $turn $angle $found", found.all { it.bits == f.payload && it.rows == f.rows && it.columns == f.columns && it.twoSided && it.mirrored == f.mirrored })
                    read += found.size
                }
                image = image.quarter()
            }
            println("read ${f.file}: $read of 28")
            assertTrue("${f.file}: $read of 28", read >= 25)
        }
    }

    @Test fun twoSidedCodesReadUnderGlare() {
        var read = 0
        var total = 0
        for (f in fixturesOf("manifest-v3.json")) for ((radius, lift) in listOf(2 to 40, 4 to 40, 4 to 80)) {
            val found = Open3DPCReader().read(f.image.turned(15.0).glared(radius, lift).frame())
            assertTrue("${f.file} $radius/$lift $found", found.all { it.bits == f.payload && it.rows == f.rows && it.columns == f.columns && it.twoSided && it.mirrored == f.mirrored })
            read += found.size
            total++
        }
        println("two-sided under glare: $read of $total")
        assertTrue("$read of $total", read >= total * 0.8)
    }

    @Test fun anOrdinaryCodeIsNotTwoSided() {
        val frame = fixture("number-4242-4x6").image.turned(8.0).frame()
        assertEquals(listOf(false to false), Open3DPCReader().read(frame).map { it.twoSided to it.mirrored })
        assertEquals(0, Open3DPCReader(requireTwoSided = true).read(frame).size)
    }

    private fun nv12(raster: ReferenceRaster): Open3DPCFrame {
        val width = raster.width and 1.inv()
        val height = raster.height and 1.inv()
        val luma = ByteArray(width * height)
        val chroma = ByteArray(width * (height / 2)) { -128 }
        for (y in 0 until height) for (x in 0 until width) luma[y * width + x] = raster.rgba[(y * raster.width + x) * 4]
        return Open3DPCFrame(luma, width, height, width, chroma)
    }

    private fun read(pose: PlanePose, pair: MaterialPair): Int = testCodes().count { code ->
        val (frame, _) = ReferenceRaster.render(code.matrix, 20, pair = pair).projected(pose, margin = 1.2, canvas = pair.background[0].toByte())
        Open3DPCReader().read(nv12(frame)).map { it.bits } == listOf(code.payload)
    }

    @Test fun fortyCodesReadInPerspective() {
        assertEquals(40, read(PlanePose(), MaterialPair.DarkOnLight))
        assertEquals(40, read(PlanePose(20.0, roll = 12.0), MaterialPair.DarkOnLight))
        assertEquals(40, read(PlanePose(pitch = 30.0), MaterialPair.DarkOnLight))
        assertEquals(40, read(PlanePose(10.0), MaterialPair.LightOnDark))
    }

    @Test fun optionsRefuseOtherLengthsAndShapes() {
        val image = fixture("number-9999-6x4").image.turned(8.0).frame()
        fun count(reader: Open3DPCReader) = reader.read(image).size
        assertEquals(1, count(Open3DPCReader()))
        assertEquals(1, count(Open3DPCReader(payloadLengths = setOf(14))))
        assertEquals(0, count(Open3DPCReader(payloadLengths = setOf(9, 13))))
        assertEquals(1, count(Open3DPCReader(geometries = setOf(Open3DPCGeometry(6, 4)))))
        assertEquals(0, count(Open3DPCReader(geometries = setOf(Open3DPCGeometry(4, 6)))))
    }

    @Test fun eachShapeHasItsOwnLengths() {
        val label = Open3DPCGeometry(3, 5)
        val number = Open3DPCGeometry(4, 6)
        fun read(lengths: Map<Open3DPCGeometry, Set<Int>>, name: String, twoSided: Boolean = false) =
            Open3DPCReader(lengths, twoSided).read(fixture(name).image.turned(8.0).frame()).map { it.bits }
        val own = mapOf(label to setOf(9), number to setOf(14, 18))
        assertEquals(listOf("10011100001111"), read(own, "number-9999-4x6"))
        assertEquals(listOf("010011011"), read(own, "bits9-3x5"))
        assertEquals(emptyList<String>(), read(mapOf(label to setOf(14), number to setOf(9)), "number-9999-4x6"))
        assertEquals(emptyList<String>(), read(mapOf(label to setOf(14), number to setOf(9)), "bits9-3x5"))
        assertEquals(emptyList<String>(), read(mapOf(label to setOf(9)), "number-9999-4x6"))
        assertEquals(emptyList<String>(), read(own, "number-9999-4x6", twoSided = true))
    }

    @Test fun analyzeGivesTheCodesThatReadGives() {
        for (f in fixtures) {
            val frame = f.image.turned(8.0).frame()
            val seen = Open3DPCReader().analyze(frame)
            assertEquals(f.file, Open3DPCReader().read(frame), seen.mapNotNull { it.reading })
            for (code in seen.filter { it.isAccepted }) {
                assertEquals(Open3DPCStage.Validated to Open3DPCRejection.None, code.stage to code.rejection)
                assertEquals(code.corners to code.trackId, code.code!!.corners to code.code!!.trackId)
            }
        }
    }

    @Test fun aRefusalSaysWhy() {
        val frame = fixture("number-9999-4x6").image.turned(8.0).frame()
        val other = Open3DPCReader(payloadLengths = setOf(9)).analyze(frame).single { it.stage == Open3DPCStage.Validated }
        assertEquals("10011100001111", other.code?.bits)
        assertFalse(other.isAccepted)
        assertNull(other.reading)

        val block = Grey(400, 300, ByteArray(400 * 300) { if (it % 400 in 80 until 320 && it / 400 in 80 until 220) 17 else -1 })
        val refused = Open3DPCReader().analyze(block.frame())
        assertTrue(refused.isNotEmpty() && refused.all { it.stage == Open3DPCStage.Frame && it.rejection != Open3DPCRejection.None && it.detail.isNotEmpty() && it.code == null })

        val changed = Open3DPC.encode("10011100001111", 4, 6).toMutableList()
        changed[1] = (if (changed[1][0] == '1') "0" else "1") + changed[1].drop(1)
        val seen = Open3DPCReader().analyze(drawn(changed, 24).turned(8.0).frame())
        assertTrue("${seen.map { it.stage to it.detail }}", seen.any { it.stage == Open3DPCStage.Crc && it.rejection == Open3DPCRejection.None && it.code == null })
    }

    @Test fun theRegionOfInterestBoundsTheSearch() {
        val frame = fixture("bits9-3x5").image.frame()
        assertEquals(1, Open3DPCReader().read(frame).size)
        assertEquals(0, Open3DPCReader().read(frame, FrameRect(0f, 0f, 60f, frame.height.toFloat())).size)
    }

    @Test fun aTrackSurvivesFramesAndConfirms() {
        val frame = fixture("bits9-3x5").image.frame()
        val reader = Open3DPCReader()
        val stabilizer = Open3DPCStabilizer()
        assertEquals(null, stabilizer.observe(reader.read(frame), 1000))
        assertEquals("010011011", stabilizer.observe(reader.read(frame), 1100)?.bits)
    }

    @Test fun nothingReadsFromABlankImageOrABlankMatrix() {
        assertEquals(0, Open3DPCReader().read(Open3DPCFrame(ByteArray(640 * 360) { -1 }, 640, 360)).size)
        assertEquals(0, Open3DPCReader().read(Open3DPCFrame(ByteArray(64), 8, 8)).size)
        val blank = listOf("O00000", "000000", "000000", "000000")
        val (frame, _) = ReferenceRaster.render(blank, 20).projected(PlanePose(), margin = 1.2)
        assertEquals(0, Open3DPCReader().read(nv12(frame)).size)
    }

    @Test fun planesCopyWithTheirStrides() {
        val y = ByteBuffer.wrap(ByteArray(24) { it.toByte() })
        val semiPlanar = ByteBuffer.wrap(byteArrayOf(10, 20, 11, 21, 0, 0, 12, 22, 13, 23, 0))
        val v = semiPlanar.duplicate().also { it.position(1) }.slice()
        val frame = Open3DPCFrame.fromYuv420(4, 4, y, 6, semiPlanar, v, 6, 2)
        assertArrayEquals(byteArrayOf(0, 1, 2, 3, 6, 7, 8, 9, 12, 13, 14, 15, 18, 19, 20, 21), frame.luma)
        assertArrayEquals(byteArrayOf(10, 20, 11, 21, 12, 22, 13, 23), frame.chroma)
        val planar = Open3DPCFrame.fromYuv420(4, 4, y, 6, ByteBuffer.wrap(byteArrayOf(1, 2, 3, 4)), ByteBuffer.wrap(byteArrayOf(5, 6, 7, 8)), 2, 1)
        assertArrayEquals(byteArrayOf(1, 5, 2, 6, 3, 7, 4, 8), planar.chroma)
    }

    /** One buffer for all frames: the same frame, new contents, and no memory taken for it. */
    @Test fun aFrameBufferIsFilledWithoutAllocating() {
        val y = ByteBuffer.allocateDirect(640 * 480).also { for (i in 0 until it.capacity()) it.put(i, (i * 7).toByte()) }
        val u = ByteBuffer.allocateDirect(640 * 240)
        val v = u.duplicate().also { it.position(1) }.slice()
        y.position(5)
        val buffer = Open3DPCFrameBuffer()
        val first = buffer.fill(320, 240, y, 640, u, v, 640, 2)
        assertEquals(5, y.position())
        val fresh = Open3DPCFrame.fromYuv420(320, 240, y, 640, u, v, 640, 2)
        assertArrayEquals(fresh.luma, first.luma)
        assertArrayEquals(fresh.chroma, first.chroma)

        y.put(640, 99)
        val second = buffer.fill(320, 240, y, 640, u, v, 640, 2)
        assertSame(first, second)
        assertEquals(99.toByte(), second.luma[320])
        val threads = ManagementFactory.getThreadMXBean() as com.sun.management.ThreadMXBean
        fun allocated() = threads.currentThreadAllocatedBytes
        allocated()
        val before = allocated()
        val idle = allocated() - before
        val start = allocated()
        repeat(20) { buffer.fill(320, 240, y, 640, u, v, 640, 2) }
        val taken = allocated() - start - idle
        assertTrue("$taken bytes for 20 frames", taken < 1000)

        val other = buffer.fill(160, 120, y, 640, u, v, 640, 2)
        assertEquals(160 to 120, other.width to other.height)
    }

    /** A dark data row or column is as long as a side of the frame and must not be taken for one. */
    @Test fun dataRowsAreNotFrameSides() {
        for ((rows, columns) in listOf(4 to 6, 6 to 4, 3 to 7, 5 to 5, 4 to 5)) for (number in 1..9999 step 37) {
            val payload = number.toString(2).padStart(14, '0')
            val code = ReferenceRaster.render(Open3DPC.encode(payload, rows, columns), 24)
            val pad = 12
            val width = code.width + 2 * pad
            val height = code.height + 2 * pad
            val pixels = ByteArray(width * height * 4) { -1 }
            for (y in 0 until code.height) System.arraycopy(code.rgba, y * code.width * 4, pixels, ((y + pad) * width + pad) * 4, code.width * 4)
            assertEquals("$number on $rows x $columns", payload, LatticeSampler.analyze(Raster(pixels, width, height, width * 4)).payload)
        }
    }
}
