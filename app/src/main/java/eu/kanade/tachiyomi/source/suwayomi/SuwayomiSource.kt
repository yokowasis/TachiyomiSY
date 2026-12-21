package eu.kanade.tachiyomi.source.suwayomi

import android.content.Context
import android.content.SharedPreferences
import androidx.preference.EditTextPreference
import androidx.preference.PreferenceScreen
import dev.zacsweers.metro.AppScope
import dev.zacsweers.metro.Inject
import dev.zacsweers.metro.SingleIn
import eu.kanade.tachiyomi.source.ConfigurableSource
import eu.kanade.tachiyomi.source.model.Filter
import eu.kanade.tachiyomi.source.model.FilterList
import eu.kanade.tachiyomi.source.model.MangasPage
import eu.kanade.tachiyomi.source.model.Page
import eu.kanade.tachiyomi.source.model.SChapter
import eu.kanade.tachiyomi.source.model.SManga
import eu.kanade.tachiyomi.source.model.SMangaUpdate
import eu.kanade.tachiyomi.source.online.HttpSource
import eu.kanade.tachiyomi.source.preferenceKey
import kotlinx.coroutines.async
import kotlinx.coroutines.awaitAll
import kotlinx.coroutines.coroutineScope
import kotlinx.coroutines.sync.Semaphore
import kotlinx.coroutines.sync.withPermit
import okhttp3.Headers
import okhttp3.Request
import java.io.IOException

/**
 * Built-in source that exposes a Suwayomi (Tachidesk) server: its library,
 * every source installed on it, and its chapter images.
 */
