package org.tasks.update

import co.touchlab.kermit.Logger
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.withContext
import kotlinx.serialization.json.Json
import kotlinx.serialization.json.jsonArray
import kotlinx.serialization.json.jsonObject
import kotlinx.serialization.json.jsonPrimitive
import org.tasks.TasksBuildConfig
import org.tasks.di.Platform
import java.io.File
import java.net.HttpURLConnection
import java.net.URI
import java.nio.file.Files
import java.nio.file.StandardCopyOption
import java.security.MessageDigest

private const val TAG = "DesktopAutoUpdater"
private const val RELEASE_API =
    "https://api.github.com/repos/YuzuMikan404/tasks/releases/latest"
private const val CHECK_INTERVAL_MS = 6L * 60L * 60L * 1000L
private const val FAILURE_RETRY_MS = 60L * 60L * 1000L
private val SHA256 = Regex("(?i)\\b[0-9a-f]{64}\\b")

internal data class DesktopUpdate(
    val version: String,
    val installer: File,
    val platform: Platform,
)

internal data class AvailableUpdate(
    val version: String,
    val installerName: String,
    val installerUrl: String,
    val checksumUrl: String,
    val platform: Platform,
    val dataDir: File,
)

/**
 * Only the MSI (Windows) and DEB (Linux) packages can update themselves in
 * place. ZIP/MSIX/tarball/AppImage installs must not be offered a different
 * channel's installer, so eligibility is decided from the running
 * executable's location before any network access.
 */
internal fun autoUpdateEligible(
    platform: Platform,
    processPath: String?,
    environment: Map<String, String>,
): Boolean {
    val path = processPath.orEmpty().replace('\\', '/').lowercase()
    return when (platform) {
        // MSI installs under Program Files; MSIX runs from WindowsApps and
        // the ZIP is portable. Neither may be handed an MSI.
        Platform.WINDOWS -> "/program files" in path && "windowsapps" !in path
        // DEB installs under /usr; AppImage sets APPIMAGE, tarballs run
        // from wherever they were extracted.
        Platform.LINUX -> environment["APPIMAGE"].isNullOrBlank() && path.startsWith("/usr/")
        Platform.MAC -> false
    }
}

/**
 * Checks the fork's latest GitHub release. Nothing is downloaded here:
 * the caller asks the user first, then calls [downloadDesktopUpdate].
 */
internal suspend fun checkDesktopUpdate(dataDir: File, platform: Platform): AvailableUpdate? =
    withContext(Dispatchers.IO) {
    val updateDir = File(dataDir, "updates").also { it.mkdirs() }
    val checkedAt = File(updateDir, "last-check")
    fun recordCheck() = runCatching {
        checkedAt.writeText(System.currentTimeMillis().toString())
    }
    if (System.currentTimeMillis() - checkedAt.lastModified() < CHECK_INTERVAL_MS) {
        return@withContext null
    }
    val processPath = runCatching {
        ProcessHandle.current().info().command().orElse(null)
    }.getOrNull()
    if (!autoUpdateEligible(platform, processPath, System.getenv())) {
        recordCheck()
        return@withContext null
    }
    // Unsupported architecture is decided locally, never by daily API calls.
    val arch = System.getProperty("os.arch")
    if (installerAssetName(platform, arch, "0.0") == null) {
        recordCheck()
        return@withContext null
    }

    try {
        val root = Json.parseToJsonElement(requestText(RELEASE_API)).jsonObject
        val version = parseVersionFromTag(
            root.getValue("tag_name").jsonPrimitive.content
        ) ?: error("Unrecognized release tag")
        if (compareVersions(version, TasksBuildConfig.VERSION_NAME) <= 0) {
            recordCheck()
            return@withContext null
        }
        val assets = root.getValue("assets").jsonArray.map { it.jsonObject }
        val installerName = installerAssetName(platform, arch, version)
            ?: run { recordCheck(); return@withContext null }
        fun assetUrl(name: String): String = assets.firstOrNull {
            it["name"]?.jsonPrimitive?.content == name
        }?.get("browser_download_url")?.jsonPrimitive?.content
            ?: error("Release $version has no $name")
        AvailableUpdate(
            version = version,
            installerName = installerName,
            installerUrl = assetUrl(installerName),
            checksumUrl = assetUrl(checksumAssetName(installerName)),
            platform = platform,
            dataDir = dataDir,
        )
    } catch (e: CancellationException) {
        throw e
    } catch (e: Exception) {
        // Backdate the attempt so a transient failure retries in an hour
        // instead of waiting the full interval, without checking on
        // every startup.
        recordCheck()
        runCatching {
            checkedAt.setLastModified(
                System.currentTimeMillis() - CHECK_INTERVAL_MS + FAILURE_RETRY_MS
            )
        }
        Logger.w(e, tag = TAG) { "Automatic update check failed" }
        null
    }
}

/**
 * Downloads the package the user agreed to and verifies its SHA-256
 * against the published checksum. The checksum comes from the same
 * release, so this detects corruption, not a compromised release.
 */
internal suspend fun downloadDesktopUpdate(available: AvailableUpdate): DesktopUpdate? =
    withContext(Dispatchers.IO) {
    val updateDir = File(available.dataDir, "updates").also { it.mkdirs() }
    val checkedAt = File(updateDir, "last-check")
    try {
        val expectedHash = SHA256.find(requestText(available.checksumUrl))?.value?.lowercase()
            ?: error("Release ${available.version} has an invalid checksum")
        val installer = File(updateDir, available.installerName)
        if (!installer.isFile || sha256(installer) != expectedHash) {
            downloadVerified(available.installerUrl, installer, expectedHash)
        }
        checkedAt.writeText(System.currentTimeMillis().toString())
        updateDir.listFiles()?.forEach { file ->
            if (file != installer && file != checkedAt) file.delete()
        }
        DesktopUpdate(available.version, installer, available.platform)
    } catch (e: CancellationException) {
        throw e
    } catch (e: Exception) {
        runCatching { checkedAt.writeText(System.currentTimeMillis().toString()) }
        Logger.w(e, tag = TAG) { "Automatic update download failed" }
        null
    }
}

