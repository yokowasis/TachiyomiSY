package eu.kanade.tachiyomi.source.suwayomi

import org.junit.jupiter.api.Assertions.assertEquals
import org.junit.jupiter.api.Assertions.assertFalse
import org.junit.jupiter.api.Assertions.assertNull
import org.junit.jupiter.api.Assertions.assertTrue
import org.junit.jupiter.api.Test

/**
 * SY-specific file
 */
class SuwayomiReadStateMergeTest {

    @Test
    fun `server read state is pulled`() {
        val merge = mergeReadState(
            localRead = false,
            localLastPageRead = 0,
            serverRead = true,
            serverLastPageRead = 5,
        )
        assertTrue(merge.read)
        assertEquals(5, merge.lastPageRead)
        assertFalse(merge.pushRead)
        assertNull(merge.pushLastPageRead)
    }

    @Test
    fun `local read state is pushed when the server is behind`() {
        val merge = mergeReadState(
            localRead = true,
            localLastPageRead = 7,
            serverRead = false,
            serverLastPageRead = 2,
        )
        assertTrue(merge.read)
        assertEquals(7, merge.lastPageRead)
        assertTrue(merge.pushRead)
        assertEquals(7, merge.pushLastPageRead)
    }

    @Test
    fun `read never regresses`() {
        val merge = mergeReadState(
            localRead = true,
            localLastPageRead = 9,
            serverRead = false,
            serverLastPageRead = 3,
        )
        assertTrue(merge.read)
        assertEquals(9, merge.lastPageRead)
    }

    @Test
    fun `server ahead only pulls`() {
        val merge = mergeReadState(
            localRead = true,
            localLastPageRead = 1,
            serverRead = true,
            serverLastPageRead = 8,
        )
        assertEquals(8, merge.lastPageRead)
        assertFalse(merge.pushRead)
        assertNull(merge.pushLastPageRead)
    }

    @Test
    fun `in sync state has nothing to push`() {
        val merge = mergeReadState(
            localRead = true,
            localLastPageRead = 4,
            serverRead = true,
            serverLastPageRead = 4,
        )
        assertTrue(merge.read)
        assertEquals(4, merge.lastPageRead)
        assertFalse(merge.pushRead)
        assertNull(merge.pushLastPageRead)
        assertFalse(merge.pushUnread)
    }

    @Test
    fun `explicit local unread overrides server read state and pushes unread`() {
        val merge = mergeReadState(
            localRead = false,
            localLastPageRead = 0,
            serverRead = true,
            serverLastPageRead = 6,
            localUnread = true,
        )
        assertFalse(merge.read)
        assertEquals(0, merge.lastPageRead)
        assertFalse(merge.pushRead)
        assertNull(merge.pushLastPageRead)
        assertTrue(merge.pushUnread)
    }

    @Test
    fun `explicit local unread already in sync does not push`() {
        val merge = mergeReadState(
            localRead = false,
            localLastPageRead = 0,
            serverRead = false,
            serverLastPageRead = 0,
            localUnread = true,
        )
        assertFalse(merge.read)
        assertEquals(0, merge.lastPageRead)
        assertFalse(merge.pushRead)
        assertNull(merge.pushLastPageRead)
        assertFalse(merge.pushUnread)
    }
}
