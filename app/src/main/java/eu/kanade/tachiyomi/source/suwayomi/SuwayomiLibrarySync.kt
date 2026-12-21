package eu.kanade.tachiyomi.source.suwayomi

import dev.zacsweers.metro.AppScope
import dev.zacsweers.metro.Inject
import dev.zacsweers.metro.SingleIn
import eu.kanade.tachiyomi.source.model.UpdateStrategy
import kotlinx.serialization.json.JsonObject
import tachiyomi.domain.chapter.model.ChapterUpdate
import tachiyomi.domain.chapter.repository.ChapterRepository
import tachiyomi.domain.manga.model.Manga
import tachiyomi.domain.manga.model.MangaUpdate
import tachiyomi.domain.manga.repository.MangaRepository
import kotlin.time.Clock

/**
 * Two-way sync between the app library and the Suwayomi server library.
 *
 * Pulls server library entries, pushes new local favorites, propagates only
 * explicit user deletions (tombstones) and merges chapter read state both ways.
 * Never deletes server data based on inferred local absence.
 */
@Inject
@SingleIn(AppScope::class)
class SuwayomiLibrarySync(
    private val source: SuwayomiSource,
    private val mangaRepository: MangaRepository,
    private val chapterRepository: ChapterRepository,
    private val tombstones: SuwayomiTombstones,
) {
    data class Result(
        var added: Int = 0,
        var pushedAdditions: Int = 0,
        var removedOnServer: Int = 0,
        var unFavoritedLocal: Int = 0,
        var readStateChanges: Int = 0,
    ) {
        val isEmpty: Boolean
            get() = added == 0 && pushedAdditions == 0 && removedOnServer == 0 &&
                unFavoritedLocal == 0 && readStateChanges == 0
    }

    private val preferences
        get() = source.sourcePreferences()

    /** Syncs at most once per [throttleMillis], for app start/resume. */
    suspend fun autoSyncIfNeeded(throttleMillis: Long = 5 * 60_000L): Result? {
        if (!source.api.isConfigured) return null
        val last = preferences.getLong(KEY_LAST_SYNC, 0L)
        if (System.currentTimeMillis() - last < throttleMillis) return null
        return runCatching { sync() }.getOrNull()
    }

    suspend fun sync(): Result {
        val api = source.api
        if (!api.isConfigured) return Result()

        val result = Result()
        val serverMangas = api.libraryManga()
        val serverIds = serverMangas.map { it.id }.toSet()
        val localMangas = mangaRepository.getMangaBySourceId(source.id)
        val localById = localMangas.mapNotNull { manga -> manga.url.toIntOrNull()?.let { it to manga } }.toMap()
        val snapshot = preferences.getStringSet(KEY_LIBRARY_SNAPSHOT, emptySet())
            .orEmpty()
            .mapNotNull { it.toIntOrNull() }
            .toSet()
        val pendingDeletions = tombstones.pending()

        // 1. Push explicit user deletions. Only real removals ever reach the server.
        for (id in pendingDeletions) {
            if (id in serverIds) {
                runCatching { api.updateMangaInLibrary(id, false) }.onSuccess {
                    tombstones.remove(id)
                    result.removedOnServer++
                }
            } else {
                tombstones.remove(id)
            }
        }
        val remainingServerIds = serverIds - pendingDeletions

        // 2. Pull: everything in the server library becomes a local favorite.
        for (serverManga in serverMangas) {
            if (serverManga.id in pendingDeletions) continue
            val local = localById[serverManga.id]
            if (local == null) {
                runCatching {
                    mangaRepository.insertNetworkManga(listOf(serverManga.toLocalManga(source.id, source.baseUrl)))
                    result.added++
                }
            } else if (!local.favorite) {
                runCatching {
                    mangaRepository.update(MangaUpdate(local.id) { favoriteAt = Clock.System.now() })
                    result.added++
                }
            }
        }

        // 3. Push: local favorites the server doesn't have yet.
        for (manga in localMangas) {
            if (!manga.favorite) continue
            val id = manga.url.toIntOrNull() ?: continue
            if (id !in remainingServerIds && id !in snapshot) {
                runCatching { api.updateMangaInLibrary(id, true) }.onSuccess { result.pushedAdditions++ }
            }
        }

        // 4. Server removals un-favorite locally (never delete local entries).
        for (id in snapshot - remainingServerIds - pendingDeletions) {
            val local = localById[id] ?: continue
            if (local.favorite) {
                runCatching {
                    mangaRepository.update(MangaUpdate(local.id) { favoriteAt = null })
                    result.unFavoritedLocal++
                }
            }
        }

        // 5. Two-way chapter read state for local favorites.
        for (serverManga in serverMangas) {
            if (serverManga.id in pendingDeletions) continue
            val local = localById[serverManga.id] ?: continue
            result.readStateChanges += syncReadState(serverManga.id, local)
        }

        // The snapshot is the server library after this run; it drives server-removal detection.
        val finalServerIds = runCatching { api.libraryManga().map { it.id }.toSet() }
            .getOrDefault(remainingServerIds)
        preferences.edit()
            .putStringSet(KEY_LIBRARY_SNAPSHOT, finalServerIds.map { it.toString() }.toSet())
            .putLong(KEY_LAST_SYNC, System.currentTimeMillis())
            .apply()
        return result
    }

    /**
     * Merges one manga's chapter state: server read state is pulled monotonically
     * (`read` never regresses, `lastPageRead` keeps the furthest page), and local
     * state the server is behind on is pushed.
     */
    private suspend fun syncReadState(serverMangaId: Int, localManga: Manga): Int {
        val serverChapters = runCatching { source.api.chapters(serverMangaId) }.getOrNull() ?: return 0
        if (serverChapters.isEmpty()) return 0
        val localChapters = chapterRepository.getChapterByMangaId(localManga.id)
            .mapNotNull { chapter -> chapter.url.toIntOrNull()?.let { it to chapter } }
            .toMap()
        var changes = 0
        for (serverChapter in serverChapters) {
            val local = localChapters[serverChapter.id] ?: continue
            val merge = mergeReadState(
                localRead = local.read,
                localLastPageRead = local.lastPageRead,
                serverRead = serverChapter.isRead,
                serverLastPageRead = serverChapter.lastPageRead,
            )

            if (merge.read != local.read || merge.lastPageRead != local.lastPageRead) {
                runCatching {
                    chapterRepository.update(
                        ChapterUpdate(local.id) {
                            read = merge.read
                            lastPageRead = merge.lastPageRead
                        },
                    )
                    changes++
                }
            }

            if (merge.pushRead || merge.pushLastPageRead != null) {
                runCatching {
                    source.api.updateChapter(
                        id = serverChapter.id,
                        isRead = if (merge.pushRead) true else null,
                        lastPageRead = merge.pushLastPageRead,
                    )
                    changes++
                }
            }
        }
        return changes
    }

    companion object {
        const val KEY_LAST_SYNC = "suwayomi_last_sync"
        const val KEY_LIBRARY_SNAPSHOT = "suwayomi_library_snapshot"
    }
}

