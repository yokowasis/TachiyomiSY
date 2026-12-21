package eu.kanade.tachiyomi.source.suwayomi

import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.withContext
import kotlinx.serialization.json.Json
import kotlinx.serialization.json.JsonArray
import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.JsonPrimitive
import kotlinx.serialization.json.boolean
import kotlinx.serialization.json.buildJsonObject
import kotlinx.serialization.json.contentOrNull
import kotlinx.serialization.json.double
import kotlinx.serialization.json.int
import kotlinx.serialization.json.jsonArray
import kotlinx.serialization.json.jsonObject
import kotlinx.serialization.json.jsonPrimitive
import kotlinx.serialization.json.long
import kotlinx.serialization.json.put
import okhttp3.Credentials
import okhttp3.MediaType.Companion.toMediaType
import okhttp3.OkHttpClient
import okhttp3.Request
import okhttp3.RequestBody.Companion.toRequestBody
import java.io.IOException
import java.time.Instant

/**
 * Connection settings for a Suwayomi (Tachidesk) server.
 */
data class SuwayomiConfig(
    val serverUrl: String,
    val username: String,
    val password: String,
) {
    val normalizedUrl: String
        get() = serverUrl.trim().trimEnd('/')

    val isConfigured: Boolean
        get() = normalizedUrl.isNotEmpty()
}

data class SuwayomiManga(
    val id: Int,
    val title: String,
    val author: String?,
    val artist: String?,
    val description: String?,
    val genre: List<String>,
    val status: String,
    val thumbnailUrl: String?,
    val url: String,
    val sourceId: String?,
    val initialized: Boolean,
    val inLibrary: Boolean,
)

data class SuwayomiChapter(
    val id: Int,
    val mangaId: Int,
    val name: String,
    val chapterNumber: Double,
    val scanlator: String?,
    val isRead: Boolean,
    val lastPageRead: Int,
    val pageCount: Int,
    val uploadDate: Long,
    val sourceOrder: Int,
    val url: String,
)

data class SuwayomiServerSource(
    val id: String,
    val name: String,
    val lang: String,
)

/**
 * GraphQL client for a Suwayomi server, ported from the iOS SuwayomiSource.
 * Every request is a POST to <server>/api/graphql with optional basic auth.
 */
