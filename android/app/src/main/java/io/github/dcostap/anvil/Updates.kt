package io.github.dcostap.anvil

import android.app.PendingIntent
import android.app.job.JobInfo
import android.app.job.JobParameters
import android.app.job.JobScheduler
import android.app.job.JobService
import android.content.BroadcastReceiver
import android.content.ComponentName
import android.content.Context
import android.content.Intent
import android.content.pm.ApplicationInfo
import android.content.pm.PackageInstaller
import android.net.ConnectivityManager
import android.os.Build
import android.os.SystemClock
import android.util.Log
import android.widget.Toast
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.setValue
import androidx.core.content.IntentCompat
import org.json.JSONObject
import java.io.File
import java.net.HttpURLConnection
import java.net.URL
import java.security.MessageDigest
import java.util.concurrent.ConcurrentHashMap
import kotlin.concurrent.thread

// The app updates itself from the GitHub releases, as the desktop does. A job checks the latest stable release at most
// once an hour, downloads its APK on an unmetered network and checks its size, SHA-256 digest, package and version.
// The APK installs when the app has not shown for a minute and does not record. Android installs it without a question
// when the user allowed Anvil to install apps. Otherwise home shows the version with Install, which asks Android.

internal data class Release(val version: String, val code: Long, val url: String, val sha256: String, val size: Long)

private const val TAG = "AnvilUpdate"
private const val REPOSITORY = "dcostap/anvil-editor"
private const val ASSET = "anvil-companion.apk"
private const val HOUR = 60 * 60 * 1000L
// How long the app must be out of view before it installs, so a quick switch to another app does not restart it.
internal const val UPDATE_IDLE = 60 * 1000L

// The latest release from GitHub's JSON, when it is stable, newer than `installed` and its APK is ready.
internal fun newerRelease(json: String, installed: Long): Release? {
    val release = JSONObject(json)
    if (release.optBoolean("draft", true) || release.optBoolean("prerelease", true)) return null
    val tag = release.optString("tag_name")
    val parts = Regex("v(\\d{1,4})\\.(\\d{1,3})\\.(\\d{1,3})").matchEntire(tag)?.groupValues?.drop(1)?.map { it.toLong() } ?: return null
    val code = parts[0] * 1_000_000 + parts[1] * 1_000 + parts[2]
    if (code <= installed) return null
    val url = "https://github.com/$REPOSITORY/releases/download/$tag/$ASSET"
    val assets = release.optJSONArray("assets") ?: return null
    for (index in 0 until assets.length()) {
        val asset = assets.optJSONObject(index) ?: continue
        if (asset.optString("name") != ASSET) continue
        val hash = Regex("sha256:([0-9a-fA-F]{64})").matchEntire(asset.optString("digest"))?.groupValues?.get(1) ?: return null
        val size = asset.optLong("size")
        if (asset.optString("state") != "uploaded" || asset.optString("browser_download_url") != url || size !in 1..512L * 1024 * 1024) return null
        return Release(tag.drop(1), code, url, hash.lowercase(), size)
    }
    return null
}

internal object Updates {
    // The downloaded version that waits for the user's Install on home.
    var asking by mutableStateOf<String?>(null)
        private set

    // When the app's window showed or hid, by the elapsed clock. A new process has never shown.
    @Volatile var shown = false
    @Volatile private var hidden = 0L

    fun show(context: Context, visible: Boolean) {
        shown = visible
        hidden = SystemClock.elapsedRealtime()
        if (visible) {
            ready(context)
            asking = prefs(context).getString("asking", null)
            UpdateJob.schedule(context)
        } else if (ready(context) != null) UpdateJob.install(context)
    }

    fun enabled(context: Context) = context.applicationInfo.flags and ApplicationInfo.FLAG_DEBUGGABLE == 0

    fun due(context: Context) = System.currentTimeMillis() - prefs(context).getLong("checked", 0) !in 0 until HOUR

    private fun prefs(context: Context) = context.getSharedPreferences("updates", Context.MODE_PRIVATE)
    private fun apk(context: Context) = File(context.noBackupFilesDir, "update.apk")
    private fun installed(context: Context) = context.packageManager.getPackageInfo(context.packageName, 0).longVersionCode
    private fun idle() = !shown && (hidden == 0L || SystemClock.elapsedRealtime() - hidden >= UPDATE_IDLE) &&
        RecordingService.take == null && SpeechService.current == null

