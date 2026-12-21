package eu.kanade.tachiyomi.util.storage

import android.content.ContentValues
import android.content.Context
import android.os.Build
import android.os.Environment
import android.provider.MediaStore
import com.hippo.unifile.UniFile
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.withContext
import java.io.File

/**
 * Copies app files into the shared Downloads folder so file managers and USB
 * access can see them: app-private storage is hidden from them on Android 11+.
 */
object SharedStorageExport {
    private const val ROOT_FOLDER = "TachiyomiSY"

    /**
     * Exports each named directory into Downloads/TachiyomiSY/<name>.
     * @return the number of files copied.
     */
    suspend fun export(context: Context, directories: Map<String, UniFile?>): Int = withContext(Dispatchers.IO) {
        var copied = 0
        for ((folder, directory) in directories) {
            if (directory == null || !directory.exists()) continue
            copied += if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
                copyToMediaStore(context, directory, folder)
            } else {
                copyToLegacyStorage(directory, folder)
            }
        }
        copied
    }

    private fun copyToMediaStore(context: Context, source: UniFile, folder: String): Int {
        var copied = 0
        val resolver = context.contentResolver
        val relative = "${Environment.DIRECTORY_DOWNLOADS}/$ROOT_FOLDER/$folder"

        fun walk(directory: UniFile, path: String) {
            directory.listFiles().orEmpty().forEach { file ->
                if (file.isDirectory) {
                    walk(file, "$path/${file.name}")
                    return@forEach
                }
                val values = ContentValues().apply {
                    put(MediaStore.MediaColumns.DISPLAY_NAME, file.name)
                    put(MediaStore.MediaColumns.MIME_TYPE, "application/octet-stream")
                    put(MediaStore.MediaColumns.RELATIVE_PATH, "$relative$path/")
                    put(MediaStore.MediaColumns.IS_PENDING, 1)
                }
                val uri = resolver.insert(MediaStore.Downloads.EXTERNAL_CONTENT_URI, values) ?: return@forEach
                try {
                    resolver.openOutputStream(uri)?.use { output ->
                        file.openInputStream()?.use { input -> input.copyTo(output) }
                    }
                    values.clear()
                    values.put(MediaStore.MediaColumns.IS_PENDING, 0)
                    resolver.update(uri, values, null, null)
                    copied++
                } catch (e: Exception) {
                    resolver.delete(uri, null, null)
                }
            }
        }
        walk(source, "")
        return copied
    }

    private fun copyToLegacyStorage(source: UniFile, folder: String): Int {
        var copied = 0
        val target = File(
            Environment.getExternalStoragePublicDirectory(Environment.DIRECTORY_DOWNLOADS),
            "$ROOT_FOLDER/$folder",
        )

        fun walk(directory: UniFile, path: File) {
            directory.listFiles().orEmpty().forEach { file ->
                if (file.isDirectory) {
                    walk(file, File(path, file.name))
                    return@forEach
                }
                val destination = File(path, file.name)
                destination.parentFile?.mkdirs()
                runCatching {
                    file.openInputStream()?.use { input ->
                        destination.outputStream().use { output -> input.copyTo(output) }
                    }
                    copied++
                }
            }
        }
        walk(source, target)
        return copied
    }
}
