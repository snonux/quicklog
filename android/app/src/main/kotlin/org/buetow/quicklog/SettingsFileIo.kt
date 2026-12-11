package org.buetow.quicklog

import java.io.IOException
import java.io.InputStream
import java.util.concurrent.Executor

// Android-free helpers for the settings export/import in MainActivity, kept
// here so plain JVM unit tests can pin them (SettingsFileIoTest).

/**
 * Largest settings file the import accepts. A real export is a few KB of
 * JSON; the cap only exists so that picking the wrong document (a video, a
 * huge log) fails with a message instead of exhausting the heap.
 */
internal const val MAX_SETTINGS_IMPORT_BYTES = 256 * 1024

/**
 * Reads [input] as UTF-8, failing with an [IOException] once it holds more
 * than [limit] bytes. At most `limit + 1` bytes are ever buffered, so an
 * oversized or endless stream is rejected without being read to the end.
 */
internal fun readSettingsCapped(input: InputStream, limit: Int = MAX_SETTINGS_IMPORT_BYTES): String {
    val buffer = ByteArray(limit + 1)
    var filled = 0
    while (filled < buffer.size) {
        val n = input.read(buffer, filled, buffer.size - filled)
        if (n < 0) break
        filled += n
    }
    if (filled > limit) {
        throw IOException(
            "The selected file is too large to be a Quicklog settings file " +
                "(limit ${limit / 1024} KB).",
        )
    }
    return String(buffer, 0, filled, Charsets.UTF_8)
}

/**
 * Runs [work] on [background] and hands its outcome to [deliver] on [main].
 *
 * Document providers may do network I/O when a document is opened (Drive
 * downloads it first), so that must never run on the UI thread, while
 * Flutter's MethodChannel.Result must be answered on it. Exceptions become
 * [Result.failure]; Errors are not caught and crash as they would anyway.
 */
internal fun <T> runOffMainThread(
    background: Executor,
    main: Executor,
    work: () -> T,
    deliver: (Result<T>) -> Unit,
) {
    background.execute {
        val outcome = try {
            Result.success(work())
        } catch (e: Exception) {
            Result.failure(e)
        }
        main.execute { deliver(outcome) }
    }
}
