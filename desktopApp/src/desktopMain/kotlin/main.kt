import androidx.compose.material3.MaterialTheme
import androidx.compose.runtime.DisposableEffect
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.compositeOver
import androidx.compose.ui.graphics.toArgb
import androidx.compose.runtime.collectAsState
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberCoroutineScope
import androidx.compose.runtime.setValue
import androidx.compose.runtime.snapshotFlow
import androidx.compose.ui.unit.DpSize
import androidx.compose.ui.unit.dp
import androidx.compose.ui.window.Window
import androidx.compose.ui.window.WindowPosition
import androidx.compose.ui.window.application
import androidx.compose.ui.window.rememberWindowState
import co.touchlab.kermit.Logger
import co.touchlab.kermit.Severity
import co.touchlab.kermit.platformLogWriter
import org.jetbrains.compose.resources.painterResource
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.FlowPreview
import kotlinx.coroutines.flow.MutableSharedFlow
import kotlinx.coroutines.flow.debounce
import kotlinx.coroutines.flow.distinctUntilChanged
import kotlinx.coroutines.flow.drop
import kotlinx.coroutines.launch
import kotlinx.coroutines.runBlocking
import kotlinx.coroutines.withTimeoutOrNull
import org.koin.compose.koinInject
import org.koin.core.context.startKoin
import org.koin.mp.KoinPlatform
import org.tasks.TasksBuildConfig
import org.tasks.analytics.AnalyticsEvents
import org.tasks.analytics.PostHogReporting
import org.tasks.analytics.Reporting
import org.tasks.App
import org.tasks.auth.TasksServerEnvironment
import org.tasks.broadcast.ComposeRefreshBroadcaster
import org.tasks.compose.StableWindowSize
import org.tasks.compose.isSearchShortcut
import org.tasks.themes.BaseTheme
import org.tasks.themes.TasksTheme
import org.tasks.themes.isDarkTheme
import org.tasks.jobs.BackgroundWork
import org.tasks.jobs.RefreshScheduler
import org.tasks.logging.installKermitJulHandler
import org.tasks.mcp.DesktopMcpServerController
import org.tasks.notifications.DesktopNotifier
import org.tasks.notifications.NotificationScheduler
import org.tasks.requestForeground
import org.tasks.setQuitting
import org.tasks.PlatformConfiguration
import org.tasks.TaskRequests
import org.tasks.preferences.AppPreferences
import org.tasks.preferences.TasksPreferences
import org.tasks.preferences.recordInstallIfNeeded
import org.tasks.service.UpgradeState
import org.tasks.service.Upgrader
import org.tasks.viewmodel.PendingTaskSaves
import org.tasks.http.EncryptedCookieStore
import at.bitfire.cert4android.DesktopUserDecisionRegistry
import org.tasks.ssl.TrustCertificateDialog
import org.tasks.sse.SseClient
import org.tasks.sync.SyncSource
import org.tasks.sync.microsoft.DefaultMicrosoftClientProvider
import org.tasks.sync.microsoft.MicrosoftClientProvider
import org.tasks.di.commonModule
import org.tasks.di.dataDir
import org.tasks.di.logDir
import org.tasks.di.platform
import org.tasks.di.platformModule
import org.tasks.update.DesktopUpdate
import org.tasks.update.launchDesktopUpdate
import org.tasks.update.checkDesktopUpdate
import org.tasks.update.downloadDesktopUpdate
import org.tasks.logging.FileLogWriter
import org.tasks.logging.logStartup
import java.awt.Desktop
import java.awt.Dimension
import java.awt.desktop.QuitStrategy
import java.awt.event.WindowEvent
import java.awt.event.WindowFocusListener
import java.io.File
import kotlin.system.exitProcess
import java.util.Locale
import java.io.RandomAccessFile
import java.net.InetAddress
import java.net.ServerSocket
import java.net.Socket
import java.nio.channels.FileChannel
import javax.swing.JOptionPane
import tasks.kmp.generated.resources.Res
import tasks.kmp.generated.resources.ic_round_icon
import org.tasks.extensions.openInBrowser
import org.tasks.extensions.step

private const val TAG = "main"

private val portFile = File(dataDir, ".ipc_port")
private val lockFile = File(dataDir, ".lock")
private var lockChannel: FileChannel? = null
private var ipcServer: ServerSocket? = null
private var ownIpcPort: Int? = null

private enum class LockResult { ACQUIRED, HELD_BY_OTHER, IO_ERROR }

