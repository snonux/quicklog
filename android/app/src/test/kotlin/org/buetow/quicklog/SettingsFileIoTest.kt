package org.buetow.quicklog

import java.io.ByteArrayInputStream
import java.io.IOException
import java.io.InputStream
import java.util.concurrent.CountDownLatch
import java.util.concurrent.Executors
import java.util.concurrent.TimeUnit
import org.junit.Assert.assertEquals
import org.junit.Assert.assertThrows
import org.junit.Assert.assertTrue
import org.junit.Test

class SettingsFileIoTest {
    @Test fun readsAFileWithinTheCap() {
        val text = "{\"quicklog\":\"ü\"}"
        assertEquals(text, readSettingsCapped(ByteArrayInputStream(text.toByteArray()), 64))
    }

    @Test fun readsAFileExactlyAtTheCap() {
        val text = "x".repeat(16)
        assertEquals(text, readSettingsCapped(ByteArrayInputStream(text.toByteArray()), 16))
    }

    @Test fun rejectsAFileOverTheCap() {
        val e = assertThrows(IOException::class.java) {
            readSettingsCapped(ByteArrayInputStream(ByteArray(17)), 16)
        }
        assertTrue(e.message!!, e.message!!.contains("too large"))
    }

    // An endless stream must fail after limit + 1 bytes, not fill the heap.
    @Test fun stopsReadingAnEndlessStreamPastTheCap() {
        var served = 0L
        val endless = object : InputStream() {
            override fun read(): Int { served++; return 'x'.code }
        }
        assertThrows(IOException::class.java) { readSettingsCapped(endless, 1024) }
        assertTrue("read $served bytes", served <= 1025)
    }

    @Test fun defaultCapIsAFewHundredKilobytes() {
        assertEquals(256 * 1024, MAX_SETTINGS_IMPORT_BYTES)
    }

    // Stand-in for the Android main looper: the slow provider call must run
    // elsewhere, and only the delivery may run on the "main" thread.
    @Test fun runsWorkOffTheMainThreadAndDeliversOnIt() {
        val main = Executors.newSingleThreadExecutor { Thread(it, "fake-main") }
        val io = Executors.newSingleThreadExecutor { Thread(it, "fake-io") }
        val done = CountDownLatch(1)
        var workThread = ""
        var deliverThread = ""
        var delivered: Result<String>? = null
        runOffMainThread(io, main, work = {
            workThread = Thread.currentThread().name
            "ok"
        }) {
            deliverThread = Thread.currentThread().name
            delivered = it
            done.countDown()
        }
        assertTrue(done.await(5, TimeUnit.SECONDS))
        assertEquals("fake-io", workThread)
        assertEquals("fake-main", deliverThread)
        assertEquals("ok", delivered!!.getOrThrow())
        main.shutdown()
        io.shutdown()
    }

    @Test fun deliversAFailureOnTheMainThread() {
        val main = Executors.newSingleThreadExecutor { Thread(it, "fake-main") }
        val io = Executors.newSingleThreadExecutor { Thread(it, "fake-io") }
        val done = CountDownLatch(1)
        var deliverThread = ""
        var delivered: Result<String>? = null
        runOffMainThread<String>(io, main, work = { throw IOException("provider gone") }) {
            deliverThread = Thread.currentThread().name
            delivered = it
            done.countDown()
        }
        assertTrue(done.await(5, TimeUnit.SECONDS))
        assertEquals("fake-main", deliverThread)
        assertEquals("provider gone", delivered!!.exceptionOrNull()!!.message)
        main.shutdown()
        io.shutdown()
    }
}