class SuwayomiApi(
    private val client: OkHttpClient,
    private val config: () -> SuwayomiConfig,
) {
    val isConfigured: Boolean
        get() = config().isConfigured

    private fun authorization(cfg: SuwayomiConfig): String? =
        if (cfg.username.isNotEmpty() || cfg.password.isNotEmpty()) {
            Credentials.basic(cfg.username, cfg.password)
        } else {
            null
        }

    suspend fun graphQL(query: String, variables: JsonObject = JsonObject(emptyMap())): JsonObject =
        withContext(Dispatchers.IO) {
            val cfg = config()
            if (!cfg.isConfigured) throw IOException("Suwayomi server is not configured")
            val payload = buildJsonObject {
                put("query", query)
                put("variables", variables)
            }
            val request = Request.Builder()
                .url("${cfg.normalizedUrl}/api/graphql")
                .post(payload.toString().toRequestBody("application/json".toMediaType()))
                .apply { authorization(cfg)?.let { header("Authorization", it) } }
                .build()
            client.newCall(request).execute().use { response ->
                val body = response.body.string()
                if (!response.isSuccessful) throw IOException("Suwayomi HTTP ${response.code}")
                val element = Json.parseToJsonElement(body).jsonObject
                val errors = element["errors"] as? JsonArray
                if (!errors.isNullOrEmpty()) {
                    val message = errors.firstOrNull()?.jsonObject?.get("message")?.jsonPrimitive?.contentOrNull
                    throw IOException("Suwayomi: ${message ?: "GraphQL error"}")
                }
                element["data"]?.jsonObject ?: throw IOException("Suwayomi: empty response")
            }
        }

    // ---- Library / manga ----

    private val mangaFields = """
        id title author artist description genre status thumbnailUrl url sourceId initialized inLibrary
    """.trimIndent()

    suspend fun libraryManga(): List<SuwayomiManga> {
        val data = graphQL(
            """
            query {
              mangas(condition: {inLibrary: true}, first: 2000) {
                nodes { $mangaFields }
              }
            }
            """.trimIndent(),
        )
        return data["mangas"]?.jsonObject?.get("nodes")?.jsonArray.orEmpty().mapNotNull { it.jsonObject.toManga() }
    }

    suspend fun manga(id: Int): SuwayomiManga {
        val data = graphQL(
            """
            query(${'$'}id: Int!) {
              manga(id: ${'$'}id) { $mangaFields }
            }
            """.trimIndent(),
            buildJsonObject { put("id", id) },
        )
        return data["manga"]?.jsonObject?.toManga() ?: throw IOException("Suwayomi: manga $id not found")
    }

    suspend fun chapters(mangaId: Int): List<SuwayomiChapter> {
        val data = graphQL(
            """
            query(${'$'}mangaId: Int!) {
              chapters(condition: {mangaId: ${'$'}mangaId}, first: 5000) {
                nodes { id mangaId name chapterNumber scanlator isRead lastPageRead pageCount uploadDate sourceOrder url }
              }
            }
            """.trimIndent(),
            buildJsonObject { put("mangaId", mangaId) },
        )
        return data["chapters"]?.jsonObject?.get("nodes")?.jsonArray.orEmpty().mapNotNull { it.jsonObject.toChapter() }
    }

    suspend fun fetchMangaAndChapters(id: Int, fetchManga: Boolean = true, fetchChapters: Boolean = true) {
        graphQL(
            """
            mutation(${'$'}id: Int!) {
              fetchMangaAndChapters(input: {id: ${'$'}id, fetchManga: $fetchManga, fetchChapters: $fetchChapters}) {
                manga { id }
              }
            }
            """.trimIndent(),
            buildJsonObject { put("id", id) },
        )
    }

    suspend fun updateMangaInLibrary(id: Int, inLibrary: Boolean) {
        graphQL(
            """
            mutation(${'$'}id: Int!, ${'$'}inLibrary: Boolean!) {
              updateManga(input: {id: ${'$'}id, patch: {inLibrary: ${'$'}inLibrary}}) {
                manga { id inLibrary }
              }
            }
            """.trimIndent(),
            buildJsonObject {
                put("id", id)
                put("inLibrary", inLibrary)
            },
        )
    }

    // ---- Chapters ----

    suspend fun updateChapter(id: Int, isRead: Boolean? = null, lastPageRead: Int? = null) {
        graphQL(
            """
            mutation(${'$'}id: Int!, ${'$'}isRead: Boolean, ${'$'}lastPageRead: Int) {
              updateChapter(input: {id: ${'$'}id, patch: {isRead: ${'$'}isRead, lastPageRead: ${'$'}lastPageRead}}) {
                chapter { id }
              }
            }
            """.trimIndent(),
            buildJsonObject {
                put("id", id)
                isRead?.let { put("isRead", it) }
                lastPageRead?.let { put("lastPageRead", it) }
            },
        )
    }

    suspend fun chapterPages(chapterId: Int): List<String> {
        val data = graphQL(
            """
            mutation(${'$'}chapterId: Int!) {
              fetchChapterPages(input: {chapterId: ${'$'}chapterId}) {
                pages
              }
            }
            """.trimIndent(),
            buildJsonObject { put("chapterId", chapterId) },
        )
        return data["fetchChapterPages"]?.jsonObject?.get("pages")?.jsonArray.orEmpty()
            .mapNotNull { it.jsonPrimitive.contentOrNull }
    }

    // ---- Sources ----

    suspend fun sources(): List<SuwayomiServerSource> {
        val data = graphQL(
            """
            query {
              sources(first: 2000) {
                nodes { id name displayName lang }
              }
            }
            """.trimIndent(),
        )
        return data["sources"]?.jsonObject?.get("nodes")?.jsonArray.orEmpty().mapNotNull { element ->
            val node = element.jsonObject
            val id = node["id"]?.jsonPrimitive?.contentOrNull ?: return@mapNotNull null
            val name = node["displayName"]?.jsonPrimitive?.contentOrNull
                ?: node["name"]?.jsonPrimitive?.contentOrNull
                ?: return@mapNotNull null
            SuwayomiServerSource(id, name, node["lang"]?.jsonPrimitive?.contentOrNull.orEmpty())
        }
    }

    suspend fun searchSource(sourceId: String, query: String, page: Int = 1): List<SuwayomiManga> {
        val data = graphQL(
            """
            mutation(${'$'}source: LongString!, ${'$'}query: String!, ${'$'}page: Int!) {
              fetchSourceManga(input: {source: ${'$'}source, query: ${'$'}query, page: ${'$'}page, type: SEARCH}) {
                mangas { $mangaFields }
                hasNextPage
              }
            }
            """.trimIndent(),
            buildJsonObject {
                put("source", sourceId)
                put("query", query)
                put("page", page)
            },
        )
        return data["fetchSourceManga"]?.jsonObject?.get("mangas")?.jsonArray.orEmpty()
            .mapNotNull { it.jsonObject.toManga() }
    }

    // ---- Parsing ----

    private fun JsonObject.toManga(): SuwayomiManga? {
        val id = this["id"]?.jsonPrimitive?.int ?: return null
        return SuwayomiManga(
            id = id,
            title = this["title"]?.jsonPrimitive?.contentOrNull ?: return null,
            author = this["author"]?.jsonPrimitive?.contentOrNull,
            artist = this["artist"]?.jsonPrimitive?.contentOrNull,
            description = this["description"]?.jsonPrimitive?.contentOrNull,
            genre = (this["genre"] as? JsonArray).orEmpty().mapNotNull { it.jsonPrimitive.contentOrNull },
            status = this["status"]?.jsonPrimitive?.contentOrNull.orEmpty(),
            thumbnailUrl = this["thumbnailUrl"]?.jsonPrimitive?.contentOrNull,
            url = this["url"]?.jsonPrimitive?.contentOrNull.orEmpty(),
            sourceId = this["sourceId"]?.jsonPrimitive?.contentOrNull,
            initialized = (this["initialized"] as? JsonPrimitive)?.boolean ?: false,
            inLibrary = (this["inLibrary"] as? JsonPrimitive)?.boolean ?: false,
        )
    }

    private fun JsonObject.toChapter(): SuwayomiChapter? {
        val id = this["id"]?.jsonPrimitive?.int ?: return null
        return SuwayomiChapter(
            id = id,
            mangaId = this["mangaId"]?.jsonPrimitive?.int ?: 0,
            name = this["name"]?.jsonPrimitive?.contentOrNull ?: "Chapter $id",
            chapterNumber = (this["chapterNumber"] as? JsonPrimitive)?.double ?: -1.0,
            scanlator = this["scanlator"]?.jsonPrimitive?.contentOrNull,
            isRead = (this["isRead"] as? JsonPrimitive)?.boolean ?: false,
            lastPageRead = this["lastPageRead"]?.jsonPrimitive?.int ?: 0,
            pageCount = this["pageCount"]?.jsonPrimitive?.int ?: 0,
            uploadDate = parseDate(this["uploadDate"]?.jsonPrimitive?.contentOrNull),
            sourceOrder = this["sourceOrder"]?.jsonPrimitive?.int ?: 0,
            url = this["url"]?.jsonPrimitive?.contentOrNull.orEmpty(),
        )
    }

    /** Server dates are either epoch millis or ISO-8601 strings depending on version. */
    private fun parseDate(value: String?): Long {
        if (value.isNullOrBlank()) return 0L
        value.toLongOrNull()?.let { return it }
        return runCatching { Instant.parse(value).toEpochMilli() }.getOrDefault(0L)
    }
}
