package org.buetow.quicklog

import java.io.IOException
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Assert.fail
import org.junit.Test

class SafNoteWorkflowTest {
    private val note = "ql-260507-143045.md"

    private class FakeGateway : SafDocumentGateway {
        data class Record(var name: String, var text: String = "", var renameable: Boolean = true)
        val records = linkedMapOf<String, Record>()
        var nextId = 0
        var listCalls = 0
        var failWrite = false
        var shortWrite = false
        var failPublish = false
        var corruptPublished = false
        var alterBackupName = false
        var failBackupMetadata = false
        var rotateIdOnBackup = false
        var failNextList = false
        var listingError: String? = null
        var loading = false
        var failAfterMove = false
        override var recoverMovedRename = false
        var failBeforeMove = false
        var corruptFailedMove = false
        var duplicateFailedMove = false
        // Backup cleanup failures: the provider refuses (false) or throws.
        var refuseBackupDelete = false
        var throwOnBackupDelete = false
        // Staging failures: the provider creates a document it cannot rename,
        // or one under a different display name than requested.
        var createUnrenameable = false
        var createAlteredName = false
        var throwOnStageDelete = false

        fun add(name: String, text: String, renameable: Boolean = true): SafDocument {
            val id = (++nextId).toString()
            records[id] = Record(name, text, renameable)
            return SafDocument(id, name, renameable)
        }

        override fun list(): List<SafDocument> {
            listCalls++
            if (failNextList) {
                failNextList = false
                throw IOException("directory temporarily unavailable")
            }
            requireCompleteListing(loading, listingError)
            return records.map { (id, value) -> SafDocument(id, value.name, value.renameable) }
        }

        override fun create(name: String): SafDocument =
            add(if (createAlteredName) "$name (1)" else name, "", renameable = !createUnrenameable)

        override fun read(document: SafDocument): String =
            records[document.id]?.takeIf { it.name == document.name }?.text
                ?: throw java.io.FileNotFoundException()

        override fun write(document: SafDocument, text: String) {
            records[document.id]!!.text = if (failWrite || shortWrite) text.take(2) else text
            if (failWrite) throw IOException("short write")
        }

        override fun rename(document: SafDocument, name: String): SafDocument? {
            if (failBeforeMove) throw java.io.FileNotFoundException("not moved")
            if (failPublish && document.name.startsWith(".quicklog-pending-") && name.startsWith("ql-")) {
                return null
            }
            val record = records[document.id] ?: throw java.io.FileNotFoundException()
            record.name = if (alterBackupName && name.startsWith(".quicklog-backup-")) "$name-changed" else name
            if (corruptPublished && document.name.startsWith(".quicklog-pending-") && name.startsWith("ql-")) {
                record.text = record.text.take(2)
            }
            val returnedId = if (failAfterMove || (rotateIdOnBackup && name.startsWith(".quicklog-backup-"))) {
                records.remove(document.id)
                (++nextId).toString().also { records[it] = record }
            } else {
                document.id
            }
            if (failAfterMove) {
                if (corruptFailedMove) record.text = "corrupt"
                if (duplicateFailedMove) add(name, record.text)
                throw java.io.FileNotFoundException("old path is gone after rename")
            }
            if (failBackupMetadata && name.startsWith(".quicklog-backup-")) {
                if (rotateIdOnBackup) failNextList = true
                throw SafRenameOutcomeException(
                    SafDocument(returnedId, name, record.renameable),
                    "Post-rename metadata unavailable",
                    IOException("metadata failed"),
                )
            }
            return SafDocument(returnedId, record.name, record.renameable)
        }

        override fun delete(document: SafDocument): Boolean {
            if (document.name.startsWith(".quicklog-backup-")) {
                if (throwOnBackupDelete) throw IOException("provider IPC failed")
                if (refuseBackupDelete) return false
            }
            if (throwOnStageDelete && document.name.startsWith(".quicklog-pending-")) {
                throw IOException("provider IPC failed")
            }
            return records.remove(document.id) != null
        }