internal fun checksumAssetName(installerName: String): String = "$installerName.sha256"

/**
 * Exact release asset for this platform/architecture, or null when the fork
 * publishes no auto-updatable package for it (macOS, Windows ARM64 MSI).
 * Asset names must match scripts/verify_desktop_release_artifacts.sh.
 */
internal fun installerAssetName(platform: Platform, arch: String?, version: String): String? {
    val normalized = arch?.lowercase().orEmpty()
    val isArm = normalized.contains("arm") || normalized.contains("aarch")
    val isX64 = normalized.contains("amd64") || normalized.contains("x86_64") || normalized == "x64"
    val packageVersion = if (version.count { it == '.' } < 2) "$version.0" else version
    return when (platform) {
        Platform.WINDOWS -> if (isX64) "tasks-org-windows-x64-$version.msi" else null
        Platform.LINUX -> when {
            isArm -> "tasksorg-llc-tasks-org_${packageVersion}_arm64.deb"
            isX64 -> "tasksorg-llc-tasks-org_${packageVersion}_amd64.deb"
            else -> null
        }
        Platform.MAC -> null
    }
}

/** Starts the verified native package. The caller should immediately finish the normal close. */
internal fun launchDesktopUpdate(update: DesktopUpdate): Boolean = runCatching {
    val command = when (update.platform) {
        Platform.WINDOWS -> listOf(
            "msiexec.exe",
            "/i",
            update.installer.absolutePath,
            "/passive",
            "/norestart",
        )
        // pkexec provides the required interactive privilege prompt without running the app itself
        // as root. dpkg upgrades the package in place once the application has closed.
        Platform.LINUX -> listOf("pkexec", "dpkg", "-i", update.installer.absolutePath)
        Platform.MAC -> error("Automatic updates are unavailable on macOS")
    }
    val process = ProcessBuilder(command).start()
    // An installer that exits immediately with an error never started; a
    // still-running process (msiexec service handoff, pkexec prompt) counts.
    if (process.waitFor(750, java.util.concurrent.TimeUnit.MILLISECONDS) &&
        process.exitValue() != 0
    ) {
        error("Installer exited with code ${process.exitValue()}")
    }
    true
}.onFailure { error ->
    Logger.e(error, tag = TAG) { "Could not launch desktop update ${update.version}" }
    // A failed launch must not consume the daily check: clear it so the
    // update is offered again on the next startup instead of silently
    // waiting 24 hours, and leave a marker of what happened.
    runCatching {
        val updateDir = update.installer.parentFile
        File(updateDir, "last-check").delete()
        File(updateDir, "update-failed").writeText(
            "${update.version}: ${error.message}\n"
        )
    }
}.getOrDefault(false)

internal fun compareVersions(left: String, right: String): Int {
    val leftParts = left.split('.', '-', '_').map { it.toIntOrNull() ?: 0 }
    val rightParts = right.split('.', '-', '_').map { it.toIntOrNull() ?: 0 }
    for (index in 0 until maxOf(leftParts.size, rightParts.size)) {
        val comparison = (leftParts.getOrNull(index) ?: 0)
            .compareTo(rightParts.getOrNull(index) ?: 0)
        if (comparison != 0) return comparison
    }
    return 0
}

private fun requestText(url: String): String = open(url).run {
    inputStream.bufferedReader(Charsets.UTF_8).use { it.readText() }
}

private fun downloadVerified(url: String, destination: File, expectedHash: String) {
    val temporary = File(destination.parentFile, "${destination.name}.part")
    try {
        open(url).inputStream.use { input ->
            temporary.outputStream().buffered().use(input::copyTo)
        }
        check(sha256(temporary) == expectedHash) { "Downloaded package checksum mismatch" }
        try {
            Files.move(
                temporary.toPath(),
                destination.toPath(),
                StandardCopyOption.ATOMIC_MOVE,
                StandardCopyOption.REPLACE_EXISTING,
            )
        } catch (_: Exception) {
            Files.move(
                temporary.toPath(),
                destination.toPath(),
                StandardCopyOption.REPLACE_EXISTING,
            )
        }
    } finally {
        temporary.delete()
    }
}

private fun open(url: String): HttpURLConnection =
    (URI(url).toURL().openConnection() as HttpURLConnection).apply {
        connectTimeout = 10_000
        readTimeout = 60_000
        instanceFollowRedirects = true
        setRequestProperty("Accept", "application/vnd.github+json")
        setRequestProperty("User-Agent", "Tasks.org-Desktop/${TasksBuildConfig.VERSION_NAME}")
        check(responseCode in 200..299) { "HTTP $responseCode from $url" }
    }

private fun sha256(file: File): String {
    val digest = MessageDigest.getInstance("SHA-256")
    file.inputStream().buffered().use { input ->
        val buffer = ByteArray(DEFAULT_BUFFER_SIZE)
        while (true) {
            val read = input.read(buffer)
            if (read < 0) break
            digest.update(buffer, 0, read)
        }
    }
    return digest.digest().joinToString("") { "%02x".format(it) }
}

/**
 * Extracts the version from a release tag regardless of prefix, so tag
 * renames (windows-v15.16 -> v15.18) never break auto-update again.
 */
internal fun parseVersionFromTag(tag: String): String? =
    Regex("""(\d+\.\d+(?:\.\d+)?)""").find(tag)?.groupValues?.get(1)
