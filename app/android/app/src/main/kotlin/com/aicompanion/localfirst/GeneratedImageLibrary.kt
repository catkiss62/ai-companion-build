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
import java.io.File
import java.io.InputStream
import java.io.OutputStream
import java.security.MessageDigest
import java.util.UUID

/** Access only our own Downloads rows, or the specific read-only tree the user
 * picked after reinstall. Never pass a caller-supplied URI to ContentResolver. */
@TargetApi(29)
internal class GeneratedImageLibrary(private val context: Context) {
    private val resolver = context.contentResolver
    private val prefs = context.getSharedPreferences("generated_library_v1", Context.MODE_PRIVATE)
    private val collection = MediaStore.Downloads.getContentUri(MediaStore.VOLUME_EXTERNAL_PRIMARY)
    private val directory = Environment.DIRECTORY_DOWNLOADS + "/小鲸鱼图片库/"
    private val treeId = "primary:" + directory.dropLast(1)

    companion object {
        private const val MAX_BYTES = 64L * 1024 * 1024
        private const val TREE = "readOnlyTree"
        private val SHA = Regex("[0-9a-f]{64}")
        private val TEMP_NAME = Regex("[a-zA-Z0-9_-][a-zA-Z0-9_.-]{0,159}")
    }

    private data class Entry(val uri: Uri, val name: String)

    private fun matchesName(name: String, hash: String): Boolean {
        // Accept only names emitted by this publisher, including MediaStore's collision suffix.
        return Regex("""小鲸鱼-$hash-[0-9a-f]{12}(?: ?\([0-9]+\))?\.(png|jpg|webp)""").matches(name)
    }

    private fun owned(hash: String): List<Entry> {
        val where = "${Col.RELATIVE_PATH}=? AND ${Col.IS_PENDING}=0 AND " +
            "${Col.OWNER_PACKAGE_NAME}=? AND ${Col.DISPLAY_NAME} LIKE ?"
        val cursor = resolver.query(
            collection, arrayOf(Col._ID, Col.DISPLAY_NAME), where,
            arrayOf(directory, context.packageName, "小鲸鱼-$hash%"), null,
        ) ?: error("Unable to read image library")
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

    private fun previousInstall(hash: String): List<Uri> {
        val tree = prefs.getString(TREE, null)?.let(Uri::parse) ?: return emptyList()
        if (!validTree(tree) || resolver.persistedUriPermissions.none { it.uri == tree && it.isReadPermission }) {
            return emptyList()
        }
        val result = mutableListOf<Uri>()
        val children = DocumentsContract.buildChildDocumentsUriUsingTree(tree, treeId)
        val cols = arrayOf(DocumentsContract.Document.COLUMN_DOCUMENT_ID, DocumentsContract.Document.COLUMN_DISPLAY_NAME)
        resolver.query(children, cols, null, null, null)?.use {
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
            if (n == 0 || count > MAX_BYTES) return false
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

    private fun candidates(hash: String, preferred: String?): Sequence<Uri> = sequence {
        val own = owned(hash).map { it.uri }
        yieldAll(own.sortedByDescending { it.toString() == preferred })
        yieldAll(previousInstall(hash))
    }

    fun verify(hash: String, uri: String?): Boolean {
        require(SHA.matches(hash))
        return candidates(hash, uri).any { verified(it, hash) }
    }

    private fun original(path: String, hash: String): File {
        val file = File(path)
        val root = File(context.filesDir, "media_blobs/originals")
        require(file.nameWithoutExtension == hash && file.parentFile == root)
        require(file.extension in setOf("png", "jpg", "jpeg", "webp"))
        require(file.canonicalFile == File(context.filesDir.canonicalFile, "media_blobs/originals/${file.name}"))
        require(file.isFile && file.length() in 1L..MAX_BYTES)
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
            else -> error("Unsupported image")
        }
    }

    fun ensure(path: String, hash: String): String {
        require(SHA.matches(hash))
        val file = original(path, hash)
        val (ext, mime) = imageType(file)
        candidates(hash, null).firstOrNull { verified(it, hash) }?.let { return it.toString() }
        // Never reuse a name that may now refer to an edited or manual copy.
        val suffix = UUID.randomUUID().toString().takeLast(12)
        val values = ContentValues().apply {
            put(Col.DISPLAY_NAME, "小鲸鱼-$hash-$suffix.$ext")
            put(Col.RELATIVE_PATH, directory)
            put(Col.MIME_TYPE, mime)
            put(Col.IS_PENDING, 1)
        }
        val uri = resolver.insert(collection, values) ?: error("Insert failed")
        var published = false
        try {
            val out = resolver.openOutputStream(uri, "w") ?: error("Cannot write image")
            out.use { sink -> check(file.inputStream().use { transfer(it, sink, hash) }) }
            check(verified(uri, hash))
            check(resolver.update(uri, ContentValues().apply { put(Col.IS_PENDING, 0) }, null, null) == 1)
            published = true
            val actual = owned(hash).single { it.uri == uri }
            // Permission to delete is local to this installation. Never reconstruct
            // it from the shared folder, a snapshot or a caller-provided URI.
            prefs.edit().putString(hash, "$uri\n${actual.name}").commit()
            return uri.toString()
        } finally {
            if (!published) runCatching { resolver.delete(uri, null, null) }
        }
    }

    fun copyTo(path: String, hash: String, preferred: String?): Boolean {
        require(SHA.matches(hash))
        val target = File(path)
        val root = File(context.cacheDir, "generated_library")
        require(target.parentFile == root && TEMP_NAME.matches(target.name))
        require(target.canonicalFile == File(context.cacheDir.canonicalFile, "generated_library/${target.name}"))
        check(root.isDirectory || root.mkdirs())
        for (uri in candidates(hash, preferred)) {
            if (!target.createNewFile()) return false
            var accepted = false
            try {
                val stream = resolver.openInputStream(uri) ?: continue
                val valid = stream.use { input -> target.outputStream().use { transfer(input, it, hash) } }
                accepted = valid
                if (accepted) return true
            } catch (_: java.io.FileNotFoundException) {
                // A removed candidate must not hide another verified copy.
            } finally {
                if (!accepted) target.delete()
            }
        }
        return false
    }

    fun remove(uri: String, hash: String): Boolean {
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