        fun textAt(name: String): String? = records.values.firstOrNull { it.name == name }?.text
    }

    private fun expectIo(block: () -> Unit) {
        try {
            block()
            fail("Expected IOException")
        } catch (_: IOException) {
            // Expected provider or recovery failure.
        }
    }

    /**
     * Pictures v0.4.0 saved next to the notes stay in the tree now that image
     * support is removed. Every workflow entry point must leave them alone:
     * not listed, not accepted as an id, not taken for a backup to restore,
     * and still there after the note linking them is edited and deleted.
     */
    @Test
    fun imageDocumentsLeftByV040AreNeverListedOrRemoved() {
        val provider = FakeGateway()
        val images = listOf(
            "ql-img-260507-143045-123.jpg",
            // Zero-byte, unknown type, and dressed up as Markdown.
            "ql-img-260507-143045-124.png",
            "ql-img-260507-143045-125.bmp",
            "ql-img-260507-143045-126.md",
            "ql-img-ql-260507-143045.md",
            // Shaped like an interrupted-edit backup, but not of a note.
            ".quicklog-backup-0a1b-ql-img-260507-143045-123.jpg",
        )
        images.forEach { provider.add(it, if (it.endsWith(".png")) "" else "bytes of $it") }
        // Providers de-duplicate nothing: two documents may share a name.
        // That is an error for notes only.
        provider.add(images.first(), "second copy")
        provider.add(note, "see ![](${images.first()})")
        val before = provider.records.values.filter { it.name != note }.map { it.name to it.text }
        fun leftovers() = provider.records.values.filter { it.name != note }.map { it.name to it.text }
        val workflow = SafNoteWorkflow(provider)

        assertEquals(listOf(note), workflow.list())
        assertEquals("see ![](${images.first()})", workflow.read(note))
        val listCallsBefore = provider.listCalls
        for (image in images) {
            for (action in listOf<(String) -> Unit>(
                { workflow.read(it) },
                { workflow.firstLine(it) },
                { workflow.create(it, "x") },
                { workflow.update(it, "x") },
                { workflow.delete(it) },
            )) {
                try {
                    action(image)
                    fail("Expected $image to be refused")
                } catch (_: IllegalArgumentException) {
                    // Refused by name, before the provider is touched.
                }
            }
        }
        assertEquals(listCallsBefore, provider.listCalls)
        assertEquals(before, leftovers())

        workflow.update(note, "edited")
        assertEquals("edited", provider.textAt(note))
        workflow.delete(note)
        assertEquals(emptyList<String>(), workflow.list())
        assertEquals(before, leftovers())
    }

    @Test
    fun createPublishesOnlyAfterCompleteStagedWrite() {
        val provider = FakeGateway()
        val workflow = SafNoteWorkflow(provider)
        workflow.create(note, "whole note")
        assertEquals("whole note", provider.textAt(note))
        assertEquals(listOf(note), workflow.list())
        assertFalse(provider.records.values.any { it.name.startsWith(".quicklog-pending-") })
    }

    @Test
    fun failedCreateLeavesOnlyRecoverableStage() {
        val provider = FakeGateway().apply { failWrite = true }
        expectIo { SafNoteWorkflow(provider).create(note, "whole note") }
        assertEquals(null, provider.textAt(note))
        assertTrue(provider.records.values.any {
            it.name.startsWith(".quicklog-pending-") && it.name.endsWith(note) && it.text == "wh"
        })
    }

    @Test
    fun silentShortWriteAndFailedPublishNeverExposeQlName() {
        val short = FakeGateway().apply { shortWrite = true }
        expectIo { SafNoteWorkflow(short).create(note, "whole note") }
        assertEquals(null, short.textAt(note))
        assertTrue(short.records.values.any { it.text == "wh" })

        val rejected = FakeGateway().apply { failPublish = true }
        expectIo { SafNoteWorkflow(rejected).create(note, "whole note") }
        assertEquals(null, rejected.textAt(note))
        assertTrue(rejected.records.values.any { it.text == "whole note" })
    }

