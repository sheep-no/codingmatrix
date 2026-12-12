package com.codingmatrix.agent

import android.content.ContentValues
import android.content.Intent
import android.net.Uri
import android.os.Build
import android.os.Environment
import android.provider.MediaStore
import android.util.Log
import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodChannel
import java.io.File
import java.io.FileInputStream

class MainActivity : FlutterActivity() {
    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)
        MethodChannel(
            flutterEngine.dartExecutor.binaryMessenger,
            "codingmatrix/downloads",
        ).setMethodCallHandler { call, result ->
            if (call.method != "save") {
                result.notImplemented()
                return@setMethodCallHandler
            }
            val sourcePath = call.argument<String>("sourcePath")
            val rawName = call.argument<String>("fileName")
            val mimeType =
                call.argument<String>("mimeType") ?: "application/octet-stream"
            if (sourcePath.isNullOrBlank() || rawName.isNullOrBlank()) {
                result.error("bad_args", "缺少源文件或文件名", null)
                return@setMethodCallHandler
            }
            if (Build.VERSION.SDK_INT < Build.VERSION_CODES.Q) {
                result.error("unsupported", "当前 Android 版本请使用导出选择器", null)
                return@setMethodCallHandler
            }
            val fileName = rawName.substringAfterLast('/').substringAfterLast('\\')
            try {
                val saved = saveToDownloads(sourcePath, fileName, mimeType)
                result.success(
                    mapOf(
                        "path" to saved.first,
                        "overwritten" to saved.second,
                    ),
                )
            } catch (error: Exception) {
                result.error("save_failed", error.message ?: "保存到下载目录失败", null)
            }
        }
        // 「参考来源」等外链在系统浏览器打开，避免在 WebView 内劫持导航。
        MethodChannel(
            flutterEngine.dartExecutor.binaryMessenger,
            "codingmatrix/links",
        ).setMethodCallHandler { call, result ->
            if (call.method != "open") {
                result.notImplemented()
                return@setMethodCallHandler
            }
            val url = call.argument<String>("url")
            val uri = url?.let { Uri.parse(it) }
            if (uri == null || (uri.scheme != "http" && uri.scheme != "https")) {
                result.error("bad_args", "缺少有效链接", null)
                return@setMethodCallHandler
            }
            try {
                startActivity(
                    Intent(Intent.ACTION_VIEW, uri).apply {
                        addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
                    },
                )
                result.success(true)
            } catch (error: Exception) {
                result.error("open_failed", error.message ?: "无法打开链接", null)
            }
        }
    }

    private fun saveToDownloads(
        sourcePath: String,
        fileName: String,
        mimeType: String,
    ): Pair<String, Boolean> {
        val source = File(sourcePath)
        if (!source.isFile || source.length() <= 0L) {
            throw IllegalStateException("待保存图片不存在或为空")
        }
        val resolver = applicationContext.contentResolver
        val now = System.currentTimeMillis()
        val collection = MediaStore.Downloads.getContentUri(
            MediaStore.VOLUME_EXTERNAL_PRIMARY,
        )

        // A157：重复下载同名文件时优先覆盖本应用之前写入的同一文件，
        // 避免 MediaStore 自动生成 (1)(2)(3) 后缀，让 toast 与落盘名一致。
        // 仅覆盖 OWNER_PACKAGE_NAME 属于自己的记录；用户从其他来源得到的
        // 同名文件保留，仍由 MediaStore 自动改名。
        val existingUri = findOwnedDownload(resolver, collection, fileName)
        if (existingUri != null) {
            writeToUri(resolver, existingUri, source)
            val saved = resolveSavedPath(resolver, existingUri, fileName)
            Log.i("CodingMatrixDownloads", "overwrote $saved (${source.length()} bytes)")
            return Pair(saved, true)
        }

        val values = ContentValues().apply {
            put(MediaStore.Downloads.DISPLAY_NAME, fileName)
            put(MediaStore.Downloads.MIME_TYPE, mimeType)
            put(MediaStore.Downloads.RELATIVE_PATH, Environment.DIRECTORY_DOWNLOADS)
            put(MediaStore.Downloads.DATE_ADDED, now / 1000)
            put(MediaStore.Downloads.DATE_MODIFIED, now / 1000)
        }
        val uri = resolver.insert(collection, values)
            ?: throw IllegalStateException("无法创建下载文件")
        try {
            writeToUri(resolver, uri, source)
            val savedPath = resolveSavedPath(resolver, uri, fileName)
            Log.i("CodingMatrixDownloads", "saved $savedPath (${source.length()} bytes)")
            return Pair(savedPath, false)
        } catch (error: Exception) {
            resolver.delete(uri, null, null)
            throw error
        }
    }

    private fun findOwnedDownload(
        resolver: android.content.ContentResolver,
        collection: android.net.Uri,
        fileName: String,
    ): android.net.Uri? {
        val selection = buildString {
            append("${MediaStore.Downloads.DISPLAY_NAME}=?")
            append(" AND ${MediaStore.Downloads.RELATIVE_PATH}=?")
            append(" AND ${MediaStore.Downloads.OWNER_PACKAGE_NAME}=?")
        }
        val args = arrayOf(
            fileName,
            "${Environment.DIRECTORY_DOWNLOADS}/",
            packageName,
        )
        resolver.query(
            collection,
            arrayOf(MediaStore.Downloads._ID),
            selection,
            args,
            "${MediaStore.Downloads._ID} DESC",
        )?.use { cursor ->
            if (cursor.moveToFirst()) {
                val id = cursor.getLong(0)
                return android.content.ContentUris.withAppendedId(collection, id)
            }
        }
        return null
    }

    private fun writeToUri(
        resolver: android.content.ContentResolver,
        uri: android.net.Uri,
        source: File,
    ): Long {
        var copied = 0L
        // "wt" 先截断旧内容再写，覆盖后不会残留上一次的尾部字节。
        FileInputStream(source).use { input ->
            resolver.openOutputStream(uri, "wt")?.use { output ->
                copied = input.copyTo(output)
                output.flush()
            } ?: throw IllegalStateException("无法写入下载文件")
        }
        if (copied <= 0L || copied != source.length()) {
            throw IllegalStateException("下载文件写入不完整")
        }
        val actualSize = resolver.openFileDescriptor(uri, "r")?.use { it.statSize }
            ?: throw IllegalStateException("无法读取已保存的下载文件")
        if (actualSize != copied) {
            throw IllegalStateException("下载文件大小校验失败")
        }
        resolver.update(
            uri,
            ContentValues().apply {
                put(MediaStore.Downloads.DATE_MODIFIED, System.currentTimeMillis() / 1000)
            },
            null,
            null,
        )
        return copied
    }

    private fun resolveSavedPath(
        resolver: android.content.ContentResolver,
        uri: android.net.Uri,
        fallbackName: String,
    ): String {
        var savedPath = ""
        resolver.query(
            uri,
            arrayOf(
                MediaStore.Downloads.DISPLAY_NAME,
                MediaStore.Downloads.RELATIVE_PATH,
            ),
            null,
            null,
            null,
        )?.use { cursor ->
            if (!cursor.moveToFirst()) {
                throw IllegalStateException("下载目录中未找到已保存文件")
            }
            val savedName = cursor.getString(0) ?: fallbackName
            val relativePath = cursor.getString(1) ?: Environment.DIRECTORY_DOWNLOADS
            savedPath = "${relativePath.trimEnd('/')}/$savedName"
        } ?: throw IllegalStateException("无法确认下载目录中的文件")
        if (savedPath.isBlank()) {
            throw IllegalStateException("下载目录中的文件路径为空")
        }
        return savedPath
    }
}