    // The version of the downloaded APK, while it is newer than the app.
    private fun ready(context: Context): String? {
        val prefs = prefs(context)
        val version = prefs.getString("ready", null) ?: return null
        if (prefs.getLong("code", 0) > installed(context) && apk(context).isFile) return version
        forget(context)
        return null
    }

    fun forget(context: Context) {
        apk(context).delete()
        prefs(context).edit().remove("ready").remove("code").remove("asking").apply()
        asking = null
    }

    fun ask(context: Context, version: String?) {
        prefs(context).edit().putString("asking", version).apply()
        asking = version
    }

    // Checks GitHub when a check is due, then installs a downloaded update while the app is idle. Blocks.
    fun run(context: Context, stopped: () -> Boolean) = synchronized(this) {
        if (!enabled(context)) return
        ready(context)
        if (due(context)) {
            prefs(context).edit().putLong("checked", System.currentTimeMillis()).apply()
            try { fetch(context, stopped) } catch (e: Exception) { Log.d(TAG, "Cannot check for updates: $e") }
        }
        if (idle() && prefs(context).getString("asking", null) == null && ready(context) != null && !stopped()) install(context)
    }

    // The user's Install on home. Android asks the user when it must.
    fun confirm(context: Context) {
        thread(name = TAG) { synchronized(this) { if (ready(context) != null) install(context) } }
    }

    private fun fetch(context: Context, stopped: () -> Boolean) {
        val prefs = prefs(context)
        val json = get(URL("https://api.github.com/repos/$REPOSITORY/releases/latest")).use { String(it.readBytes()) }
        val release = newerRelease(json, installed(context)) ?: return
        if (release.code == prefs.getLong("failed", 0) || release.code == prefs.getLong("code", 0) && apk(context).isFile) return
        if (context.getSystemService(ConnectivityManager::class.java).isActiveNetworkMetered) {
            // The APK is large: download it once Wi-Fi or another unmetered network connects.
            prefs.edit().remove("checked").apply()
            UpdateJob.unmetered(context)
            return
        }
        val part = File(context.noBackupFilesDir, "update.apk.part")
        try {
            val digest = MessageDigest.getInstance("SHA-256")
            var count = 0L
            get(URL(release.url)).use { input -> part.outputStream().use { output ->
                val buffer = ByteArray(64 * 1024)
                while (true) {
                    if (stopped()) return
                    val read = input.read(buffer)
                    if (read < 0) break
                    count += read
                    if (count > release.size) error("The APK is larger than the release says")
                    digest.update(buffer, 0, read)
                    output.write(buffer, 0, read)
                }
            } }
            val hash = digest.digest().joinToString("") { "%02x".format(it) }
            if (count != release.size || hash != release.sha256) error("The APK does not match its release digest")
            val info = context.packageManager.getPackageArchiveInfo(part.path, 0)
            if (info?.packageName != context.packageName || info.longVersionCode != release.code) error("The APK is not Anvil ${release.version}")
            if (!part.renameTo(apk(context))) error("Cannot keep the APK")
            prefs.edit().putString("ready", release.version).putLong("code", release.code).remove("asking").apply()
            asking = null
            Log.d(TAG, "Anvil ${release.version} is ready")
        } finally {
            part.delete()
        }
    }

    private fun get(url: URL) = (url.openConnection() as HttpURLConnection).run {
        connectTimeout = 15_000
        readTimeout = 30_000
        setRequestProperty("Accept", "application/vnd.github+json")
        setRequestProperty("User-Agent", "Anvil")
        if (responseCode != 200) { disconnect(); error("HTTP $responseCode from ${url.host}") }
        inputStream
    }

    // Gives the APK to Android. The app ends when the update installs; UpdateReceiver gets the other results.
    private fun install(context: Context) {
        val version = ready(context) ?: return
        val installer = context.packageManager.packageInstaller
        for (old in installer.mySessions) try { installer.abandonSession(old.sessionId) } catch (_: Exception) {}
        val file = apk(context)
        val params = PackageInstaller.SessionParams(PackageInstaller.SessionParams.MODE_FULL_INSTALL).apply {
            setAppPackageName(context.packageName)
            setSize(file.length())
            if (Build.VERSION.SDK_INT >= 31) setRequireUserAction(PackageInstaller.SessionParams.USER_ACTION_NOT_REQUIRED)
        }
        try {
            val id = installer.createSession(params)
            installer.openSession(id).use { session ->
                session.openWrite("anvil.apk", 0, file.length()).use { output ->
                    file.inputStream().use { it.copyTo(output, 64 * 1024) }
                    session.fsync(output)
                }
                val result = Intent(context, UpdateReceiver::class.java).setAction(UpdateReceiver.RESULT).putExtra("version", version)
                session.commit(PendingIntent.getBroadcast(context, 0, result,
                    PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_MUTABLE).intentSender)
            }
            Log.d(TAG, "Installing Anvil $version")
        } catch (e: Exception) {
            Log.d(TAG, "Cannot install Anvil $version: $e")
        }
    }