    @Test
    fun successfulUpdateReplacesContentAndRemovesBackup() {
        val provider = FakeGateway()
        provider.add(note, "original")
        SafNoteWorkflow(provider).update(note, "replacement")
        assertEquals("replacement", provider.textAt(note))
        assertEquals(1, provider.records.size)
    }

    @Test
    fun corruptPublishedUpdateKeepsOldBackupWithoutWedgingTheFolder() {
        val provider = FakeGateway().apply { corruptPublished = true }
        provider.add(note, "original")
        expectIo { SafNoteWorkflow(provider).update(note, "replacement") }
        assertEquals("re", provider.textAt(note))
        // The error names the backup; listing must neither delete it nor
        // refuse to work while it sits next to the published note.
        assertEquals(listOf(note), SafNoteWorkflow(provider).list())
        assertTrue(provider.records.values.any {
            it.name.startsWith(".quicklog-backup-") && it.text == "original"
        })
    }

    /**
     * Once the edited note is published and read back, the old backup is
     * only clutter. A provider that refuses or throws while deleting it must
     * neither report the edit as failed nor leave the folder unusable.
     */
    @Test
    fun failedBackupCleanupAfterVerifiedPublishKeepsFolderUsable() {
        val other = "ql-260508-090000.md"
        for (throwing in listOf(false, true)) {
            val provider = FakeGateway().apply {
                refuseBackupDelete = !throwing
                throwOnBackupDelete = throwing
            }
            provider.add(note, "original")
            val workflow = SafNoteWorkflow(provider)
            workflow.update(note, "new")
            assertEquals("new", workflow.read(note))
            // The leftover backup still holds the old bytes, untouched.
            assertTrue(provider.records.values.any {
                it.name.startsWith(".quicklog-backup-") && it.text == "original"
            })
            // Later operations, in this and a fresh workflow, keep working.
            assertEquals(listOf(note), workflow.list())
            workflow.create(other, "another note")
            val fresh = SafNoteWorkflow(provider)
            assertEquals(listOf(note, other), fresh.list())
            fresh.update(note, "newer")
            assertEquals("newer", fresh.read(note))
            assertEquals("original", provider.records.values.first {
                it.name.startsWith(".quicklog-backup-")
            }.text)
        }
    }

    /** A stale backup must not resurrect a note the user deleted. */
    @Test
    fun deletingNoteAlsoRemovesItsStaleBackups() {
        val provider = FakeGateway().apply { refuseBackupDelete = true }
        provider.add(note, "original")
        SafNoteWorkflow(provider).update(note, "new")
        provider.refuseBackupDelete = false
        SafNoteWorkflow(provider).delete(note)
        assertEquals(emptyList<String>(), SafNoteWorkflow(provider).list())
        assertTrue(provider.records.isEmpty())
    }

    /** If a stale backup cannot go, the note stays and the folder works. */
    @Test
    fun failedBackupDeleteDuringNoteDeleteKeepsNote() {
        for (throwing in listOf(false, true)) {
            val provider = FakeGateway().apply { refuseBackupDelete = true }
            provider.add(note, "original")
            SafNoteWorkflow(provider).update(note, "new")
            provider.refuseBackupDelete = !throwing
            provider.throwOnBackupDelete = throwing
            expectIo { SafNoteWorkflow(provider).delete(note) }
            val workflow = SafNoteWorkflow(provider)
            assertEquals(listOf(note), workflow.list())
            assertEquals("new", workflow.read(note))
        }
    }