/** Result of merging one chapter's local and server read state. */
data class ReadStateMerge(
    val read: Boolean,
    val lastPageRead: Int,
    /** The server doesn't know the chapter was read: push it. */
    val pushRead: Boolean,
    /** The server is behind on the furthest page: push it. */
    val pushLastPageRead: Int?,
)

/**
 * Two-way merge of chapter read state. Read is monotonic (never regresses) and
 * the furthest page wins, on both sides.
 */
fun mergeReadState(
    localRead: Boolean,
    localLastPageRead: Int,
    serverRead: Boolean,
    serverLastPageRead: Int,
): ReadStateMerge = ReadStateMerge(
    read = localRead || serverRead,
    lastPageRead = maxOf(localLastPageRead, serverLastPageRead),
    pushRead = localRead && !serverRead,
    pushLastPageRead = localLastPageRead.takeIf { it > serverLastPageRead },
)

private fun SuwayomiManga.toLocalManga(sourceId: Long, serverUrl: String): Manga = Manga(
    id = 0L,
    source = sourceId,
    lastUpdate = null,
    nextUpdate = null,
    fetchInterval = 0,
    favoriteAt = Clock.System.now(),
    viewerFlags = 0L,
    chapterFlags = 0L,
    coverLastModified = null,
    url = id.toString(),
    ogTitle = title,
    ogArtist = artist,
    ogAuthor = author,
    ogThumbnailUrl = thumbnailUrl?.let { if (it.startsWith("http")) it else serverUrl + it },
    ogDescription = description,
    ogGenre = genre,
    ogStatus = status.toLocalStatus(),
    updateStrategy = UpdateStrategy.ALWAYS_UPDATE,
    initialized = initialized,
    lastModifiedAt = 0L,
    version = 0L,
    notes = "",
    memo = JsonObject(emptyMap()),
)

private fun String.toLocalStatus(): Long = when (uppercase()) {
    "ONGOING" -> 1L
    "COMPLETED" -> 2L
    "LICENSED" -> 3L
    "PUBLISHING_FINISHED" -> 4L
    "CANCELLED" -> 5L
    "ON_HIATUS" -> 6L
    else -> 0L
}
