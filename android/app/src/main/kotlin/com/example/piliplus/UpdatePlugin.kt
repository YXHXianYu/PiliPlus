package com.example.piliplus

import android.app.Activity
import android.content.Intent
import android.net.Uri
import android.os.Build
import android.provider.Settings
import androidx.core.content.FileProvider
import io.flutter.plugin.common.BinaryMessenger
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import java.io.File

class UpdatePlugin(
    private val activity: Activity,
    messenger: BinaryMessenger,
) : MethodChannel.MethodCallHandler {

    private val channel = MethodChannel(messenger, CHANNEL_NAME).also {
        it.setMethodCallHandler(this)
    }

    private fun updateDir(): File {
        val dir = File(activity.cacheDir, UPDATE_DIR_NAME)
        if (!dir.exists()) {
            dir.mkdirs()
        }
        return dir
    }

    override fun onMethodCall(call: MethodCall, result: MethodChannel.Result) {
        when (call.method) {
            "getUpdateDir" -> {
                try {
                    result.success(updateDir().absolutePath)
                } catch (e: Exception) {
                    result.error("DIR_ERROR", e.message, null)
                }
            }

            "canRequestPackageInstalls" -> {
                val allowed = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
                    activity.packageManager.canRequestPackageInstalls()
                } else {
                    true
                }
                result.success(allowed)
            }

            "openInstallPermissionSettings" -> {
                try {
                    openUnknownSourcesSettings()
                    result.success(true)
                } catch (e: Exception) {
                    result.error("SETTINGS_ERROR", e.message, null)
                }
            }

            "installApk" -> {
                val path = call.argument<String>("path")
                if (path.isNullOrBlank()) {
                    result.error("INVALID_ARG", "path is required", null)
                    return
                }
                val file = File(path)
                if (!file.exists() || file.length() <= 0L) {
                    result.error("FILE_NOT_FOUND", "APK file not found: $path", null)
                    return
                }
                if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O &&
                    !activity.packageManager.canRequestPackageInstalls()
                ) {
                    try {
                        openUnknownSourcesSettings()
                        result.success("needs_permission")
                    } catch (e: Exception) {
                        result.error("PERMISSION_ERROR", e.message, null)
                    }
                    return
                }
                try {
                    val authority = "${activity.packageName}.update.fileprovider"
                    val uri = FileProvider.getUriForFile(activity, authority, file)
                    val intent = Intent(Intent.ACTION_VIEW).apply {
                        setDataAndType(uri, APK_MIME_TYPE)
                        addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
                        addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION)
                    }
                    activity.startActivity(intent)
                    result.success("ok")
                } catch (e: Exception) {
                    result.error("INSTALL_ERROR", e.message, null)
                }
            }

            "cleanupOldApks" -> {
                val keepName = call.argument<String>("keepFileName")
                try {
                    val dir = updateDir()
                    dir.listFiles()?.forEach { f ->
                        if (keepName == null || f.name != keepName) {
                            f.delete()
                        }
                    }
                    result.success(true)
                } catch (e: Exception) {
                    result.error("CLEANUP_ERROR", e.message, null)
                }
            }

            else -> result.notImplemented()
        }
    }

    private fun openUnknownSourcesSettings() {
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
            val intent = Intent(
                Settings.ACTION_MANAGE_UNKNOWN_APP_SOURCES,
                Uri.parse("package:${activity.packageName}"),
            ).apply {
                addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
            }
            activity.startActivity(intent)
        }
    }

    fun dispose() {
        channel.setMethodCallHandler(null)
    }

    companion object {
        private const val CHANNEL_NAME = "com.example.piliplus/updater"
        private const val UPDATE_DIR_NAME = "apk_updates"
        private const val APK_MIME_TYPE = "application/vnd.android.package-archive"
    }
}
