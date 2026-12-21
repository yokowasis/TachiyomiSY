package eu.kanade.tachiyomi.source.suwayomi

import okhttp3.Interceptor
import okhttp3.Response

/**
 * Adds the Suwayomi basic auth header to image requests that don't go through
 * the source (cover and thumbnail loading through Coil).
 */
class SuwayomiImageInterceptor(
    private val source: SuwayomiSource,
) : Interceptor {

    override fun intercept(chain: Interceptor.Chain): Response {
        val request = chain.request()
        val header = source.authorizationHeader
        if (header != null && source.isServerUrl(request.url.toString())) {
            return chain.proceed(request.newBuilder().header("Authorization", header).build())
        }
        return chain.proceed(request)
    }
}
