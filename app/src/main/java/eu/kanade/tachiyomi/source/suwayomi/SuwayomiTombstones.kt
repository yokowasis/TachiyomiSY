package eu.kanade.tachiyomi.source.suwayomi

import dev.zacsweers.metro.AppScope
import dev.zacsweers.metro.Inject
import dev.zacsweers.metro.SingleIn
import tachiyomi.domain.manga.repository.MangaRepository

/**
 * Explicit deletions of Suwayomi library entries made by the user.
 *
 * Only these are ever pushed to the server, so a stale or wiped local
 * database can never delete the server library.
 */
@Inject
@SingleIn(AppScope::class)
class SuwayomiTombstones(
    private val source: SuwayomiSource,
    private val mangaRepository: MangaRepository,
) {
    private val preferences
        get() = source.sourcePreferences()

    fun pending(): Set<Int> =
        preferences.getStringSet(KEY_PENDING_DELETIONS, emptySet())
            .orEmpty()
            .mapNotNull { it.toIntOrNull() }
            .toSet()

    fun remove(id: Int) {
        val ids = pending().minus(id)
        preferences.edit().putStringSet(KEY_PENDING_DELETIONS, ids.map { it.toString() }.toSet()).apply()
    }

    /** Records a tombstone for every id that belongs to the Suwayomi source. */
    suspend fun record(mangaIds: List<Long>) {
        if (mangaIds.isEmpty()) return
        val ids = pending().toMutableSet()
        var changed = false
        mangaIds.forEach { mangaId ->
            val manga = runCatching { mangaRepository.getMangaById(mangaId) }.getOrNull() ?: return@forEach
            if (manga.source != source.id) return@forEach
            val serverId = manga.url.toIntOrNull() ?: return@forEach
            if (ids.add(serverId)) changed = true
        }
        if (changed) {
            preferences.edit().putStringSet(KEY_PENDING_DELETIONS, ids.map { it.toString() }.toSet()).apply()
        }
    }

    companion object {
        const val KEY_PENDING_DELETIONS = "suwayomi_pending_deletions"
    }
}
