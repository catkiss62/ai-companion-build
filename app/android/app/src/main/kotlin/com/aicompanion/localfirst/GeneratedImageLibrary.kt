package com.aicompanion.localfirst

import android.annotation.TargetApi
import android.content.ContentUris
import android.content.ContentValues
import android.content.Context
import android.content.Intent
import android.net.Uri
import android.os.Environment
import android.provider.DocumentsContract
import android.provider.MediaStore
import android.provider.MediaStore.MediaColumns as Col
import android.system.ErrnoException
import android.system.OsConstants
import java.io.File
import java.io.FileNotFoundException
import java.io.InputStream
import java.io.OutputStream
import java.security.MessageDigest
import java.util.UUID

/** Access only our own Downloads rows, or the specific read-only tree the user
 * picked after reinstall. Never pass a caller-supplied URI to ContentResolver. */
@TargetApi(29)
internal class GeneratedImageLibrary(
    private val context: Context,
    private val kind: DownloadLibrary = DownloadLibrary.IMAGES,
) {
    private val songs = kind == DownloadLibrary.SONGS
    private val resolver = context.contentResolver
    private val prefs = context.getSharedPreferences(kind.preferences, Context.MODE_PRIVATE)
    private val collection = MediaStore.Downloads.getContentUri(MediaStore.VOLUME_EXTERNAL_PRIMARY)
    private val directory = Environment.DIRECTORY_DOWNLOADS + "/${kind.folder}/"
    private val treeId = "primary:" + directory.dropLast(1)

    companion object {
        private const val TREE = "readOnlyTree"
        private val SHA = Regex("[0-9a-f]{64}")
        private val TEMP_NAME = Regex("[a-zA-Z0-9_-][a-zA-Z0-9_.-]{0,159}")
    }

    private data class Entry(val uri: Uri, val name: String)

    // Only the category crosses the platform channel. Provider errors can
    // contain private paths or document IDs.
    class RepairProblem(val code: String) : IllegalStateException(code)

    private fun matchesName(name: String, hash: String): Boolean {
        if (songs) return SongLibraryFiles.matchesName(name, hash)
        // Accept only names emitted by this publisher, including MediaStore's collision suffix.
        return Regex("""小鲸鱼-$hash-[0-9a-f]{12}(?: ?\([0-9]+\))?\.(png|jpg|webp|gif|bmp|heic|heif)""").matches(name)
    }

    private fun owned(hash: String): List<Entry> {
        val where = "${Col.RELATIVE_PATH}=? AND ${Col.IS_PENDING}=0 AND " +
            "${Col.OWNER_PACKAGE_NAME}=? AND ${Col.DISPLAY_NAME} LIKE ?"
        val cursor = resolver.query(
            collection, arrayOf(Col._ID, Col.DISPLAY_NAME), where,
            arrayOf(directory, context.packageName, if (songs) "小鲸鱼-%$hash-%" else "小鲸鱼-$hash%"), null,
        ) ?: error("Unable to read library")
        val entries = mutableListOf<Entry>()
        cursor.use {
            while (it.moveToNext()) {
                val name = it.getString(1) ?: continue
                if (matchesName(name, hash)) {
                    entries += Entry(ContentUris.withAppendedId(collection, it.getLong(0)), name)
                }
            }
        }
        return entries
    }

    private fun validTree(tree: Uri): Boolean =
        tree.scheme == "content" && tree.authority == "com.android.externalstorage.documents" &&
            tree.pathSegments == listOf("tree", treeId) && tree.query == null && tree.fragment == null

    fun allowRead(tree: Uri): Boolean {
        if (!validTree(tree)) return false
        resolver.takePersistableUriPermission(tree, Intent.FLAG_GRANT_READ_URI_PERMISSION)
        return prefs.edit().putString(TREE, tree.toString()).commit()
    }

    private fun previousInstall(hash: String, strict: Boolean = false): List<Uri> {
        val tree = prefs.getString(TREE, null)?.let(Uri::parse) ?: return emptyList()
        if (!validTree(tree) || resolver.persistedUriPermissions.none { it.uri == tree && it.isReadPermission }) {
            if (strict) throw RepairProblem("image_library_access")
            return emptyList()
        }
        val result = mutableListOf<Uri>()
        val children = DocumentsContract.buildChildDocumentsUriUsingTree(tree, treeId)
        val cols = arrayOf(DocumentsContract.Document.COLUMN_DOCUMENT_ID, DocumentsContract.Document.COLUMN_DISPLAY_NAME)
        val cursor = resolver.query(children, cols, null, null, null)
        if (strict) checkNotNull(cursor) { "Unable to list library" }
        cursor?.use {
            if (strict) check(!it.extras.getBoolean(DocumentsContract.EXTRA_LOADING) &&
                !it.extras.containsKey(DocumentsContract.EXTRA_ERROR))
            while (it.moveToNext()) {
                val name = it.getString(1) ?: continue
                // Primary storage document IDs must be exact direct children.
                if (it.getString(0) != "$treeId/$name" || !matchesName(name, hash)) continue
                result += DocumentsContract.buildDocumentUriUsingTree(tree, "$treeId/$name")
            }
        }
        return result
    }

    private fun transfer(input: InputStream, output: OutputStream?, hash: String): Boolean {
        val sum = MessageDigest.getInstance("SHA-256")
        val buf = ByteArray(64 * 1024)
        var count = 0L
        while (true) {
            val n = input.read(buf)
            if (n == -1) break
            count += n
            if (n == 0 || count > kind.maxBytes) return false
            sum.update(buf, 0, n)
            output?.write(buf, 0, n)
        }
        return count > 0 && sum.digest().joinToString("") { "%02x".format(it) } == hash
    }

    private fun verified(uri: Uri, hash: String): Boolean = try {
        resolver.openInputStream(uri)?.use { transfer(it, null, hash) } == true
    } catch (_: Exception) {
        false
    }

    private fun candidates(hash: String, preferred: String?, strict: Boolean = false): Sequence<Uri> = sequence {
        val own = owned(hash).map { it.uri }
        yieldAll(own.sortedByDescending { it.toString() == preferred })
        // An old document URI without its tree grant cannot prove a deletion.
        if (strict && preferred != null && Uri.parse(preferred).authority != collection.authority) {
            if (!prefs.contains(TREE)) throw RepairProblem("image_library_access")
        }
        yieldAll(previousInstall(hash, strict))
    }

    fun verify(hash: String, uri: String?): Boolean {
        require(SHA.matches(hash))
        return candidates(hash, uri).any { verified(it, hash) }
    }

    private fun original(path: String, hash: String): File {
        if (songs) return SongLibraryFiles.privateFile(context.filesDir, path, temporary = false)
        val file = File(path)
        val folder = if (file.parentFile == File(context.filesDir, "companion_album/originals")) {
            // Before the blob migration, originals were named by album entry ID.
            // transfer() still checks the exact digest before publication.
            require(Regex("[a-zA-Z0-9_-]+").matches(file.nameWithoutExtension))
            "companion_album/originals"
        } else {
            require(file.nameWithoutExtension == hash)
            "media_blobs/originals"
        }
        require(file.parentFile == File(context.filesDir, folder))
        require(file.extension in setOf("png", "jpg", "jpeg", "webp", "gif", "bmp", "heic", "heif"))
        require(file.canonicalFile == File(context.filesDir.canonicalFile, "$folder/${file.name}"))
        require(file.isFile && file.length() in 1L..kind.maxBytes)
        return file
    }

    private fun imageType(file: File): Pair<String, String> {
        val h = ByteArray(12)
        file.inputStream().use { java.io.DataInputStream(it).readFully(h) }
        return when {
            h.copyOfRange(0, 8).contentEquals(byteArrayOf(-119, 80, 78, 71, 13, 10, 26, 10)) -> "png" to "image/png"
            h[0] == (-1).toByte() && h[1] == (-40).toByte() && h[2] == (-1).toByte() -> "jpg" to "image/jpeg"
            String(h, 0, 4, Charsets.US_ASCII) == "RIFF" &&
                String(h, 8, 4, Charsets.US_ASCII) == "WEBP" -> "webp" to "image/webp"
            String(h, 0, 6, Charsets.US_ASCII) in setOf("GIF87a", "GIF89a") -> "gif" to "image/gif"
            String(h, 0, 2, Charsets.US_ASCII) == "BM" -> "bmp" to "image/bmp"
            String(h, 4, 4, Charsets.US_ASCII) == "ftyp" -> when (String(h, 8, 4, Charsets.US_ASCII)) {
                "heic", "heix", "hevc", "hevx" -> "heic" to "image/heic"
                "mif1", "msf1" -> "heif" to "image/heif"
                else -> error("Unsupported image brand")
            }
            else -> error("Unsupported image")
        }
    }

    fun ensure(path: String, hash: String, title: String? = null): String {
        require(SHA.matches(hash))
        val file = original(path, hash)
        val (ext, mime) = if (songs) "wav" to "audio/wav" else imageType(file)
        candidates(hash, null).firstOrNull { verified(it, hash) }?.let { return it.toString() }
        return publish(file, hash, ext, mime, title)
    }

    // Binder may flatten an errno into a message. A bare FileNotFoundException
    // is ambiguous, as are errors from a document provider or an open stream.
    private fun openProblem(uri: Uri, error: Exception): RepairProblem? {
        val causes = generateSequence<Throwable>(error) { it.cause }.take(8).toList()
        val errno = causes.filterIsInstance<ErrnoException>().firstOrNull()?.errno
        val detail = error.message.orEmpty()
        if (causes.any { it is SecurityException } || errno == OsConstants.EACCES ||
            errno == OsConstants.EPERM || detail.contains("EACCES") || detail.contains("EPERM") ||
            detail.contains("Permission denied", ignoreCase = true)) {
            return RepairProblem("image_library_access")
        }
        // Only an independently queried, app-owned Downloads row may be stale.
        if (uri.authority == collection.authority && error is FileNotFoundException) {
            if (errno == OsConstants.ENOENT || (errno == null && (
                detail.contains("ENOENT") || detail.contains("No such file or directory") ||
                    detail.startsWith("No item at ")))) return null
        }
        return RepairProblem("image_library_unreadable")
    }

    private fun verifiedForRepair(hash: String, preferred: String?): Uri? {
        var failure: RepairProblem? = null
        for (candidate in candidates(hash, preferred, strict = true)) {
            val input = try {
                checkNotNull(resolver.openInputStream(candidate))
            } catch (e: Exception) {
                val problem = openProblem(candidate, e) ?: continue
                if (failure == null || problem.code == "image_library_access") failure = problem
                continue
            }
            // Finish looking for a valid sibling even after an unreadable file.
            try {
                if (input.use { transfer(it, null, hash) }) return candidate
            } catch (_: SecurityException) {
                failure = RepairProblem("image_library_access")
            } catch (_: Exception) {
                if (failure == null) failure = RepairProblem("image_library_unreadable")
            }
        }
        failure?.let { throw it }
        return null
    }

    private inline fun <T> repairStep(code: String, operation: () -> T): T = try {
        operation()
    } catch (e: RepairProblem) {
        throw e
    } catch (_: SecurityException) {
        throw RepairProblem("image_library_access")
    } catch (_: Exception) {
        throw RepairProblem(code)
    }

    /** The preferred URI is only a hint for ordering independently located files. */
    fun repair(path: String, hash: String, preferred: String?): Map<String, Any> {
        require(!songs && SHA.matches(hash))
        val found = repairStep("image_library_unreadable") { verifiedForRepair(hash, preferred) }
        if (found != null) return mapOf("uri" to found.toString(), "created" to false)
        val (file, type) = repairStep("image_library_source") {
            val source = original(path, hash)
            source to imageType(source)
        }
        val uri = repairStep("image_library_write") {
            publish(file, hash, type.first, type.second, null)
        }
        return mapOf("uri" to uri, "created" to true)
    }

    private fun publish(file: File, hash: String, ext: String, mime: String, title: String?): String {
        // Never reuse a name that may now refer to an edited or manual copy.
        val suffix = UUID.randomUUID().toString().takeLast(12)
        val values = ContentValues().apply {
            put(Col.DISPLAY_NAME, if (songs) SongLibraryFiles.displayName(hash, suffix, title)
                else "小鲸鱼-$hash-$suffix.$ext")
            put(Col.RELATIVE_PATH, directory)
            put(Col.MIME_TYPE, mime)
            put(Col.IS_PENDING, 1)
        }
        val uri = resolver.insert(collection, values) ?: error("Insert failed")
        var published = false
        try {
            val out = resolver.openOutputStream(uri, "w") ?: error("Cannot write file")
            out.use { sink ->
                val matches = file.inputStream().use { transfer(it, sink, hash) }
                if (!matches && !songs) throw RepairProblem("image_library_source")
                check(matches)
            }
            check(verified(uri, hash))
            check(resolver.update(uri, ContentValues().apply { put(Col.IS_PENDING, 0) }, null, null) == 1)
            published = true
            val actual = owned(hash).single { it.uri == uri }
            // Permission to delete is local to this installation. Never reconstruct
            // it from the shared folder, a snapshot or a caller-provided URI.
            if (!songs) prefs.edit().putString(hash, "$uri\n${actual.name}").commit()
            return uri.toString()
        } finally {
            if (!published) runCatching { resolver.delete(uri, null, null) }
        }
    }

    private fun stagingFile(path: String): File {
        if (songs) return SongLibraryFiles.privateFile(context.filesDir, path, temporary = true)
        val target = File(path)
        val root = File(context.cacheDir, "generated_library")
        require(target.parentFile == root && TEMP_NAME.matches(target.name))
        require(target.canonicalFile == File(context.cacheDir.canonicalFile, "generated_library/${target.name}"))
        check(root.isDirectory || root.mkdirs())
        return target
    }

    fun copyTo(path: String, hash: String, preferred: String?): Boolean {
        require(SHA.matches(hash))
        val target = stagingFile(path)
        for (uri in candidates(hash, preferred)) {
            if (!target.createNewFile()) return false
            var accepted = false
            try {
                val stream = resolver.openInputStream(uri) ?: continue
                val valid = stream.use { input -> target.outputStream().use { transfer(input, it, hash) } }
                accepted = valid && (!songs || SongLibraryFiles.validWave(target))
                if (accepted) return true
            } catch (_: java.io.FileNotFoundException) {
                // A removed candidate must not hide another verified copy.
            } catch (error: SecurityException) {
                // After reinstall the old Downloads row might need the SAF grant.
                if (!songs) throw error
            } finally {
                if (!accepted) target.delete()
            }
        }
        return false
    }

    fun remove(uri: String, hash: String): Boolean {
        if (songs) return false
        require(SHA.matches(hash))
        val registered = prefs.getString(hash, null) ?: return false
        val row = owned(hash).singleOrNull {
            it.uri.toString() == uri && registered == "$uri\n${it.name}"
        } ?: return false
        if (!verified(row.uri, hash)) return false
        val where = "${Col._ID}=? AND ${Col.OWNER_PACKAGE_NAME}=? AND " +
            "${Col.RELATIVE_PATH}=? AND ${Col.DISPLAY_NAME}=? AND ${Col.IS_PENDING}=0"
        val args = arrayOf(ContentUris.parseId(row.uri).toString(), context.packageName, directory, row.name)
        if (resolver.delete(collection, where, args) != 1) return false
        prefs.edit().remove(hash).commit()
        return true
    }
}