/**
 * tryLock() returning null means a live process holds the lock; there is
 * no "stale lock" state. Only an I/O error may fall through to starting
 * without the lock, because then no other instance is proven to exist.
 */
private fun acquireLock(): LockResult {
    var channel: FileChannel? = null
    return try {
        lockFile.parentFile?.mkdirs()
        channel = RandomAccessFile(lockFile, "rw").channel
        if (channel.tryLock() != null) {
            lockChannel = channel
            LockResult.ACQUIRED
        } else {
            channel.close()
            LockResult.HELD_BY_OTHER
        }
    } catch (e: Exception) {
        channel?.close()
        Logger.e(e) { "Failed to acquire lock" }
        LockResult.IO_ERROR
    }
}

private fun signalExistingInstance(): Boolean {
    // The holder may not have published its port yet; retry briefly and
    // require an acknowledgement byte before trusting the signal.
    repeat(20) {
        try {
            val port = portFile.readText().trim().toInt()
            Socket(InetAddress.getLoopbackAddress(), port).use { socket ->
                socket.soTimeout = 1_000
                socket.getOutputStream().write(1)
                socket.getOutputStream().flush()
                if (socket.getInputStream().read() == 2) {
                    return true
                }
            }
        } catch (e: Exception) {
            Logger.w(e) { "Failed to signal existing instance" }
        }
        Thread.sleep(250)
    }
    return false
}

private fun startIpcServer() {
    val server = ServerSocket(0, 1, InetAddress.getLoopbackAddress())
    ipcServer = server
    ownIpcPort = server.localPort
    portFile.writeText(server.localPort.toString())
    val thread = Thread({
        while (true) {
            try {
                server.accept().use { socket ->
                    socket.getInputStream().read()
                    socket.getOutputStream().write(2)
                    socket.getOutputStream().flush()
                }
                requestForeground()
            } catch (e: Exception) {
                if (!server.isClosed) {
                    Logger.w(e) { "IPC server stopped" }
                }
                break
            }
        }
    }, "ipc-server")
    thread.isDaemon = true
    thread.start()
}

private val MIN_WIDTH = 400.dp
private val MIN_HEIGHT = 300.dp
private val DEFAULT_WIDTH = 800.dp
private val DEFAULT_HEIGHT = 600.dp
// Only a backstop against a save that never returns. Expiring it kills the JVM mid-write, so it has
// to be longer than a save that reaches the calendar provider and sync adapters can plausibly take.
private const val SHUTDOWN_SAVE_TIMEOUT_MS = 10_000L

