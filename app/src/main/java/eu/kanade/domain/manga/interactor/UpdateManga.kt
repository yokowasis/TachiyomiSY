package eu.kanade.domain.manga.interactor

import dev.zacsweers.metro.Inject
import eu.kanade.tachiyomi.source.suwayomi.SuwayomiTombstones
import kotlinx.datetime.LocalDateTime
import kotlinx.datetime.TimeZone
import kotlinx.datetime.toLocalDateTime
import tachiyomi.domain.manga.interactor.FetchInterval
import tachiyomi.domain.manga.model.Manga
import tachiyomi.domain.manga.model.MangaRemoteUpdate
import tachiyomi.domain.manga.model.MangaUpdate
import tachiyomi.domain.manga.repository.MangaRepository
import kotlin.time.Clock
import kotlin.time.Instant

@Inject
class UpdateManga(
    private val mangaRepository: MangaRepository,
    private val fetchInterval: FetchInterval,
    private val suwayomiTombstones: SuwayomiTombstones,
) {

    suspend fun await(mangaUpdate: MangaUpdate): Boolean {
        recordSuwayomiDeletions(listOf(mangaUpdate))
        return mangaRepository.update(mangaUpdate)
    }

    suspend fun awaitAll(mangaUpdates: List<MangaUpdate>): Boolean {
        recordSuwayomiDeletions(mangaUpdates)
        return mangaRepository.updateAll(mangaUpdates)
    }

    /**
     * Removing a Suwayomi entry from the library is an explicit deletion: record it
     * so the library sync propagates exactly that removal to the server.
     */
    private suspend fun recordSuwayomiDeletions(updates: List<MangaUpdate>) {
        val removedIds = updates
            .filter { it.isSet(MangaUpdate::favoriteAt) && it.favoriteAt == null }
            .map { it.id }
        if (removedIds.isNotEmpty()) suwayomiTombstones.record(removedIds)
    }

    // SY -->
    suspend fun awaitRemote(mangaRemoteUpdate: MangaRemoteUpdate): Boolean {
        return mangaRepository.updateRemote(mangaRemoteUpdate)
    }
    // SY <--

    suspend fun awaitUpdateFetchInterval(
        manga: Manga,
        timeZone: TimeZone = TimeZone.currentSystemDefault(),
        dateTime: LocalDateTime = Clock.System.now().toLocalDateTime(timeZone),
        window: ClosedRange<Instant>? = fetchInterval.getWindow(dateTime.date, timeZone),
    ): Boolean {
        return mangaRepository.update(
            fetchInterval.withFetchInterval(manga, dateTime, timeZone, window),
        )
    }

    /**
     * Updates the fetch interval and marks the chapter list as changed in a single write.
     */
    suspend fun awaitUpdateFetchIntervalAndLastUpdate(
        manga: Manga,
        timeZone: TimeZone,
        dateTime: LocalDateTime,
        window: ClosedRange<Instant>?,
        foundRelease: Boolean,
    ): Boolean {
        return mangaRepository.update(
            fetchInterval.withFetchInterval(manga, dateTime, timeZone, window, foundRelease).apply {
                lastUpdate = Clock.System.now()
            },
        )
    }

    suspend fun awaitUpdateCoverLastModified(mangaId: Long): Boolean {
        return mangaRepository.update(
            MangaUpdate(mangaId) {
                coverLastModified = Clock.System.now()
            },
        )
    }

    suspend fun awaitUpdateFavorite(mangaId: Long, favorite: Boolean): Boolean {
        val update = when (favorite) {
            true -> MangaUpdate(mangaId) { favoriteAt = Clock.System.now() }
            false -> MangaUpdate(mangaId) { favoriteAt = null }
        }
        return mangaRepository.update(update)
    }
}