    fun failed(context: Context, version: String?) {
        prefs(context).edit().putLong("failed", prefs(context).getLong("code", 0)).apply()
        forget(context)
        if (shown) Toast.makeText(context, "Cannot update to Anvil $version", Toast.LENGTH_LONG).show()
    }
}

// Android's answer to an install, and the start after an update.
class UpdateReceiver : BroadcastReceiver() {
    override fun onReceive(context: Context, intent: Intent) {
        if (intent.action == Intent.ACTION_MY_PACKAGE_REPLACED) {
            Updates.forget(context)
            // Android ended the app for the update. Follow the sessions again.
            if (FollowStore(context).load().isNotEmpty()) FollowService.start(context)
            return
        }
        if (intent.action != RESULT) return
        val version = intent.getStringExtra("version")
        val status = intent.getIntExtra(PackageInstaller.EXTRA_STATUS, PackageInstaller.STATUS_FAILURE)
        Log.d(TAG, "Install of Anvil $version: $status ${intent.getStringExtra(PackageInstaller.EXTRA_STATUS_MESSAGE).orEmpty()}")
        when (status) {
            PackageInstaller.STATUS_SUCCESS -> {}
            PackageInstaller.STATUS_PENDING_USER_ACTION -> {
                val question = IntentCompat.getParcelableExtra(intent, Intent.EXTRA_INTENT, Intent::class.java)
                if (Updates.shown && question != null) context.startActivity(question.addFlags(Intent.FLAG_ACTIVITY_NEW_TASK))
                else {
                    // Android cannot ask the user while the app does not show. Home offers the update instead.
                    try { context.packageManager.packageInstaller.abandonSession(intent.getIntExtra(PackageInstaller.EXTRA_SESSION_ID, -1)) }
                    catch (_: Exception) {}
                    Updates.ask(context, version)
                }
            }
            // The user said no to Android's question.
            PackageInstaller.STATUS_FAILURE_ABORTED -> Updates.ask(context, version)
            else -> Updates.failed(context, version)
        }
    }

    companion object {
        const val RESULT = "io.github.dcostap.anvil.UPDATE_RESULT"
    }
}

// Runs Updates.run: every 6 hours, when the app shows, on an unmetered network for a waiting download, and after the
// app hides.
class UpdateJob : JobService() {
    private val stops = ConcurrentHashMap<Int, Boolean>()

    override fun onStartJob(params: JobParameters): Boolean {
        stops[params.jobId] = false
        thread(name = TAG) {
            try { Updates.run(this) { stops[params.jobId] == true } }
            catch (e: Exception) { Log.d(TAG, "Update job failed: $e") }
            finally { stops.remove(params.jobId); jobFinished(params, false) }
        }
        return true
    }

    override fun onStopJob(params: JobParameters): Boolean {
        stops[params.jobId] = true
        return false
    }

    companion object {
        private const val PERIODIC = 0x7570_0001
        private const val CHECK = 0x7570_0002
        private const val INSTALL = 0x7570_0003

        private fun job(context: Context, id: Int) = JobInfo.Builder(id, ComponentName(context, UpdateJob::class.java))
        private fun schedule(context: Context, job: JobInfo) {
            if (!Updates.enabled(context)) return
            try { context.getSystemService(JobScheduler::class.java).schedule(job) }
            catch (e: Exception) { Log.d(TAG, "Cannot schedule the update job: $e") }
        }

        fun schedule(context: Context) {
            val jobs = context.getSystemService(JobScheduler::class.java)
            if (jobs.getPendingJob(PERIODIC) == null) schedule(context, job(context, PERIODIC).setPeriodic(6 * HOUR)
                .setRequiredNetworkType(JobInfo.NETWORK_TYPE_ANY).setPersisted(true).build())
            if (Updates.due(context)) schedule(context, job(context, CHECK).setRequiredNetworkType(JobInfo.NETWORK_TYPE_ANY).build())
        }

        fun unmetered(context: Context) =
            schedule(context, job(context, CHECK).setRequiredNetworkType(JobInfo.NETWORK_TYPE_UNMETERED).build())

        fun install(context: Context) = schedule(context, job(context, INSTALL).setMinimumLatency(UPDATE_IDLE).build())
    }
}
