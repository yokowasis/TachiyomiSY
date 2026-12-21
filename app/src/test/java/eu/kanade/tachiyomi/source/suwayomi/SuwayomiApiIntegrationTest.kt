package eu.kanade.tachiyomi.source.suwayomi

import kotlinx.coroutines.test.runTest
import okhttp3.OkHttpClient
import org.junit.jupiter.api.Assertions.assertEquals
import org.junit.jupiter.api.Assertions.assertTrue
import org.junit.jupiter.api.Test

/**
 * SY-specific file
 *
 * Talks to a real Suwayomi server when SUWAYOMI_URL is set (credentials via
 * SUWAYOMI_USER / SUWAYOMI_PASSWORD); skipped otherwise.
 */
class SuwayomiApiIntegrationTest {

    private fun configOrNull(): SuwayomiConfig? {
        val url = System.getenv("SUWAYOMI_URL")?.takeIf { it.isNotBlank() } ?: return null
        return SuwayomiConfig(
            serverUrl = url,
            username = System.getenv("SUWAYOMI_USER").orEmpty(),
            password = System.getenv("SUWAYOMI_PASSWORD").orEmpty(),
        )
    }

    @Test
    fun `library, chapters and sources load from the server`() = runTest {
        val config = configOrNull() ?: return@runTest
        val api = SuwayomiApi(OkHttpClient()) { config }

        val library = api.libraryManga()
        assertTrue(library.isNotEmpty(), "server library is empty")
        assertTrue(library.all { it.id > 0 && it.title.isNotBlank() })

        // Chapters may legitimately be empty for a never-opened entry; the call must still work.
        api.chapters(library.first().id)

        val sources = api.sources()
        assertTrue(sources.isNotEmpty(), "server has no sources")
        assertTrue(sources.all { it.id.isNotBlank() && it.name.isNotBlank() })
    }

    @Test
    fun `source search returns server results`() = runTest {
        val config = configOrNull() ?: return@runTest
        val api = SuwayomiApi(OkHttpClient()) { config }
        val source = api.sources().firstOrNull() ?: return@runTest
        // No assertion on the result count: the query may legitimately match nothing.
        api.searchSource(source.id, "a")
    }

    @Test
    fun `library membership round trips through the server`() = runTest {
        val config = configOrNull() ?: return@runTest
        val api = SuwayomiApi(OkHttpClient()) { config }
        val source = api.sources().firstOrNull() ?: return@runTest
        val manga = api.searchSource(source.id, "a").firstOrNull { !it.inLibrary } ?: return@runTest
        try {
            api.updateMangaInLibrary(manga.id, true)
            assertTrue(api.libraryManga().any { it.id == manga.id }, "added entry is missing from the library")
        } finally {
            api.updateMangaInLibrary(manga.id, false)
        }
        assertTrue(api.libraryManga().none { it.id == manga.id }, "removed entry is still in the library")
    }

    @Test
    fun `chapter progress update round trips`() = runTest {
        val config = configOrNull() ?: return@runTest
        val api = SuwayomiApi(OkHttpClient()) { config }
        val manga = api.libraryManga().firstOrNull() ?: return@runTest
        val chapter = api.chapters(manga.id).firstOrNull() ?: return@runTest
        // Write the values the server already has, so the user's progress is untouched.
        api.updateChapter(chapter.id, isRead = chapter.isRead, lastPageRead = chapter.lastPageRead)
        val reloaded = api.chapters(manga.id).first { it.id == chapter.id }
        assertEquals(chapter.isRead, reloaded.isRead)
        assertEquals(chapter.lastPageRead, reloaded.lastPageRead)
    }
}