@Inject
@SingleIn(AppScope::class)
class SuwayomiSource(
    private val context: Context,
) : HttpSource(), ConfigurableSource {

    private val preferences: SharedPreferences
        get() = context.getSharedPreferences(preferenceKey(), Context.MODE_PRIVATE)

    /** Source-scoped preferences, shared with the library sync state. */
    fun sourcePreferences(): SharedPreferences = preferences

    val api: SuwayomiApi by lazy {
        SuwayomiApi(client) {
            SuwayomiConfig(
                serverUrl = preferences.getString(KEY_SERVER_URL, "").orEmpty(),
                username = preferences.getString(KEY_USERNAME, "").orEmpty(),
                password = preferences.getString(KEY_PASSWORD, "").orEmpty(),
            )
        }
    }

    override val name: String = "Suwayomi"

    override val lang: String = "en"

    override val supportsLatest: Boolean = true

    override val versionId: Int = 1

    // Distinct from the id any installed Suwayomi extension would generate.
    override val id: Long by lazy { generateId("suwayomi-server", lang, versionId) }

    override val baseUrl: String
        get() = preferences.getString(KEY_SERVER_URL, "").orEmpty().trim().trimEnd('/')

    private val authorization: String?
        get() {
            val user = preferences.getString(KEY_USERNAME, "").orEmpty()
            val pass = preferences.getString(KEY_PASSWORD, "").orEmpty()
            if (user.isEmpty() && pass.isEmpty()) return null
            return okhttp3.Credentials.basic(user, pass)
        }

    /** Basic auth header for the server, if credentials are configured. */
    val authorizationHeader: String?
        get() = authorization

    /** Whether [url] points at the configured server (images need auth). */
    fun isServerUrl(url: String): Boolean {
        val server = baseUrl
        return server.isNotEmpty() && url.startsWith(server)
    }

    /** Source headers, including basic auth: the cover fetcher reuses them. */
    override val headers: Headers
        get() = super.headers.newBuilder()
            .apply { authorization?.let { set("Authorization", it) } }
            .build()

    // Images are served by the same server and require the same basic auth.
    override fun imageRequest(page: Page): Request {
        val builder = super.imageRequest(page).newBuilder()
        authorization?.let { builder.header("Authorization", it) }
        return builder.build()
    }

    // ---- Catalog ----

    override suspend fun getPopularManga(page: Int): MangasPage = libraryPage(page)

    override suspend fun getLatestUpdates(page: Int): MangasPage = libraryPage(page)

    private suspend fun libraryPage(page: Int): MangasPage {
        if (page > 1 || !api.isConfigured) return MangasPage(emptyList(), false)
        val mangas = api.libraryManga().map { it.toSManga(baseUrl) }
        return MangasPage(mangas, false)
    }

    override suspend fun getSearchManga(page: Int, query: String, filters: FilterList): MangasPage {
        if (page > 1 || !api.isConfigured) return MangasPage(emptyList(), false)
        // A blank query lists the server library, like the "popular" tab.
        if (query.isBlank()) {
            val mangas = api.libraryManga()
                .filter { it.title.contains(query, ignoreCase = true) }
                .map { it.toSManga(baseUrl) }
            return MangasPage(mangas, false)
        }

        val libraryOnly = filters
            .filterIsInstance<LibraryOnlyFilter>()
            .firstOrNull()
            ?.state == Filter.TriState.STATE_INCLUDE

        if (libraryOnly) {
            val mangas = api.libraryManga()
                .filter { it.title.contains(query, ignoreCase = true) }
                .map { it.toSManga(baseUrl) }
            return MangasPage(mangas, false)
        }

        // Search every source installed on the server, concurrently but bounded.
        val sources = api.sources()
        val semaphore = Semaphore(5)
        val results = coroutineScope {
            sources.map { source ->
                async {
                    semaphore.withPermit {
                        runCatching { api.searchSource(source.id, query) }.getOrDefault(emptyList())
                    }
                }
            }.awaitAll()
        }
        val mangas = results.flatten().distinctBy { it.id }.map { it.toSManga(baseUrl) }
        return MangasPage(mangas, false)
    }

    override fun getFilterList(): FilterList = FilterList(LibraryOnlyFilter())

    // ---- Details & chapters ----

    override suspend fun getMangaUpdate(
        manga: SManga,
        chapters: List<SChapter>,
        fetchDetails: Boolean,
        fetchChapters: Boolean,
    ): SMangaUpdate {
        val mangaId = manga.url.toIntOrNull() ?: throw IOException("Invalid Suwayomi manga url: ${manga.url}")
        var node = api.manga(mangaId)
        if (!node.initialized && (fetchDetails || fetchChapters)) {
            // Search results are stubs on the server; opening them fetches the real data.
            runCatching { api.fetchMangaAndChapters(mangaId) }
            node = api.manga(mangaId)
        }
        val updatedManga = node.toSManga(baseUrl).apply { url = manga.url }
        val updatedChapters = if (fetchChapters) {
            var serverChapters = api.chapters(mangaId)
            if (serverChapters.isEmpty()) {
                runCatching { api.fetchMangaAndChapters(mangaId, fetchManga = false, fetchChapters = true) }
                serverChapters = api.chapters(mangaId)
            }
            // The app assumes a source lists its newest chapter first (source order
            // drives "Resume"); the server returns them oldest first.
            serverChapters.reversed().map { it.toSChapter() }
        } else {
            emptyList()
        }
        return SMangaUpdate(updatedManga, updatedChapters)
    }

    // ---- Pages ----

    override suspend fun getPageList(chapter: SChapter): List<Page> {
        val chapterId = chapter.url.toIntOrNull() ?: throw IOException("Invalid Suwayomi chapter url: ${chapter.url}")
        return api.chapterPages(chapterId).mapIndexed { index, path ->
            val url = if (path.startsWith("http")) path else baseUrl + path
            Page(index, url = url, imageUrl = url)
        }
    }

    // ---- Settings ----

    override fun setupPreferenceScreen(screen: PreferenceScreen) {
        screen.addPreference(
            EditTextPreference(screen.context).apply {
                key = KEY_SERVER_URL
                title = "Server URL"
                summary = "e.g. http://192.168.1.10:4567"
                setDefaultValue("")
                setOnPreferenceChangeListener { _, _ -> true }
            },
        )
        screen.addPreference(
            EditTextPreference(screen.context).apply {
                key = KEY_USERNAME
                title = "Username"
                summary = "Optional basic auth user"
                setDefaultValue("")
            },
        )
        screen.addPreference(
            EditTextPreference(screen.context).apply {
                key = KEY_PASSWORD
                title = "Password"
                summary = "Optional basic auth password"
                setDefaultValue("")
            },
        )
    }

    class LibraryOnlyFilter : Filter.TriState("Search library only")

    companion object {
        const val KEY_SERVER_URL = "suwayomi_server_url"
        const val KEY_USERNAME = "suwayomi_username"
        const val KEY_PASSWORD = "suwayomi_password"
    }
}

// ---- Mapping ----

fun SuwayomiManga.toSManga(baseUrl: String = ""): SManga = SManga.create().apply {
    url = id.toString()
    title = this@toSManga.title
    thumbnail_url = this@toSManga.thumbnailUrl?.let { if (it.startsWith("http")) it else baseUrl + it }
    author = this@toSManga.author
    artist = this@toSManga.artist
    description = this@toSManga.description
    genre = this@toSManga.genre.joinToString(", ")
    status = when (this@toSManga.status.uppercase()) {
        "ONGOING" -> SManga.ONGOING
        "COMPLETED" -> SManga.COMPLETED
        "LICENSED" -> SManga.LICENSED
        "PUBLISHING_FINISHED" -> SManga.PUBLISHING_FINISHED
        "CANCELLED" -> SManga.CANCELLED
        "ON_HIATUS" -> SManga.ON_HIATUS
        else -> SManga.UNKNOWN
    }
    initialized = this@toSManga.initialized
}

fun SuwayomiChapter.toSChapter(): SChapter = SChapter.create().apply {
    url = id.toString()
    name = this@toSChapter.name
    chapter_number = chapterNumber.toFloat()
    scanlator = this@toSChapter.scanlator?.takeIf { it.isNotBlank() }
    date_upload = uploadDate
}
