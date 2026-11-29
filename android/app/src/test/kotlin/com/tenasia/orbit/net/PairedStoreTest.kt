package com.tenasia.orbit.net

import java.io.File
import kotlin.test.Test
import kotlin.test.assertEquals
import kotlin.test.assertNull

class PairedStoreTest {
    private fun store() = PairedStore(File.createTempFile("paired", ".json").also { it.delete() })
    private val a = PairedMac("id-a", "Mac A", "aa".repeat(32))
    private val b = PairedMac("id-b", "Mac B", "bb".repeat(32))

    @Test fun emptyWhenNoFile() = assertEquals(emptyList(), store().all())

    @Test fun upsertReplacesBySameId() {
        val s = store()
        s.upsert(a); s.upsert(b); s.upsert(a.copy(name = "Renamed"))
        assertEquals(listOf(b, a.copy(name = "Renamed")).toSet(), s.all().toSet())
        assertEquals(2, s.all().size)
    }

    @Test fun removeForgets() {
        val s = store()
        s.upsert(a); s.upsert(b); s.remove("id-a")
        assertNull(s.get("id-a")); assertEquals(b, s.get("id-b"))
    }

    @Test fun corruptFileReadsAsEmpty() {
        val f = File.createTempFile("paired", ".json").apply { writeText("{not json") }
        assertEquals(emptyList(), PairedStore(f).all())
    }

    @Test fun readsFileWrittenByAnotherInstance() {
        val f = File.createTempFile("paired", ".json").also { it.delete() }
        PairedStore(f).upsert(a)
        assertEquals(a, PairedStore(f).get("id-a"))
    }
}