    @Test
    fun failedStageWriteAndUnsupportedRenameNeverTouchOriginal() {
        val provider = FakeGateway()
        provider.add(note, "original")
        provider.failWrite = true
        expectIo { SafNoteWorkflow(provider).update(note, "replacement") }
        assertEquals("original", provider.textAt(note))

        val unsupported = FakeGateway()
        unsupported.add(note, "original", renameable = false)
        expectIo { SafNoteWorkflow(unsupported).update(note, "replacement") }
        assertEquals("original", unsupported.textAt(note))
        assertEquals(1, unsupported.records.size)
    }

    @Test
    fun failedPublishRollsBackOriginalAndKeepsStage() {
        val provider = FakeGateway().apply { failPublish = true }
        provider.add(note, "original")
        expectIo { SafNoteWorkflow(provider).update(note, "replacement") }
        assertEquals("original", provider.textAt(note))
        assertTrue(provider.records.values.any {
            it.name.startsWith(".quicklog-pending-") && it.name.endsWith(note) && it.text == "replacement"
        })
    }

    @Test
    fun interruptedRenameRestoresLoneBackupAndRejectsAmbiguousState() {
        val provider = FakeGateway()
        provider.add(".quicklog-backup-1234abcd-$note", "original")
        assertEquals(listOf(note), SafNoteWorkflow(provider).list())
        assertEquals("original", provider.textAt(note))
        // A second backup next to the restored note is left alone.
        provider.add(".quicklog-backup-abcd5678-$note", "older")
        assertEquals(listOf(note), SafNoteWorkflow(provider).list())
        assertEquals("original", provider.textAt(note))
        // Without the note, two backups are ambiguous: refuse, restore none.
        provider.records.values.removeIf { it.name == note }
        provider.add(".quicklog-backup-1234abcd-$note", "original")
        expectIo { SafNoteWorkflow(provider).list() }
        assertEquals(null, provider.textAt(note))
        assertEquals(2, provider.records.size)
    }

    @Test
    fun incompleteListingFailsAndCachedReadsAvoidRepeatedDirectoryQueries() {
        val provider = FakeGateway()
        provider.add(note, "heading\nbody")
        val workflow = SafNoteWorkflow(provider)
        assertEquals(listOf(note), workflow.list())
        val listed = provider.listCalls
        repeat(5) { assertEquals("heading", workflow.firstLine(note)) }
        assertEquals(listed, provider.listCalls)
        provider.loading = true
        expectIo { workflow.list() }
        provider.loading = false
        provider.listingError = "network unavailable"
        expectIo { workflow.list() }
    }

    @Test
    fun staleCachedDocumentFallsBackToFreshDirectoryLookup() {
        val provider = FakeGateway()
        val old = provider.add(note, "old")
        val workflow = SafNoteWorkflow(provider)
        workflow.list()
        provider.records[old.id]!!.name = "renamed.md"
        provider.add(note, "replacement")
        assertEquals("replacement", workflow.firstLine(note))
        assertTrue(provider.listCalls >= 2)
    }

    @Test
    fun fullReadRejectsDuplicateAddedAfterListing() {
        val provider = FakeGateway()
        provider.add(note, "first")
        val workflow = SafNoteWorkflow(provider)
        assertEquals(listOf(note), workflow.list())
        provider.add(note, "second")
        expectIo { workflow.read(note) }
        assertEquals(listOf("first", "second"), provider.records.values.map { it.text })
    }

    @Test
    fun duplicateCanonicalNamesFailBeforeAnySelectionOrMutation() {
        val provider = FakeGateway()
        provider.add(note, "first")
        provider.add(note, "second")
        val workflow = SafNoteWorkflow(provider)
        expectIo { workflow.list() }
        expectIo { workflow.read(note) }
        expectIo { workflow.update(note, "replacement") }
        expectIo { workflow.delete(note) }
        expectIo { workflow.create(note, "third") }
        assertEquals(listOf("first", "second"), provider.records.values.map { it.text })
        assertEquals(2, provider.records.size)
    }