@OptIn(FlowPreview::class)
fun main() {
    System.setProperty("apple.awt.application.appearance", "system")
    when (acquireLock()) {
        LockResult.ACQUIRED -> startIpcServer()
        LockResult.HELD_BY_OTHER -> {
            // A live instance owns this data directory. Signal it and exit
            // even if signalling fails: two processes on one database is
            // worse than a missed foreground request.
            signalExistingInstance()
            return
        }
        LockResult.IO_ERROR -> {
            // If another instance answers, it owns the data directory.
            if (signalExistingInstance()) return
            // Continue without IPC: publishing our port would overwrite a
            // possibly-live instance's port file.
            Logger.w { "Lock could not be taken due to an I/O error. Continuing without IPC." }
        }
    }
    org.tasks.caldav.CaldavClient.registerFactories()
    Logger.setMinSeverity(if (TasksBuildConfig.DEBUG) Severity.Verbose else Severity.Debug)
    val fileLogWriter = FileLogWriter(logDir)
    Logger.setLogWriters(
        buildList {
            if (TasksBuildConfig.DEBUG) add(platformLogWriter())
            add(fileLogWriter)
        }
    )
    installKermitJulHandler()
    logStartup()

    startKoin {
        modules(commonModule, platformModule())
    }
    val koin = KoinPlatform.getKoin()
    val versionCode = koin.get<PlatformConfiguration>().versionCode
    runBlocking {
        try {
            koin.get<AppPreferences>().recordInstallIfNeeded(versionCode)
        } catch (e: CancellationException) {
            throw e
        } catch (e: Exception) {
            Logger.w(e) { "Failed to record install metadata" }
        }
        koin.get<TasksPreferences>()
            .get(TasksPreferences.languageTag, "")
            .takeIf { it.isNotBlank() }
            ?.let { runCatching { Locale.forLanguageTag(it) }.getOrNull() }
            ?.takeIf { it.language.isNotBlank() }
            ?.let { Locale.setDefault(it) }
    }
    val appScope = koin.get<CoroutineScope>()
    val upgradeState = koin.get<UpgradeState>()
    upgradeState.launch(appScope) {
        try {
            koin.get<Upgrader>().upgrade(versionCode)
        } catch (e: CancellationException) {
            throw e
        } catch (e: Throwable) {
            Logger.e(e, tag = TAG) { "Upgrade failed" }
            koin.get<Reporting>().reportException(e, fatal = true)
            exitProcess(1)
        }
    }
    appScope.launch(Dispatchers.IO) {
        upgradeState.awaitReady("MCP server")
        step(TAG, "start the MCP server") {
            koin.get<DesktopMcpServerController>().initialize()
        }
    }
    // Cmd+Q on macOS goes through here rather than through the window: the JDK's default quit
    // strategy calls System.exit directly, so no window ever sees a close request and none of the
    // commit-and-wait below in onCloseRequest runs. Closing the windows instead routes it through
    // exactly the same path as clicking the close button.
    if (Desktop.isDesktopSupported()) {
        val desktop = Desktop.getDesktop()
        if (desktop.isSupported(Desktop.Action.APP_QUIT_STRATEGY)) {
            try {
                desktop.setQuitStrategy(QuitStrategy.CLOSE_ALL_WINDOWS)
            } catch (e: Exception) {
                Logger.w(e) { "Failed to set quit strategy" }
            }
        }
    }
    Runtime.getRuntime().addShutdownHook(Thread {
        fileLogWriter.beginShutdown()
        Logger.i(tag = TAG) { "Shutting down" }
        step(TAG, "commit pending saves") {
            val pendingSaves = koin.get<PendingTaskSaves>()
            pendingSaves.flushPending()
            runBlocking {
                if (withTimeoutOrNull(SHUTDOWN_SAVE_TIMEOUT_MS) { pendingSaves.awaitIdle() } == null) {
                    Logger.w { "Timed out waiting for pending saves during shutdown" }
                }
            }
        }
        step(TAG, "stop the notification scheduler") {
            runBlocking { koin.get<NotificationScheduler>().stop() }
        }
        step(TAG, "close notifications") {
            runBlocking { koin.get<DesktopNotifier>().shutdown() }
        }
        step(TAG, "stop the MCP server") {
            runBlocking { koin.get<DesktopMcpServerController>().shutdown() }
        }
        step(TAG, "close the Microsoft client") {
            runBlocking { (koin.get<MicrosoftClientProvider>() as? DefaultMicrosoftClientProvider)?.close() }
        }
        step(TAG, "flush cookies") { runBlocking { EncryptedCookieStore.flushAll() } }
        step(TAG, "close reporting") { (koin.get<Reporting>() as? PostHogReporting)?.close() }
        step(TAG, "release the single instance lock") {
            ipcServer?.close()
            // Delete only files this process owns.
            if (ownIpcPort != null &&
                runCatching { portFile.readText().trim().toInt() }.getOrNull() == ownIpcPort
            ) {
                portFile.delete()
            }
            // Never delete the lock file: closing releases the lock, and
            // deleting races a successor that already acquired it.
            lockChannel?.close()
        }
        Logger.i(tag = TAG) { "Shutdown complete" }
    })

    application {
        val preferences = koinInject<TasksPreferences>()
        val pendingSaves = koinInject<PendingTaskSaves>()
        val taskRequests = koinInject<TaskRequests>()
        val shutdownScope = rememberCoroutineScope()
        var closing by remember { mutableStateOf(false) }
        var pendingUpdate by remember { mutableStateOf<DesktopUpdate?>(null) }
        val searchShortcuts = remember { MutableSharedFlow<Unit>(extraBufferCapacity = 1) }
        val windowState = rememberWindowState(size = DpSize(DEFAULT_WIDTH, DEFAULT_HEIGHT))
        var windowReady by remember { mutableStateOf(false) }
        // Restore saved window size and position before showing the window
        LaunchedEffect(Unit) {
            val w = preferences.get(TasksPreferences.windowWidth, 0)
            val h = preferences.get(TasksPreferences.windowHeight, 0)
            if (w > 0 && h > 0) {
                windowState.size = DpSize(
                    maxOf(w.dp, MIN_WIDTH),
                    maxOf(h.dp, MIN_HEIGHT),
                )
            }
            val x = preferences.get(TasksPreferences.windowX, Int.MIN_VALUE)
            val y = preferences.get(TasksPreferences.windowY, Int.MIN_VALUE)
            if (x != Int.MIN_VALUE && y != Int.MIN_VALUE) {
                windowState.position = WindowPosition(x.dp, y.dp)
            }
            windowReady = true
        }
        // Persist window size and position on changes
        LaunchedEffect(Unit) {
            snapshotFlow { windowState.size to windowState.position }
                .drop(1)
                .debounce(500)
                .collect { (size, position) ->
                    preferences.set(TasksPreferences.windowWidth, size.width.value.toInt())
                    preferences.set(TasksPreferences.windowHeight, size.height.value.toInt())
                    if (position is WindowPosition.Absolute) {
                        preferences.set(TasksPreferences.windowX, position.x.value.toInt())
                        preferences.set(TasksPreferences.windowY, position.y.value.toInt())
                    }
                }
        }
        Window(
            // This fires while the composition is still alive, so no editor has been cleared or
            // stopped and nothing is enqueued yet: ask any open editor to commit first, then give
            // that save a moment to land before tearing the JVM down.
            onCloseRequest = {
                if (!closing) {
                    closing = true
                    setQuitting(true)
                    taskRequests.acceptOpenRequests(false)
                    // The monotonic count, not the one the snackbar acknowledges: that one goes
                    // down too, and App's snackbar loop is still running while this waits below - so
                    // an acknowledgement landing in between made a real shutdown failure compare
                    // equal to the snapshot, and the quit went ahead with the edit lost.
                    val failuresBefore = pendingSaves.totalSaveFailures.value
                    pendingSaves.flushPending()
                    shutdownScope.launch {
                        if (withTimeoutOrNull(SHUTDOWN_SAVE_TIMEOUT_MS) { pendingSaves.awaitIdle() } == null) {
                            Logger.w { "Timed out waiting for pending saves, exiting anyway" }
                        }
                        // A failed save has nowhere to be reported once the process is gone: the
                        // window is already hidden and the count it publishes only ever reaches a
                        // snackbar. So the quit is abandoned instead, and the window comes back with
                        // the edit still in it and the error on screen.
                        if (pendingSaves.totalSaveFailures.value > failuresBefore) {
                            Logger.w { "Save failed while closing, staying open to report it" }
                            // The composition is still running behind the hidden window, so the
                            // snackbar it owns can have shown and acknowledged this failure to an
                            // empty screen while we waited. Re-report it if nothing is owed any
                            // more, or the window comes back with no explanation on it.
                            if (pendingSaves.saveFailures.value == 0) {
                                pendingSaves.reportSaveFailure()
                            }
                            closing = false
                            setQuitting(false)
                            taskRequests.acceptOpenRequests(true)
                            return@launch
                        }
                        pendingUpdate?.let { update ->
                            pendingUpdate = null
                            if (!launchDesktopUpdate(update)) {
                                closing = false
                                setQuitting(false)
                                taskRequests.acceptOpenRequests(true)
                                return@launch
                            }
                        }
                        exitApplication()
                    }
                }
            },
            title = "Tasks.org",
            icon = painterResource(Res.drawable.ic_round_icon),
            state = windowState,
            // Hidden the moment the user asks to quit. The flush above has already read what the
            // open editor was holding and there is no second one, so anything typed after it would
            // be lost silently - and a save slow enough to notice would read as a hung window.
            visible = windowReady && !closing,
            onPreviewKeyEvent = { event ->
                event.isSearchShortcut() &&
                    searchShortcuts.subscriptionCount.value > 0 &&
                    searchShortcuts.tryEmit(Unit)
            },
        ) {
            window.minimumSize = Dimension(MIN_WIDTH.value.toInt(), MIN_HEIGHT.value.toInt())
            val baseTheme by remember { preferences.flow(TasksPreferences.theme, BaseTheme.DEFAULT) }
                .collectAsState(BaseTheme.DEFAULT)
            TasksTheme(theme = baseTheme) {
                val darkTitleBar = isDarkTheme(baseTheme)
                val titleBarColor = MaterialTheme.colorScheme.surface.compositeOver(Color.Black)
                LaunchedEffect(window, darkTitleBar, titleBarColor) {
                    window.background = java.awt.Color(titleBarColor.toArgb())
                    window.rootPane.putClientProperty("apple.awt.transparentTitleBar", true)
                    window.rootPane.putClientProperty(
                        "apple.awt.windowAppearance",
                        if (darkTitleBar) "NSAppearanceNameDarkAqua" else "NSAppearanceNameAqua",
                    )
                }
            }
            val reporting = koinInject<Reporting>()
            val sseClient = koinInject<SseClient>()
            val backgroundWork = koinInject<BackgroundWork>()
            val platformConfig = koinInject<PlatformConfiguration>()
            val notificationScheduler = koinInject<NotificationScheduler>()
            val refreshScheduler = koinInject<RefreshScheduler>()
            val notifier = koinInject<DesktopNotifier>()
            val refreshBroadcaster = koinInject<ComposeRefreshBroadcaster>()
            val lifecycleScope = rememberCoroutineScope()
            LaunchedEffect(Unit) {
                // Check first, download only after the user agrees.
                val available = checkDesktopUpdate(dataDir, platform()) ?: return@LaunchedEffect
                val install = JOptionPane.showConfirmDialog(
                    window,
                    "Tasks.org ${available.version} のアップデートがあります。今すぐインストールしますか？",
                    "Tasks.org アップデート",
                    JOptionPane.YES_NO_OPTION,
                    JOptionPane.INFORMATION_MESSAGE,
                )
                if (install == JOptionPane.YES_OPTION) {
                    val update = downloadDesktopUpdate(available) ?: return@LaunchedEffect
                    pendingUpdate = update
                    window.dispatchEvent(WindowEvent(window, WindowEvent.WINDOW_CLOSING))
                }
            }
            LaunchedEffect(Unit) {
                Thread.setDefaultUncaughtExceptionHandler { _, throwable ->
                    reporting.reportException(throwable, fatal = true)
                }
                reporting.logEvent(
                    AnalyticsEvents.APP_OPENED,
                    AnalyticsEvents.PARAM_FROM_BACKGROUND to false,
                )
                upgradeState.awaitReady("Desktop startup")
                sseClient.start()
                refreshScheduler.start(lifecycleScope, Dispatchers.Default)
                if (platformConfig.supportsNotifications) {
                    notificationScheduler.start(lifecycleScope, Dispatchers.Default) {
                        notifier.reconcileNotifications()
                    }
                }
            }
            LaunchedEffect(Unit) {
                if (!platformConfig.supportsNotifications) {
                    return@LaunchedEffect
                }
                launch { notifier.requestPermissionIfNeeded() }
                refreshBroadcaster.refreshes.collect {
                    launch { notifier.requestPermissionIfNeeded() }
                }
            }
            LaunchedEffect(Unit) {
                if (!platformConfig.supportsNotifications) {
                    return@LaunchedEffect
                }
                refreshBroadcaster.refreshes.collect { notificationScheduler.signal() }
            }
            LaunchedEffect(Unit) {
                if (!platformConfig.supportsNotifications) {
                    return@LaunchedEffect
                }
                preferences.flow(TasksPreferences.notificationsEnabled, true)
                    .distinctUntilChanged()
                    .drop(1)
                    .collect { notificationScheduler.signal() }
            }
            DisposableEffect(window) {
                var backgrounded = false
                val focusListener = object : WindowFocusListener {
                    override fun windowGainedFocus(e: WindowEvent?) {
                        if (backgrounded) {
                            backgrounded = false
                            reporting.logEvent(
                                AnalyticsEvents.APP_OPENED,
                                AnalyticsEvents.PARAM_FROM_BACKGROUND to true,
                            )
                            sseClient.reconnect()
                            refreshScheduler.signal()
                            notificationScheduler.signal()
                            lifecycleScope.launch {
                                backgroundWork.sync(SyncSource.APP_RESUME)
                            }
                        }
                    }

                    override fun windowLostFocus(e: WindowEvent?) {
                        if (!backgrounded) {
                            backgrounded = true
                            reporting.logEvent(AnalyticsEvents.APP_BACKGROUNDED)
                        }
                    }
                }
                window.addWindowFocusListener(focusListener)
                onDispose {
                    window.removeWindowFocusListener(focusListener)
                }
            }
            val userDecisionRegistry = koinInject<DesktopUserDecisionRegistry>()
            TrustCertificateDialog(userDecisionRegistry)
            val serverEnv = koinInject<TasksServerEnvironment>()
            val scope = rememberCoroutineScope()
            var currentEnv by remember { mutableStateOf(serverEnv.currentEnvironment) }
            StableWindowSize {
                App(
                    searchShortcuts = searchShortcuts,
                    openUrl = { url ->
                        openInBrowser(url)
                    },
                    environments = serverEnv.environments,
                    currentEnvironment = currentEnv,
                    onSelectEnvironment = { env ->
                        scope.launch {
                            serverEnv.setEnvironment(env)
                            currentEnv = env
                        }
                    },
                )
            }
        }
    }
}