    @Test
    fun changedBackupNameIsRolledBackUsingReturnedDocumentId() {
        val provider = FakeGateway().apply { alterBackupName = true }
        provider.add(note, "original")
        expectIo { SafNoteWorkflow(provider).update(note, "replacement") }
        assertEquals("original", provider.textAt(note))
        assertFalse(provider.records.values.any { it.name.startsWith(".quicklog-backup-") })
    }

    @Test
    fun postRenameMetadataFailureRollsBackUsingReturnedDocumentId() {
        val provider = FakeGateway().apply {
            failBackupMetadata = true
            rotateIdOnBackup = true
        }
        provider.add(note, "original")
        expectIo { SafNoteWorkflow(provider).update(note, "replacement") }
        assertEquals("original", provider.textAt(note))
        assertFalse(provider.records.values.any { it.name.startsWith(".quicklog-backup-") })
    }

    @Test
    fun movedDocumentIsVerifiedWhenProviderThrowsForOldPath() {
        val provider = FakeGateway().apply {
            failAfterMove = true
            recoverMovedRename = true
        }
        val workflow = SafNoteWorkflow(provider)
        workflow.create(note, "original")
        workflow.update(note, "replacement")
        assertEquals(listOf(note), workflow.list())
        assertEquals("replacement", workflow.read(note))
        assertEquals(1, provider.records.size)
        workflow.delete(note)
        assertTrue(provider.records.isEmpty())
    }

    @Test
    fun missingSourceWithoutMoveNeverClaimsSuccessOrChangesOriginal() {
        val provider = FakeGateway().apply {
            failBeforeMove = true
            recoverMovedRename = true
        }
        provider.add(note, "original")
        expectIo { SafNoteWorkflow(provider).update(note, "replacement") }
        assertEquals("original", provider.textAt(note))
        assertFalse(provider.records.values.any { it.name.startsWith(".quicklog-backup-") })
    }

    @Test
    fun failedMoveWithCorruptBytesOrAmbiguousTargetNeverClaimsSuccess() {
        for (duplicate in listOf(false, true)) {
            val provider = FakeGateway().apply {
                failAfterMove = true
                recoverMovedRename = true
                corruptFailedMove = !duplicate
                duplicateFailedMove = duplicate
            }
            expectIo { SafNoteWorkflow(provider).create(note, "original") }
            assertEquals(if (duplicate) 2 else 1, provider.records.size)
        }
    }

    @Test
    fun ordinaryProvidersDoNotRecoverAnUnreportedRename() {
        val provider = FakeGateway().apply { failAfterMove = true }
        expectIo { SafNoteWorkflow(provider).create(note, "original") }
        assertEquals("original", provider.textAt(note))
    }

    /**
     * A provider that cannot publish the staged document must not leave an
     * empty `.quicklog-pending-*` file behind on every save attempt.
     */
    @Test
    fun unpublishableStageIsDeletedForCreateAndUpdate() {
        for (altered in listOf(false, true)) {
            val created = FakeGateway().apply {
                createUnrenameable = !altered
                createAlteredName = altered
            }
            expectIo { SafNoteWorkflow(created).create(note, "whole note") }
            assertTrue(created.list().isEmpty())

            val updated = FakeGateway().apply {
                createUnrenameable = !altered
                createAlteredName = altered
            }
            updated.add(note, "original")
            expectIo { SafNoteWorkflow(updated).update(note, "replacement") }
            assertEquals(listOf(note), updated.list().map { it.name })
            assertEquals("original", updated.textAt(note))
        }
    }

    /** Cleanup is best effort: a failing delete must not mask the real error. */
    @Test
    fun failedStageCleanupStillReportsThePublishError() {
        val provider = FakeGateway().apply {
            createUnrenameable = true
            throwOnStageDelete = true
        }
        try {
            SafNoteWorkflow(provider).create(note, "whole note")
            fail("Expected IOException")
        } catch (e: IOException) {
            assertTrue(e.message!!.contains("cannot publish staged note"))
            assertEquals(1, e.suppressed.size)
        }
    }
}
