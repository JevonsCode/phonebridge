package dev.phonebridge.phonebridge

import android.app.Notification
import android.app.KeyguardManager
import android.os.PowerManager
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent
import android.net.ConnectivityManager
import android.net.Network
import android.os.Build
import android.os.Handler
import android.os.Looper
import android.os.SystemClock
import okhttp3.OkHttpClient
import okhttp3.Request
import okhttp3.Response
import okhttp3.WebSocket
import okhttp3.WebSocketListener
import okio.ByteString
import org.json.JSONArray
import org.json.JSONObject
import java.util.UUID
import java.util.concurrent.TimeUnit

/** Main-thread connection manager. Selection, transport life and executing authority are independent. */
object BridgeSession {
    val main = Handler(Looper.getMainLooper())
    var service: PhoneAccessibilityService? = null
        private set
    private data class Transport(val id: String, var record: TrustedPairing, val serial: Long,
        var socket: WebSocket? = null, var fileChannel: RelayFileChannel? = null, var client: OkHttpClient? = null,
        var tailnetProbe: okhttp3.Call? = null, var network: Network? = null,
        var peerPhoneCount: Int = 1, var viaTailnet: Boolean = false,
        var connected: Boolean = false, var connecting: Boolean = false,
        var negotiatedV2: Boolean = false, var legacyNeedsObservation: Boolean = false,
        var error: String = "", var retryAttempt: Int = 0, var retry: Runnable? = null,
        var connectTimeout: Runnable? = null, var viaUsb: Boolean = false,
        val standby: Boolean = false)
    private data class Operation(val id: String, val method: String, val transport: Transport,
        val lease: ControlLeaseManager.Lease, val record: TrustedPairing, val generation: Long,
        var timeout: Runnable? = null, var replied: Boolean = false, var invalidated: Boolean = false,
        val socket: WebSocket? = transport.socket)
    private val transports = linkedMapOf<String, Transport>()
    private val presenceRequests = mutableMapOf<String, WebSocket>()
    private val presenceAttempts = mutableMapOf<String, Long>()
    private val presenceVerified = mutableMapOf<String, Long>()

    fun bindPresence(phone: String, registration: String, key: String) {
        requireOwnerUnlocked()
        require(phone == deviceId && registration.isNotEmpty() && key.matches(Regex("[A-Za-z0-9_-]{43}")))
        val computer = computers.entries.singleOrNull { it.pairing.registrationId == registration }
            ?: throw BridgeFailure("NO_SAVED_PAIRING", "这个码不属于本机已配对的电脑")
        require(computer.pairing.presenceKey.isEmpty() || computer.pairing.presenceKey == key) { "公网配对密钥不匹配" }
        if (computer.pairing.presenceKey != key) {
            updateTrust { store!!.update(computer.id, computer.pairing.copy(presenceKey = key)) }
            transports[computer.id]?.record = entry(computer.id)!!.pairing
        }
        checkPresence(computer.id)
    }

    private fun checkPresence(id: String) {
        val record = entry(id)?.pairing ?: return
        if (!record.resumeAllowed || record.presenceKey.isEmpty() || service == null || presenceRequests.containsKey(id)) return
        if (runCatching { requireOwnerUnlocked() }.isFailure) return
        val now = SystemClock.elapsedRealtime()
        if (presenceAttempts[id]?.let { now - it < 60000 } == true) return
        presenceAttempts[id] = now
        val origin = context?.getString(R.string.presence_origin)?.takeIf { it.isNotBlank() } ?: return
        val probe = RelayPresence.check(record.presenceKey, origin) { socket -> main.post {
            val saved = entry(id)?.pairing
            if (presenceRequests[id] === socket && saved?.resumeAllowed == true && saved.presenceKey == record.presenceKey)
                presenceVerified[id] = SystemClock.elapsedRealtime()
        } }
        presenceRequests[id] = probe
        main.postDelayed({ if (presenceRequests[id] === probe) presenceRequests.remove(id)?.cancel() }, 12000)
    }
    private fun stopPresence(id: String) {
        presenceRequests.remove(id)?.cancel()
        presenceAttempts.remove(id)
        presenceVerified.remove(id)
    }
    private val discovery = TrustedComputerDiscovery()
    private val discoveries = mutableMapOf<String, TrustedComputerDiscovery.Attempt>()
    private val discoveryTimes = mutableMapOf<String, Long>()
    private val automaticStarts = mutableMapOf<String, DesktopServiceRecovery>()
    val localUse = LocalPhoneUse(SystemClock::uptimeMillis)
    private val usbHints = UsbLinkHints(SystemClock::elapsedRealtime)
    private var controlStartedAt = 0L
    private var lastNotification: String? = null
    // USB data link to a computer, and the last USB hint from a PhoneBridge desktop (elapsed ms).
    private var usbHostSince: Long? = null
    private var lastUsbHintAt = 0L
    private val control = ControlLeaseManager(SystemClock::elapsedRealtime, localUseActive = { localUse.active })
    private val operationScope = SessionOperationScope()
    private var lastAuthority: ControlLeaseManager.Lease? = null
    private var lastWaitingCount = 0
    private var execution: Operation? = null
    private var serial = 0L
    /** Remains bound to the dispatched operation until its completion settles the executor fence. */
    val generation: Long get() = operationScope.generation
    val connected: Boolean get() = transports.values.any { it.connected }
    val actionsEnabled: Boolean get() = execution?.let { !it.invalidated && it.record.actionsEnabled }
        ?: (selectedTransport()?.let { !it.standby && it.record.actionsEnabled && it.connected } == true)
    private var context: Context? = null
    private var store: TrustedPairingStore? = null
    private var loaded = false
    private var computers = TrustedComputers()
    var appAccessOpen = false
        private set
    val appAccessBlocked: Boolean get() = AppAccessPolicy.blocksRemote(appAccessOpen,
        context?.let { AutomationPreferences.protectConnectionControls(it) } ?: false)
    // Local editor lifetime, independent of AI operations and control handoffs.
    private var appAccessRevision = 0L
    private var globalError = ""
    private var awake: ScreenAwakeController? = null
    private var deviceId = ""
    var fileInbox: FileInbox? = null
        private set
    private const val CHANNEL = "phonebridge_session"
    private const val NOTIFICATION_ID = 8721
    private const val LOCKED_NOTICE = "Waiting for the phone to be unlocked."
    private const val REQUEST_PROMOTED_ONGOING = "android.requestPromotedOngoing"
    const val STOP_ACTION = "dev.phonebridge.phonebridge.STOP_SESSION"
    private val binding = BindingRecovery()
    private var ownerVisible = false
    private var unresponsive: PhoneAccessibilityService? = null
    private var nextProbe = 0L
    private var probeId = 0L
    private var probeWorker = java.util.concurrent.Executors.newSingleThreadExecutor()
    private var probePending = false

    // The binder call must never block the main thread, socket callbacks or the retry timer.
    private fun checkBinding() {
        val candidate = service ?: unresponsive ?: return
        val now = SystemClock.elapsedRealtime()
        if (now < nextProbe) return
        nextProbe = now + 3000
        if (service != null && binding.stale(false, now)) {
            detach(candidate)
            unresponsive = candidate
            binding.state(true, false, now - BindingRecovery.GRACE_MS)
            tryAutoResume()
        }
        if (probePending) return
        probePending = true
        val id = ++probeId
        probeWorker.execute {
            val healthy = runCatching { candidate.serviceInfo != null && AccessibilityStatus.authorized(candidate) }.getOrDefault(false)
            main.post {
                if (id != probeId) return@post
                probePending = false
                if (healthy && (service === candidate || unresponsive === candidate)) {
                    binding.stale(true, SystemClock.elapsedRealtime())
                    if (unresponsive === candidate) attach(candidate)
                }
            }
        }
    }
    // Recovery belongs to the foreground owner even when Android never calls attach.
    // Polling UI status must not itself create transports.
    private val recoveryTimer = object : Runnable {
        override fun run() {
            if (!ownerVisible || service != null) return
            val authorized = context?.let { AccessibilityStatus.authorized(it) } == true
            val state = binding.state(authorized, false, SystemClock.elapsedRealtime())
            if (!authorized || runCatching { requireOwnerUnlocked() }.isFailure) closeStandby()
            else if (state == "stalled") tryAutoResume()
            main.postDelayed(this, 1000)
        }
    }
    private fun scheduleRecovery() {
        main.removeCallbacks(recoveryTimer)
        if (ownerVisible && service == null) main.post(recoveryTimer)
    }
    private val leaseTimer = object : Runnable {
        override fun run() {
            checkBinding()
            authorityChanged()
            if (service != null || unresponsive != null) main.postDelayed(this, 1000)
        }
    }

    fun initialize(value: Context) {
        context = value.applicationContext
        if (fileInbox == null) fileInbox = FileInbox(value.applicationContext)
        if (awake == null) awake = ScreenAwakeController(value.applicationContext, main)
        if (deviceId.isEmpty()) {
            val prefs = value.getSharedPreferences("phone_identity", Context.MODE_PRIVATE)
            deviceId = prefs.getString("deviceId", null) ?: UUID.randomUUID().toString().also {
                check(prefs.edit().putString("deviceId", it).commit()) { "Could not persist device identity." }
            }
        }
        if (loaded) return
        try {
            store = store ?: TrustedPairingStore(value.applicationContext)
            computers = store!!.list()
            computers.entries.forEach { validatePairing(it.pairing) }
            loaded = true
        } catch (_: Exception) {
            globalError = "Saved pairing is unavailable. Unlock the phone and reopen PhoneBridge."
        }
    }

    private var networkCallback: ConnectivityManager.NetworkCallback? = null
    private fun watchNetwork(owner: PhoneAccessibilityService) {
        if (networkCallback != null) return
        val manager = owner.getSystemService(ConnectivityManager::class.java) ?: return
        val callback = object : ConnectivityManager.NetworkCallback() {
            override fun onAvailable(network: Network) {
                // Debounce handoffs. Check the actual path only after Android has
                // delivered capabilities, never from inside a connectivity callback.
                main.postDelayed({
                    if (networkCallback !== this || service !== owner || !loaded ||
                        runCatching { manager.activeNetwork }.getOrNull() != network) return@postDelayed
                    transports.values.toList().forEach { t ->
                        if (!current(t) || !transportEnabled(t)) return@forEach
                        val prior = t.network
                        val gone = prior != null && prior != network &&
                            runCatching { manager.getNetworkCapabilities(prior) == null }.getOrDefault(false)
                        val plan = ReconnectPolicy.onNetworkAvailable(t.retry != null, t.connected || t.connecting,
                            gone, t.viaUsb || t.viaTailnet || t.tailnetProbe != null && t.connecting,
                            execution?.transport === t)
                        if (plan == ReconnectPolicy.Recovery.KEEP) return@forEach
                        if (plan == ReconnectPolicy.Recovery.REPLACE) close(t)
                        t.retry?.let { main.removeCallbacks(it) }
                        t.retry = null
                        t.retryAttempt = 0
                        try { ensureTransport(t.id, entry(t.id)?.pairing ?: t.record) }
                        catch (_: Exception) { scheduleReconnect(t) }
                    }
                }, 750)
            }
        }
        // The regular capped retry timer remains available if the OS refuses callbacks.
        runCatching { manager.registerDefaultNetworkCallback(callback, main) }
            .onSuccess { networkCallback = callback }
    }

    fun attach(value: PhoneAccessibilityService) {
        service?.takeIf { it !== value }?.let(::detach)
        unresponsive = null
        // A stuck transaction on the previous binder must not starve its replacement.
        if (probePending) {
            probeWorker.shutdownNow()
            probeWorker = java.util.concurrent.Executors.newSingleThreadExecutor()
        }
        nextProbe = 0L
        probeId++
        probePending = false
        binding.stale(true, 0)
        binding.state(true, true, 0)
        main.removeCallbacks(recoveryTimer)
        closeStandby()
        service = value
        initialize(value)
        watchNetwork(value)
        main.removeCallbacks(leaseTimer)
        main.post(leaseTimer)
        updateAwake()
        tryAutoResume()
    }
    fun detach(value: PhoneAccessibilityService) {
        if (unresponsive === value) { unresponsive = null; probeId++ }
        if (service !== value) return
        networkCallback?.let { callback ->
            networkCallback = null
            runCatching { value.getSystemService(ConnectivityManager::class.java)?.unregisterNetworkCallback(callback) }
        }
        computers.entries.forEach { stopPresence(it.id) }
        localUse.end(LocalPhoneUse.Touch.ACCESSIBILITY)
        localUse.endRemoteGesture()
        cancelAllDiscoveries()
        control.clear()
        authorityChanged()
        transports.values.toList().forEach { close(it, "Accessibility service stopped.") }
        service = null
        scheduleRecovery()
        main.removeCallbacks(leaseTimer)
        updateAwake()
    }
    fun serviceInterrupted() {
        localUse.end(LocalPhoneUse.Touch.ACCESSIBILITY)
        control.clear()
        authorityChanged()
        transports.values.toList().forEach { close(it, "Accessibility was interrupted."); scheduleReconnect(it) }
    }
    private fun closeStandby() {
        transports.values.filter { it.standby }.forEach { transports.remove(it.id); close(it) }
    }
    fun onOwnerActivityPaused() {
        ownerVisible = false
        main.removeCallbacks(recoveryTimer)
        closeStandby()
    }
    fun onOwnerActivityResumed(value: Context) {
        ownerVisible = true
        initialize(value)
        updateAwake()
        if (service == null) scheduleRecovery() else tryAutoResume()
        showNotification()
    }
    fun getScreenAwakeMode(): String = awake?.mode ?: "controlling"
    fun setScreenAwakeMode(mode: String) { awake!!.select(mode); updateAwake() }
    private fun updateAwake() { awake?.update(service != null, control.lease != null) }
    private fun selectedTransport() = computers.activeId?.let { transports[it] } ?: transports["temporary"]
    private fun entry(id: String) = computers.entries.find { it.id == id }
    private fun transportEnabled(t: Transport) = entry(t.id)?.pairing?.resumeAllowed ?: (t.id == "temporary")

    fun status(): Map<String, Any> {
        authorityChanged()
        val authorized = service != null || context?.let { AccessibilityStatus.authorized(it) } == true
        val state = binding.state(authorized, service != null, SystemClock.elapsedRealtime())
        val selected = selectedTransport()
        val saved = computers.active?.pairing
        val owner = control.lease
        return mapOf("accessibilityEnabled" to (service != null), "connected" to connected,
            "accessibilityAuthorized" to authorized,
            "accessibilityState" to state,
            "foregroundProtected" to (service?.foregroundProtected == true),
            "connectedComputerCount" to transports.values.count { it.connected },
            "waitingCount" to control.pendingTaskCount, "localUseActive" to localUse.active,
            "connecting" to transports.values.any { it.connecting }, "actionsEnabled" to actionsEnabled,
            "selectedConnected" to (selected?.connected == true),
            "connectedPhoneCount" to ((transports[owner?.computerId]?.takeIf { it.connected }
                ?: selected?.takeIf { it.connected } ?: transports.values.firstOrNull { it.connected })?.peerPhoneCount ?: 1),
            "selectedConnecting" to (selected?.connecting == true || selected?.retry != null),
            "selectedActionsEnabled" to (selected?.standby == false && selected.record.actionsEnabled),
            "lastError" to (selected?.error?.ifEmpty { null } ?: globalError), "endpoint" to (selected?.record?.endpoint ?: ""),
            "hasSavedPairing" to (saved != null), "savedEndpoint" to (saved?.endpoint ?: ""),
            "activeComputerId" to (computers.activeId ?: ""), "computerName" to (computers.active?.name ?: ""),
            "computers" to computerList(), "files" to (fileInbox?.status() ?: emptyList<Map<String, Any>>()),
            "autoReceiveFilesEnabled" to (fileInbox?.autoReceiveEnabled ?: true),
            "clipboardAccessEnabled" to (context?.let { AutomationPreferences.clipboardAccessEnabled(it) } ?: true),
            "protectConnectionControls" to (context?.let { AutomationPreferences.protectConnectionControls(it) } ?: false),
            "saveMediaToGallery" to (fileInbox?.saveMediaToGallery ?: true),
            "allowedPackages" to (saved ?: selected?.record)?.packages.orEmpty(),
            "effectiveAllowedPackages" to (if (selected?.connected == true) selected.record.packages else emptyList<String>()),
            "permissionRevision" to appAccessRevision,
            "autoReconnectEnabled" to (saved?.resumeAllowed == true), "rememberedActions" to (saved?.actionsEnabled == true),
            "computerReachableViaCloud" to (saved?.resumeAllowed == true && presenceVerified[computers.activeId]?.let { SystemClock.elapsedRealtime() - it < 65000 } == true),
            "reconnecting" to transports.values.any { it.retry != null },
            "controlOwnerId" to (owner?.computerId ?: ""), "controlOwnerName" to (owner?.name ?: ""),
            "awaitingGestureSettlement" to operationScope.awaitingGestureSettlement,
            "executorDiagnostic" to (if (operationScope.awaitingGestureSettlement) OperationTimeoutPolicy.awaitingGestureMessage else ""),
            "controlEvents" to control.events().map { mapOf("event" to it.event, "computerId" to it.computerId, "elapsedMillis" to it.elapsedMillis) },
            "controlling" to (owner != null), "screenAwakeMode" to getScreenAwakeMode(), "screenAwakeHeld" to (awake?.held == true),
            "deviceId" to deviceId, "deviceName" to Build.MODEL,
            "selectedViaUsb" to (selected?.connected == true && selected.viaUsb),
            "selectedViaTailnet" to (selected?.connected == true && selected.viaTailnet),
            "usbRouteAvailable" to (usbHints.size > 0),
            "usbHostWithoutPhoneBridge" to UsbLinkPolicy.hostWithoutDesktop(usbHostSince, lastUsbHintAt, SystemClock.elapsedRealtime()),
            "adbEnabled" to (context?.let { runCatching { android.provider.Settings.Global.getInt(it.contentResolver, android.provider.Settings.Global.ADB_ENABLED, 0) == 1 }.getOrDefault(false) } ?: false),
            "controlStartedAt" to controlStartedAt) + notificationCapabilities()
    }
    private fun notificationCapabilities(): Map<String, Any> {
        val value = context ?: return emptyMap()
        val manager = value.getSystemService(NotificationManager::class.java)
        val minor = runCatching { Build.VERSION::class.java.getField("SDK_INT_FULL").getInt(null) % 100000 }.getOrNull()
        val api = SessionNotificationPolicy.promotionApiAvailable(Build.VERSION.SDK_INT, minor?.let { "${Build.VERSION.SDK_INT}.$it" })
        val allowed = if (Build.VERSION.SDK_INT >= 36) runCatching { manager.canPostPromotedNotifications() }.getOrDefault(false) else false
        return mapOf("notificationsEnabled" to manager.areNotificationsEnabled(),
            "liveUpdatesApi" to api, "liveUpdatesAllowed" to allowed,
            "systemSdk" to (if (minor != null) "${Build.VERSION.SDK_INT}.$minor" else Build.VERSION.SDK_INT.toString()))
    }
    fun computerList(): List<Map<String, Any>> = computers.entries.map { c ->
        val t = transports[c.id]
        mapOf("id" to c.id, "name" to c.name, "systemName" to c.systemName, "endpoint" to c.pairing.endpoint,
            "active" to (c.id == computers.activeId), "connected" to (t?.connected == true),
            "connecting" to (t?.connecting == true || t?.retry != null),
            "controlling" to (control.lease?.computerId == c.id), "lastError" to (t?.error ?: ""),
            "viaUsb" to (t?.connected == true && t.viaUsb),
            "viaTailnet" to (t?.connected == true && t.viaTailnet),
            "state" to (if (control.lease?.computerId == c.id) "controlling" else if (t?.connected == true) "connected"
                else if (t?.connecting == true || t?.retry != null) "connecting" else "paused"),
            "actionsEnabled" to c.pairing.actionsEnabled, "resumeAllowed" to c.pairing.resumeAllowed)
    }
    fun isOperationCurrent(expected: Long): Boolean {
        val op = execution ?: return false
        val leaseValid = control.valid(op.lease)
        if (lastAuthority !== control.lease) authorityChanged()
        return operationScope.isCurrent(expected) && op.generation == expected && !op.invalidated && op.transport.connected &&
            current(op.transport, op.socket) && leaseValid
    }
    fun localInputDetected() {
        val previous = control.lease ?: return
        if (previous.controlId == null) transports[previous.computerId]?.legacyNeedsObservation = true
        control.suspendForLocalUse()
        authorityChanged()
        val op = execution ?: return
        if (op.lease !== previous || op.replied || !current(op.transport, op.socket)) return
        op.replied = true
        val followUp = if (previous.controlId == null) "Wait until the phone is idle."
            else "Wait for control with the same task handle."
        send(op.transport, op.id, null, BridgeFailure("LOCAL_INPUT_INTERRUPTED",
            "Local phone input interrupted this operation. Its outcome is unknown. $followUp Observe before acting and do not replay it."))
    }
    /** Acceptance may precede injection by an unbounded queue delay; duration is not settlement. */
    fun recordGestureDispatch(expected: Long, @Suppress("UNUSED_PARAMETER") durationMillis: Long) {
        operationScope.markGestureDispatched(expected)
    }
    fun isAllowed(packageName: String): Boolean = packageName in (execution?.record?.packages ?: computers.active?.pairing?.packages ?: emptyList())
    fun fileSource(): FileInbox.Source = sourceFor(selectedTransport())
    private fun sourceFor(t: Transport?, streaming: Boolean = false): FileInbox.Source {
        require(t?.connected == true && t.socket != null) { "请先连接电脑" }
        val viaRelay = t!!.socket is RelaySocket
        if (streaming) {
            val channel = t.fileChannel ?: throw BridgeFailure("UNSUPPORTED", "Reconnect before receiving a file.")
            val saved = entry(t.id) ?: throw BridgeFailure("UNSUPPORTED", "Pair this computer before receiving a file.")
            return FileInbox.Source("", "", saved.name, t.serial, saved.id, saved.systemName, channel, viaRelay, t.record.registrationId)
        }
        if (viaRelay) throw BridgeFailure("UNSUPPORTED", "This operation requires a direct connection or updated streaming support.")
        val request = t.socket!!.request()
        val url = request.url.newBuilder().encodedPath("/").query(null).fragment(null).build()
        return FileInbox.Source(url.toString().trimEnd('/'), request.header("Authorization")!!,
            entry(t.id)?.name ?: url.host, t.serial, entry(t.id)?.id.orEmpty(), entry(t.id)?.systemName.orEmpty())
    }
    fun isFileSourceCurrent(sourceGeneration: Long): Boolean = transports.values.any { it.serial == sourceGeneration && it.connected }
    fun offerFile(params: JSONObject): Map<String, Any> = fileInbox!!.offer(params, sourceFor(execution?.transport, params.has("streamKey")))

    private fun validatePairing(record: TrustedPairing) {
        EndpointPolicy.validate(record.endpoint, record.allowInsecureLocal)
        EndpointPolicy.requireCredential(record.endpoint, record.token)
        AppAccessPolicy.requirePackages(record.packages)
    }
    private fun updateTrust(update: () -> Unit) {
        try { update(); computers = store!!.list(); loaded = true }
        catch (_: Exception) { storageFailure() }
    }
    private fun storageFailure(): Nothing {
        computers.entries.forEach { stopPresence(it.id) }
        cancelAllDiscoveries()
        try { store?.pauseAutomaticResume(); store?.markActionsPaused() } catch (_: Exception) { }
        computers = computers.copy(entries = computers.entries.map { it.copy(pairing = it.pairing.copy(resumeAllowed = false, actionsEnabled = false)) })
        loaded = false
        control.clear(); authorityChanged()
        transports.values.toList().forEach { close(it, "Could not safely save pairing. Please pair again.") }
        throw BridgeFailure("PAIRING_STORAGE_FAILED", "Could not safely save pairing. Please pair again.")
    }
    fun requireNotifications(value: Context) {
        val manager = value.getSystemService(NotificationManager::class.java)
        try { OperationPolicy.requireNotifications(manager.areNotificationsEnabled(), manager.getNotificationChannel(CHANNEL)?.importance) }
        catch (error: BridgeFailure) { disconnect("PhoneBridge session notifications were disabled."); throw error }
    }
    private fun requireReady(): PhoneAccessibilityService {
        val native = service ?: throw BridgeFailure("ACCESSIBILITY_DISABLED", "Enable PhoneBridge in Accessibility settings.")
        native.requireUnlocked()
        val strings = AppLanguage.resources(native)
        native.getSystemService(NotificationManager::class.java).createNotificationChannel(
            NotificationChannel(CHANNEL, strings.getString(R.string.session_channel), NotificationManager.IMPORTANCE_LOW))
        requireNotifications(native)
        return native
    }
    fun connect(url: String, token: String, allowInsecureLocal: Boolean, allowed: List<String>, remember: Boolean = true,
                replaceAllowedPackages: Boolean = false, suggestedName: String = "", allowAllApps: Boolean = false) {
        val native = requireReady(); initialize(native)
        // New computers default to every eligible installed app (owner request); a re-paired
        // computer keeps its earlier grants unless the owner edited the list in this form.
        val packages = if (allowAllApps && !replaceAllowedPackages) AppAccessCatalog.eligiblePackages(native) else allowed.distinct()
        val record = computers.forConnection(TrustedPairing(EndpointPolicy.validate(url, allowInsecureLocal), token,
            allowInsecureLocal, packages, false, true, UUID.randomUUID().toString()), replaceAllowedPackages)
        validatePairing(record)
        transports.remove("temporary")?.let { close(it) }
        if (remember) {
            updateTrust { store!!.save(record) }
            val id = computers.activeId!!
            // A USB pairing carries the computer's own name; keep any name the owner chose earlier.
            val label = suggestedName.filter { !it.isISOControl() }.trim().take(64)
            if (label.isNotEmpty() && entry(id)?.name == TrustedComputers.hostName(record.endpoint)) {
                runCatching { updateTrust { store!!.rename(id, label) } }
            }
            // Updating a remembered identity must also replace its live consent/allowlist snapshot.
            transports.remove(id)?.let { close(it) }
            control.select(id); authorityChanged(); ensureTransport(id, record)
        } else {
            updateTrust { store!!.deactivate() }
            control.select("temporary"); authorityChanged(); ensureTransport("temporary", record)
        }
        tryAutoResume()
    }

    private fun requireOwnerUnlocked() {
        val value = context ?: throw BridgeFailure("ACTIVITY_CLOSED", "Reopen PhoneBridge.")
        val keyguard = value.getSystemService(KeyguardManager::class.java)
        if (keyguard.isKeyguardLocked || keyguard.isDeviceLocked ||
            !value.getSystemService(PowerManager::class.java).isInteractive) {
            throw BridgeFailure("DEVICE_LOCKED", "Unlock the phone before editing app access.")
        }
        if (!loaded) throw BridgeFailure("PAIRING_STORAGE_FAILED", "Saved trust is unavailable. Reopen PhoneBridge.")
    }

    /** Local MethodChannel only. AI control handoffs never change the editor's target. */
    fun getAppAccess(draft: Boolean, url: String, token: String): Map<String, Any> {
        requireOwnerUnlocked()
        val record = if (draft) {
            val requested = TrustedPairing(EndpointPolicy.validate(url, true), token, true,
                AppAccessCatalog.eligiblePackages(context!!), false, true)
            validatePairing(requested)
            computers.forConnection(requested)
        } else computers.active?.pairing ?: selectedTransport()?.record
            ?: throw BridgeFailure("NO_SAVED_PAIRING", "Pair with your computer first.")
        val apps = AppAccessCatalog.list(context!!, record.packages)
        appAccessOpen = true
        appAccessRevision++
        execution?.let { if (operationScope.invalidateForOwnerAuthorization(appAccessBlocked)) it.invalidated = true }
        service?.invalidateNodes()
        service?.clearOperationTrail()
        val computer = computers.entries.find { it.pairing.endpoint == record.endpoint && it.pairing.token == record.token }
        return status() + mapOf("allowedPackages" to record.packages, "apps" to apps,
            "computerName" to (computer?.name ?: TrustedComputers.hostName(record.endpoint)))
    }

    fun closeAppAccess() {
        appAccessOpen = false
        appAccessRevision++
        service?.invalidateNodes()
    }

    fun setAllowedPackages(id: String, revision: Long, expected: List<String>, allowed: List<String>): Map<String, Any> {
        requireOwnerUnlocked()
        if (!appAccessOpen) throw BridgeFailure("OWNER_AUTHORIZATION", "Open app access locally first.")
        val selectedId = computers.activeId ?: "temporary"
        val transport = transports[selectedId]
        val saved = computers.active
        val current = saved?.pairing ?: transport?.record
            ?: throw BridgeFailure("NO_SAVED_PAIRING", "Pair with your computer first.")
        AppAccessPolicy.requireSnapshot(id, revision, expected, computers.activeId ?: "", appAccessRevision, current.packages)
        val record = current.copy(packages = allowed.distinct())
        validatePairing(record)
        if (record.packages.toSet() == current.packages.toSet()) return status()
        val reconnect = transport?.let { it.connected || it.connecting || it.retry != null } == true
        // Only this computer loses its old operation snapshot and connection. Other peers stay online.
        transport?.let { close(it) }
        if (saved != null) {
            updateTrust { store!!.update(selectedId, record) }
            if (entry(selectedId)?.pairing != record) storageFailure()
        }
        transport?.record = record
        if (reconnect) {
            try { ensureTransport(selectedId, record) }
            catch (failure: BridgeFailure) { transports[selectedId]?.error = failure.message ?: "Connection unavailable." }
        }
        return status()
    }
    fun selectComputer(id: String) {
        val c = entry(id) ?: throw BridgeFailure("NO_SAVED_PAIRING", "Pair with your computer first.")
        validatePairing(c.pairing)
        transports.remove("temporary")?.let { close(it) }
        updateTrust { store!!.select(id) }
        control.select(id); authorityChanged()
        // Choosing local settings does not require an accessibility binding.
        // A later system bind resumes remembered connections as usual.
        if (service != null) ensureTransport(id, entry(id)!!.pairing)
    }
    fun renameComputer(id: String, name: String) { updateTrust { store!!.rename(id, name) } }
    fun setActionsEnabled(enabled: Boolean, computerId: String? = null) {
        val id = computerId ?: computers.activeId ?: "temporary"
        val t = transports[id]
        require(entry(id) != null || t != null) { "Unknown computer." }
        if (enabled) { requireReady(); if (t?.connected != true) throw BridgeFailure("NO_SESSION", "Connect before enabling actions.") }
        if (!enabled && execution?.transport?.id == id) {
            execution?.invalidated = true; operationScope.invalidate(); service?.clearOperationTrail()
        }
        val c = entry(id)
        if (c != null) updateTrust { store!!.update(id, c.pairing.copy(actionsEnabled = enabled)) }
        if (t != null) t.record = (entry(id)?.pairing ?: t.record).copy(actionsEnabled = enabled)
        service?.invalidateNodes(); broadcastStatus(); showNotification()
    }
    /** One local owner action configures the selected trusted computer and shared automation preferences. */
    fun allowAllAutomation(computerId: String? = null): Map<String, Any> {
        requireOwnerUnlocked()
        val id = computerId ?: computers.activeId ?: "temporary"
        val previous = entry(id)?.pairing ?: transports[id]?.record
            ?: throw BridgeFailure("NO_SAVED_PAIRING", "Connect a computer once before enabling automation.")
        val value = context!!
        val packages = (AppAccessCatalog.eligiblePackages(value) + previous.packages.filter { it !in AppAccessCatalog.protectedPackages(value) }).distinct()
        val record = previous.copy(packages = packages, actionsEnabled = true, resumeAllowed = true)
        validatePairing(record)
        val inbox = fileInbox!!
        val clipboard = AutomationPreferences.clipboardAccessEnabled(value)
        val protection = AutomationPreferences.protectConnectionControls(value)
        val gallery = inbox.saveMediaToGallery
        val reception = inbox.autoReceiveEnabled
        try {
            AutomationPreferences.setClipboardAccessEnabled(value, true)
            AutomationPreferences.setProtectConnectionControls(value, false)
            inbox.setSaveMediaToGallery(true)
            // Persist every setting before running downloads or changing the current transport.
            inbox.setAutoReceiveEnabled(true, resumePending = false)
            if (entry(id) != null) updateTrust { store!!.update(id, record) }
        } catch (error: Exception) {
            runCatching { AutomationPreferences.setClipboardAccessEnabled(value, clipboard) }
            runCatching { AutomationPreferences.setProtectConnectionControls(value, protection) }
            runCatching { inbox.setSaveMediaToGallery(gallery) }
            runCatching { inbox.setAutoReceiveEnabled(reception, resumePending = false) }
            throw error
        }
        appAccessRevision++
        // This only expands the selected computer's grants. Its connection and other computers stay live.
        transports[id]?.record = record
        service?.invalidateNodes()
        if (service != null) runCatching { ensureTransport(id, record) }
        inbox.resumePending()
        broadcastStatus(); showNotification()
        return status()
    }
    fun setComputerResumeAllowed(id: String, enabled: Boolean) {
        val c = entry(id) ?: throw IllegalArgumentException("Unknown computer.")
        if (!enabled) stopPresence(id)
        if (enabled) requireReady()
        updateTrust { store!!.update(id, c.pairing.copy(resumeAllowed = enabled)) }
        if (enabled) ensureTransport(id, entry(id)!!.pairing) else {
            fileInbox?.abandonInterrupted(id)
            cancelDiscovery(id)
            control.revoke(id); authorityChanged()
            transports[id]?.let { close(it) }
        }
    }
    fun resumeSavedConnection(computerId: String? = null) {
        val id = computerId ?: computers.activeId ?: throw BridgeFailure("NO_SAVED_PAIRING", "Pair with your computer first.")
        setComputerResumeAllowed(id, true)
    }
    fun prepareDesktopRecovery(computerId: String? = null): TrustedPairing {
        requireReady()
        val id = computerId ?: computers.activeId ?: throw BridgeFailure("NO_SAVED_PAIRING", "请先与电脑配对")
        val record = entry(id)?.pairing ?: throw BridgeFailure("NO_SAVED_PAIRING", "请先与电脑配对")
        validatePairing(record)
        if (EndpointPolicy.isRelay(record.endpoint)) throw BridgeFailure("UNSUPPORTED", "Start the relay desktop locally.")
        if (transports[id]?.connected == true) throw BridgeFailure("BUSY", "手机已连接电脑")
        return record
    }
    fun resumeAfterDesktopRecovery(record: TrustedPairing, ownerService: PhoneAccessibilityService?) {
        val c = computers.entries.find { it.pairing === record }
        if (c == null || service !== ownerService || ownerService == null)
            throw BridgeFailure("RECOVERY_CANCELLED", "连接状态已改变，启动请求已取消，请重新确认后操作")
        requireReady()
        if (transports[c.id]?.connected != true) resumeSavedConnection(c.id)
    }
    fun forgetComputer(id: String) {
        require(entry(id) != null) { "Unknown computer." }
        fileInbox?.abandonInterrupted(id)
        stopPresence(id)
        cancelDiscovery(id)
        transports[id]?.let { close(it); transports.remove(id) }
        control.revoke(id); authorityChanged()
        updateTrust { store!!.forget(id) }
    }
    fun forgetSavedConnection() { computers.activeId?.let { forgetComputer(it) } }
    /** Global owner Stop preserves every credential and pauses every independent transport. */
    fun disconnect(error: String = "") {
        fileInbox?.abandonInterrupted()
        computers.entries.forEach { stopPresence(it.id) }
        cancelAllDiscoveries()
        control.clear(); authorityChanged()
        transports.values.toList().forEach { close(it, error) }
        try {
            updateTrust {
                store!!.pauseAutomaticResume()
                store!!.pauseAll()
            }
        } catch (_: Exception) { globalError = "Could not persist Stop. Forget this computer before closing PhoneBridge." }
    }
    private fun mayStandby(record: TrustedPairing) = service == null && ownerVisible &&
        BindingRecovery.standby(ownerVisible, context?.let { AccessibilityStatus.authorized(it) } == true,
            record.resumeAllowed, EndpointPolicy.isRelay(record.endpoint))

    private fun requireTransport(record: TrustedPairing, standby: Boolean) {
        if (!standby) { requireReady(); return }
        if (!mayStandby(record)) throw BridgeFailure("ACCESSIBILITY_DISABLED", "Accessibility is unavailable.")
        requireOwnerUnlocked()
        val manager = context!!.getSystemService(NotificationManager::class.java)
        OperationPolicy.requireNotifications(manager.areNotificationsEnabled(), manager.getNotificationChannel(CHANNEL)?.importance)
    }

    private fun tryAutoResume() {
        if (!loaded) return
        BindingRecovery.routes(computers.entries, service != null).forEach { c ->
            if (service == null && !mayStandby(c.pairing)) return@forEach
            // A live or opening transport is unaffected by the current lock state; tagging it
            // with "waiting for unlock" left a stale notice beside "connected" (issue #16).
            val existing = transports[c.id]
            if (existing?.connected == true || existing?.connecting == true) return@forEach
            try { ensureTransport(c.id, c.pairing) }
            catch (e: BridgeFailure) {
                if (e.code == "DEVICE_LOCKED") {
                    val t = transports.getOrPut(c.id) { Transport(c.id, c.pairing, ++serial, standby = service == null) }
                    t.error = LOCKED_NOTICE; scheduleReconnect(t)
                }
            }
        }
    }
    /** Owner unlocked the phone: retry immediately instead of waiting for the backoff timer. */
    fun ownerUnlocked() {
        if (service == null || !loaded) return
        transports.values.toList().filter { !it.connected && !it.connecting && it.retry != null && transportEnabled(it) }.forEach { t ->
            t.retry?.let { main.removeCallbacks(it) }; t.retry = null
            t.retryAttempt = 0
            if (t.error == LOCKED_NOTICE) t.error = ""
            try { ensureTransport(t.id, entry(t.id)?.pairing ?: t.record) } catch (_: Exception) { scheduleReconnect(t) }
        }
        tryAutoResume()
        broadcastStatus(); showNotification()
    }

    fun usbHostChanged(connected: Boolean) {
        if (!connected) usbHostSince = null else if (usbHostSince == null) usbHostSince = SystemClock.elapsedRealtime()
    }

    /** Android reports the USB data connection ended; loopback routes are no longer reachable. */
    fun usbDisconnected() {
        if (usbHints.size == 0) return
        usbHints.clear()
        showNotification()
    }

    /**
     * A USB-debugging-authorized computer announced its reverse tunnel. Known, resumable computers
     * reconnect over it when not already connected; an unknown digest only reports "unknown".
     */
    fun usbLinkOffered(value: Context, digest: String, port: Int): String {
        initialize(value)
        if (!UsbLinkPolicy.validDigest(digest) || !UsbLinkPolicy.validPort(port)) return "invalid"
        lastUsbHintAt = SystemClock.elapsedRealtime()
        if (!loaded) return "storage_unavailable"
        // One desktop identity can be saved more than once (re-paired after an address change).
        // Report and reconnect the live or resumable entry, never an older paused duplicate.
        val c = UsbLinkPolicy.preferredEntry(computers.entries.filter { UsbLinkPolicy.tokenDigest(it.pairing.token) == digest },
            connected = { transports[it.id]?.connected == true }, resumable = { it.pairing.resumeAllowed })
        // Keep the route even for an unpaired computer: the owner may confirm its pairing later.
        val fresh = usbHints.offer(digest, port)
        if (c != null && c.pairing.resumeAllowed && service != null) {
            val t = transports[c.id]
            val idle = control.lease == null && control.pendingTaskCount == 0 && execution == null
            if (fresh && t?.connected == true && !t.viaUsb && idle) {
                // Plugging in moves an idle wireless connection to the cable; active tasks are never cut.
                // Close politely and reconnect after the backoff delay so the Hub releases the old socket.
                t.socket?.close(1000, "Switching to USB")
                close(t, ""); t.retryAttempt = 0; scheduleReconnect(t)
                return UsbLinkPolicy.linkState(true, true, true, true, false, false, true)
            }
            val current = transports[c.id]
            if (current?.connected != true && current?.connecting != true) {
                current?.retry?.let { main.removeCallbacks(it) }; current?.retry = null; current?.retryAttempt = 0
                try { ensureTransport(c.id, c.pairing) }
                catch (e: BridgeFailure) {
                    if (e.code == "DEVICE_LOCKED") {
                        val waiting = transports.getOrPut(c.id) { Transport(c.id, c.pairing, ++serial) }
                        waiting.error = LOCKED_NOTICE; scheduleReconnect(waiting)
                    }
                } catch (_: Exception) { }
            }
        }
        val t = c?.let { transports[it.id] }
        return UsbLinkPolicy.linkState(c != null, c?.pairing?.resumeAllowed == true, service != null,
            service?.let { runCatching { it.requireUnlocked() }.isSuccess } == true,
            t?.connected == true, t?.viaUsb == true, t?.connecting == true || t?.retry != null)
    }

    /** First pairing over USB: remember the route so the owner's confirmation connects through it. */
    fun usbPairingOffered(token: String, port: Int) {
        EndpointPolicy.validateToken(token)
        lastUsbHintAt = SystemClock.elapsedRealtime()
        usbHints.offer(UsbLinkPolicy.tokenDigest(token), port)
    }
    fun isKnownToken(token: String): Boolean = computers.entries.any { it.pairing.token == token }

    private fun ensureTransport(id: String, record: TrustedPairing) {
        if (!record.resumeAllowed) return
        val old = transports[id]
        if (old?.connected == true || old?.connecting == true || old?.retry != null) return
        // Fail before replacing the retry owner, so a newly locked phone keeps its retry timer.
        val standby = service == null
        requireTransport(record, standby)
        old?.let { close(it) }
        val t = Transport(id, record, ++serial, retryAttempt = old?.retryAttempt ?: 0, standby = standby)
        transports[id] = t
        try { open(t) }
        catch (e: BridgeFailure) {
            if (current(t) && transportEnabled(t)) {
                close(t, e.message ?: LOCKED_NOTICE)
                if (e.code == "DEVICE_LOCKED") scheduleReconnect(t)
            }
            throw e
        }
    }
    private fun current(t: Transport, expectedSocket: WebSocket? = t.socket): Boolean {
        val active = transports[t.id]
        return active === t && TransportLifecyclePolicy.isCurrent(t.serial, active?.serial, expectedSocket, active?.socket)
    }
    private fun open(t: Transport) {
        requireTransport(t.record, t.standby)
        t.connecting = true
        // Bound the entire attempt, including route discovery before a WebSocket exists.
        val relay = EndpointPolicy.isRelay(t.record.endpoint)
        val usb = if (relay) null else usbHints.endpointFor(t.record.token)
        t.connectTimeout = Runnable {
            if (current(t) && t.connecting) lost(t, "Connection timed out. Reconnecting to the trusted computer.")
        }.also { main.postDelayed(it, BindingRecovery.deadline(relay, usb != null)) }
        t.network = runCatching { context?.getSystemService(ConnectivityManager::class.java)?.activeNetwork }.getOrNull()
        showNotification()
        val client = OkHttpClient.Builder().connectTimeout(10, TimeUnit.SECONDS).readTimeout(0, TimeUnit.SECONDS)
            .pingInterval(20, TimeUnit.SECONDS).retryOnConnectionFailure(false).followRedirects(false).followSslRedirects(false).build()
        t.client = client
        if (relay) {
            connectSocket(t, client, t.record.endpoint)
            return
        }
        val usbEndpoint = usb
        t.viaUsb = usbEndpoint != null && usbEndpoint != t.record.endpoint
        val route = if (usbEndpoint != null) EndpointPolicy.validate(usbEndpoint, true) else t.record.endpoint
        val vpn = TailnetDiscovery.vpn(context)
        if (usbEndpoint == null && vpn != null && t.retryAttempt > 0 && t.record.resumeAllowed &&
            TailnetEndpoint.isValid(t.record.tailnetEndpoint)) {
            t.tailnetProbe = TailnetDiscovery.challenge(client, t.record.tailnetEndpoint, t.record, false, vpn) { verified ->
                main.post {
                    if (!current(t) || !t.connecting || !ComputerDiscoveryProtocol.sameResumableTrust(t.record, entry(t.id)?.pairing)) return@post
                    try {
                        if (verified != null && TailnetDiscovery.vpn(context) == vpn) {
                            t.viaTailnet = true
                            connectSocket(t, client.newBuilder().socketFactory(vpn.socketFactory).build(), verified)
                        } else connectSocket(t, client, route)
                    } catch (e: BridgeFailure) { lost(t, e.message ?: LOCKED_NOTICE) }
                }
            }
        } else connectSocket(t, client, route)
    }

    private fun connectSocket(t: Transport, client: OkHttpClient, route: String) {
        requireTransport(t.record, t.standby)
        val listener = object : WebSocketListener() {
            override fun onOpen(ws: WebSocket, response: Response) { main.post {
                if (!current(t) || t.socket !== ws) { ws.cancel(); return@post }
                try { requireTransport(t.record, t.standby) }
                catch (_: BridgeFailure) { lost(t, LOCKED_NOTICE); return@post }
                val system = response.header("X-PhoneBridge-System")
                if (system in setOf("macOS", "Windows", "Linux", "Other") && entry(t.id)?.systemName != system && entry(t.id) != null) {
                    try { updateTrust { store!!.updateSystemName(t.id, system!!) } }
                    catch (_: BridgeFailure) { return@post }
                }
                t.connectTimeout?.let { main.removeCallbacks(it) }; t.connectTimeout = null
                cancelDiscovery(t.id)
                t.connecting = false; t.connected = true; t.retryAttempt = 0; t.error = ""; globalError = ""
                if (!EndpointPolicy.isRelay(route) && route != t.record.tailnetEndpoint && entry(t.id)?.pairing?.resumeAllowed == true) {
                    t.tailnetProbe = TailnetDiscovery.challenge(client, route, t.record, true, null) { hint -> main.post {
                        val saved = entry(t.id)?.pairing
                        if (hint != null && saved != null && saved.tailnetEndpoint != hint && current(t, ws) &&
                            t.connected && ComputerDiscoveryProtocol.sameResumableTrust(t.record, saved)) {
                            try { updateTrust { store!!.update(t.id, saved.copy(tailnetEndpoint = hint)) } }
                            catch (_: BridgeFailure) { /* LAN remains usable if saving the optional route fails. */ }
                        }
                    } }
                }
                val hello = JSONObject().put("type", "hello").put("protocol", 1).put("device", "Android").put("readOnly", t.standby || !t.record.actionsEnabled)
                t.negotiatedV2 = response.header("X-PhoneBridge-Protocol") == "2"
                if (t.negotiatedV2) hello.put("protocol", 2).put("deviceId", deviceId)
                    .put("device", Build.MODEL).put("capabilities", JSONArray(listOf("multi_device", "control_lease", "control_queue", "element_actions", "state_v2", "display_awake", "clipboard", "selectors", "image_coordinates", "text_actions", "control_renew", "phone_count")))
                if (t.standby) hello.put("capabilities", JSONArray())
                else if (t.negotiatedV2 && entry(t.id) != null) {
                    t.fileChannel = RelayFileChannel { frame ->
                        main.post {
                            if (current(t) && t.connected && t.socket === ws && !ws.send(frame.toString())) t.fileChannel?.close()
                        }
                    }
                    hello.getJSONArray("capabilities").put("file_stream_v2")
                }
                if (t.negotiatedV2 && response.header("X-PhoneBridge-Device-Management") == "1" && t.record.registrationId.isNotEmpty()) hello.put("registrationId", t.record.registrationId)
                if (!ws.send(hello.toString())) lost(t, "Connection was interrupted.") else {
                    sendStatus(t); showNotification()
                    if (t.fileChannel != null) fileInbox?.reconnected(sourceFor(t, true))
                }
            } }
            override fun onMessage(ws: WebSocket, text: String) { main.post {
                if (!current(t) || t.socket !== ws) return@post
                if (text.length > 32768 || text.toByteArray(Charsets.UTF_8).size > 32768) pause(t, "Command exceeded the size limit.")
                else receive(t, text)
            } }
            override fun onMessage(ws: WebSocket, bytes: ByteString) { main.post { if (current(t) && t.socket === ws) pause(t, "Binary commands are not supported.") } }
            override fun onClosing(ws: WebSocket, code: Int, reason: String) { main.post {
                if (!current(t) || t.socket !== ws) return@post
                if (code == 4004) {
                    try {
                        if (entry(t.id) != null) forgetComputer(t.id)
                        else close(t, "This computer removed the phone. Pair again to reconnect.")
                    } catch (_: Exception) { close(t, "Saved pairing could not be removed. Try again.") }
                } else if (code == 4003) lost(t, "Computer paused this phone. Resume it on the computer.")
                // The Hub has not yet noticed the previous socket closing (Wi-Fi flap, USB switch).
                // That is transient: retry with backoff instead of pausing the trusted computer.
                else if (ReconnectPolicy.isStaleConnectionRejection(code, reason)) lost(t, "Desktop disconnected. Reconnecting to the trusted computer.")
                else if (code in setOf(1002, 1003, 1007, 1008, 1009)) pause(t, "Desktop rejected this session. Resume locally after checking pairing.")
                else lost(t, "Desktop disconnected. Reconnecting to the trusted computer.")
            } }
            override fun onClosed(ws: WebSocket, code: Int, reason: String) { main.post { if (current(t) && t.socket === ws) lost(t, "Desktop disconnected. Reconnecting to the trusted computer.") } }
            override fun onFailure(ws: WebSocket, error: Throwable, response: Response?) { main.post {
                if (!current(t) || t.socket !== ws) return@post
                if (ReconnectPolicy.isPermanentHttpRejection(response?.code) || ReconnectPolicy.isTrustFailure(error))
                    pause(t, "Pairing or certificate was rejected. Check your computer, then resume locally.")
                else lost(t, "Connection lost. Reconnecting to the trusted computer.")
            } }
        }
        EndpointPolicy.requireCredential(route, t.record.token)
        t.socket = if (EndpointPolicy.isRelay(route)) {
            RelaySocket(client, route, RelaySession(t.record.token), listener)
        } else {
            val request = Request.Builder().url(route).header("Authorization", "Bearer " + t.record.token).build()
            client.newWebSocket(request, listener)
        }
    }
    private fun cancelDiscovery(id: String) {
        discoveries.remove(id)?.cancel()
        automaticStarts.remove(id)?.close()
    }
    private fun cancelAllDiscoveries() {
        (discoveries.keys + automaticStarts.keys).toSet().forEach(::cancelDiscovery)
    }
    private fun discoverComputer(t: Transport) {
        val saved = entry(t.id)?.pairing ?: return
        if (EndpointPolicy.isRelay(saved.endpoint)) return
        if (!saved.resumeAllowed || !loaded || service == null || discoveries.containsKey(t.id) || automaticStarts.containsKey(t.id)) return
        val now = SystemClock.elapsedRealtime()
        val previous = discoveryTimes[t.id]
        if (previous != null && now - previous < 10000) return
        discoveryTimes[t.id] = now
        t.error = "Saved computer address is unavailable. Finding this computer on the current network."
        val ownerService = service
        lateinit var attempt: TrustedComputerDiscovery.Attempt
        attempt = discovery.discover(saved) { endpoint -> main.post {
            if (discoveries[t.id] !== attempt) return@post
            discoveries.remove(t.id)
            val currentRecord = entry(t.id)?.pairing
            if (endpoint == null || service !== ownerService || service == null ||
                !ComputerDiscoveryProtocol.sameResumableTrust(saved, currentRecord) || transports[t.id]?.connected == true) return@post
            val restored = currentRecord!!.copy(endpoint = endpoint)
            try {
                validatePairing(restored)
                if (endpoint != saved.endpoint) {
                    transports[t.id]?.let { close(it) }
                    updateTrust { store!!.update(t.id, restored) }
                }
                val recovery = DesktopServiceRecovery()
                automaticStarts[t.id] = recovery
                recovery.start(restored) { _ -> main.post {
                    if (automaticStarts[t.id] !== recovery) return@post
                    automaticStarts.remove(t.id); recovery.close()
                    val latest = entry(t.id)?.pairing
                    if (service === ownerService && latest != null &&
                        ComputerDiscoveryProtocol.sameResumableTrust(restored, latest)) {
                        try { ensureTransport(t.id, latest) } catch (_: Exception) { transports[t.id]?.let(::scheduleReconnect) }
                    }
                } }
                // The management endpoint may be an older release; reconnect independently.
                ensureTransport(t.id, entry(t.id)!!.pairing)
            } catch (_: Exception) { transports[t.id]?.let(::scheduleReconnect) }
        } }
        discoveries[t.id] = attempt
    }
    private fun scheduleReconnect(t: Transport) {
        if (!current(t) || !transportEnabled(t) || (service == null && !mayStandby(t.record)) || t.connected || t.connecting || t.retry != null) return
        t.retry = Runnable {
            t.retry = null
            if (!current(t) || !transportEnabled(t)) return@Runnable
            try { ensureTransport(t.id, entry(t.id)?.pairing ?: t.record) }
            catch (_: Exception) { scheduleReconnect(t) }
        }.also { main.postDelayed(it, BindingRecovery.delay(EndpointPolicy.isRelay(t.record.endpoint), t.retryAttempt++)) }
        showNotification()
    }
    private fun lost(t: Transport, error: String) {
        if (!current(t)) return
        if (t.viaUsb) {
            // The USB route failed or was unplugged; fall back to the saved network route at once.
            usbHints.forget(t.record.token); t.retryAttempt = 0
        }
        close(t, error, interrupted = true); discoverComputer(t); scheduleReconnect(t)
        checkPresence(t.id)
    }
    private fun pause(t: Transport, error: String) {
        if (!current(t)) return
        stopPresence(t.id)
        cancelDiscovery(t.id)
        control.revoke(t.id); authorityChanged()
        close(t, error)
        entry(t.id)?.let { c -> updateTrust { store!!.update(t.id, c.pairing.copy(resumeAllowed = false)) } }
    }
    private fun close(t: Transport, error: String = "", interrupted: Boolean = false) {
        t.tailnetProbe?.cancel(); t.tailnetProbe = null
        control.disconnect(t.id, t.serial)
        if (execution?.transport === t) execution?.invalidated = true
        authorityChanged()
        t.connected = false; t.connecting = false; t.error = error
        t.retry?.let { main.removeCallbacks(it) }; t.retry = null
        t.connectTimeout?.let { main.removeCallbacks(it) }; t.connectTimeout = null
        val old = t.socket; t.socket = null; old?.cancel()
        t.client?.connectionPool?.evictAll(); t.client?.dispatcher?.executorService?.shutdown(); t.client = null
        t.fileChannel?.close(); t.fileChannel = null
        fileInbox?.disconnected(t.serial, interrupted)
        showNotification()
    }
    private fun authorityChanged() {
        control.advance(operationScope.pending == null && service != null) { id, connection ->
            transports[id]?.let { it.serial == connection && it.connected && current(it) } == true
        }
        execution?.let { if (!control.valid(it.lease)) { it.invalidated = true; operationScope.invalidate() } }
        val ownerChanged = lastAuthority !== control.lease
        if (ownerChanged) {
            if (control.lease != null && lastAuthority?.computerId != control.lease?.computerId) controlStartedAt = System.currentTimeMillis()
            if (control.lease == null) controlStartedAt = 0L
            lastAuthority = control.lease
            service?.clearOperationTrail(); service?.invalidateNodes()
        }
        if (ownerChanged || lastWaitingCount != control.waitingCount) broadcastStatus()
        lastWaitingCount = control.waitingCount
        flushControlEvents()
        updateAwake(); showNotification()
        refreshControlIndicator()
    }
    fun refreshControlIndicator() { service?.showControlIndicator(control.lease != null && !localUse.active, control.pendingTaskCount > 0) }
    private fun receive(t: Transport, text: String) {
        if (!t.connected) return
        val request = try { JSONObject(text) } catch (_: Exception) { pause(t, "Invalid command format."); return }
        if (t.standby) {
            // Never grant control, read screen contents, or accept files on a standby socket.
            val id = request.opt("id") as? String ?: return
            if (id.matches(Regex("[A-Za-z0-9_-]{1,128}"))) send(t, id, null,
                BridgeFailure("ACCESSIBILITY_DISABLED", "Accessibility is unavailable."))
            return
        }
        if (t.fileChannel != null && !request.has("method") && request.optString("type") in setOf("file_chunk", "file_error", "file_ack", "file_ready", "file_cancel")) {
            if (request.optString("type") == "file_cancel") fileInbox?.cancelFromComputer(request.optString("id"), t.serial)
            else t.fileChannel?.onFrame(request)
            return
        }
        if (t.negotiatedV2 && request.optString("type") == "phone_count" && !request.has("method")) {
            t.peerPhoneCount = request.optInt("count", 1).coerceIn(1, 64)
            broadcastStatus()
            return
        }
        val id = request.opt("id") as? String
        val method = request.opt("method") as? String
        if (id == null || !id.matches(Regex("[A-Za-z0-9_-]{1,128}")) || method == null) { pause(t, "Invalid command format."); return }
        val params = request.opt("params")
        if (params !is JSONObject) { send(t, id, null, BridgeFailure("INVALID_ARGUMENT", "params must be an object.")); return }
        try {
            if (request.has("controlId") && request.opt("controlId") !is String) throw BridgeFailure("INVALID_ARGUMENT", "controlId must be a UUID.")
            val task = request.opt("controlId") as? String
            val name = entry(t.id)?.name ?: "Computer"
            if (method == "acquire_control" || method == "release_control" || method == "control_status" || method == "renew_control") {
                val controlId = params.opt("controlId") as? String ?: task ?: throw BridgeFailure("INVALID_ARGUMENT", "controlId must be a UUID.")
                if (task != null && task != controlId) throw BridgeFailure("INVALID_ARGUMENT", "Conflicting control IDs.")
                if (method == "acquire_control") {
                    requireReady()
                    if (params.has("queue") && params.opt("queue") !is Boolean)
                        throw BridgeFailure("INVALID_ARGUMENT", "queue must be a boolean.")
                    val queue = params.optBoolean("queue", false)
                    if (!queue) operationScope.requireIdle()
                    val result = control.request(t.id, t.serial, name, controlId, queue,
                        operationScope.pending == null) { computerId, connection ->
                            transports[computerId]?.let { it.serial == connection && it.connected && current(it) } == true
                        }
                    authorityChanged()
                    send(t, id, taskStatus(result), null)
                } else if (method == "renew_control") {
                    send(t, id, taskStatus(control.renew(t.id, t.serial, controlId)), null)
                    authorityChanged()
                } else if (method == "control_status") {
                    control.status(t.id, t.serial, controlId)
                    authorityChanged()
                    send(t, id, taskStatus(control.status(t.id, t.serial, controlId)), null)
                } else {
                    val result = control.release(t.id, t.serial, controlId)
                    authorityChanged()
                    send(t, id, taskStatus(result).put("released", true), null)
                }
                updateAwake(); return
            }
            if (method !in setOf("file_offer", "state", "screenshot", "tap", "long_press", "swipe", "set_text",
                    "node_action", "commit_text", "global_action", "launch_app", "get_clipboard", "set_clipboard"))
                throw BridgeFailure("UNKNOWN_METHOD", "Unknown Android method.")
            if (appAccessBlocked) throw BridgeFailure("OWNER_AUTHORIZATION", "Complete app authorization locally on the phone.")
            // Invalid explicit tasks must report terminal expiry even while another operation is running.
            if (execution != null) {
                if (task != null) control.requireExistingControl(t.id, t.serial, task)
                operationScope.requireIdle()
            }
            val before = control.lease
            val lease = control.authorize(t.id, t.serial, name, task)
            if (before !== lease) authorityChanged()
            if (lease.needsObservation || (lease.controlId == null && t.legacyNeedsObservation))
                LocalPhoneUse.requireFreshTarget(method)
            updateAwake()
            check(operationScope.begin(id))
            val op = Operation(id, method, t, lease, t.record.copy(), operationScope.generation)
            execution = op
            val complete: (JSONObject?, BridgeFailure?) -> Unit = { result, error -> main.post { settle(op, result, error) } }
            op.timeout = Runnable {
                if (execution !== op) return@Runnable
                if (op.replied) {
                    // A local interruption has already been reported. Keep a dispatched
                    // gesture fenced until Android acknowledges it, even after timeout.
                    if (operationScope.canSettleOnTimeout()) settle(op, null, null)
                    return@Runnable
                }
                op.invalidated = true
                operationScope.invalidate()
                op.replied = true
                if (current(t, op.socket)) {
                    send(t, id, null, BridgeFailure("TIMEOUT", "Operation timed out; outcome may be unknown. Do not retry automatically."))
                    if (ReconnectPolicy.timedOutReadCanReconnect(method))
                        lost(t, "Observation timed out. Reconnecting to the trusted computer.")
                    else pause(t, "Operation timed out. Resume locally and observe before retrying.")
                }
                // Read-only callbacks cannot apply late results. A delayed, never-dispatched call
                // fails its authority check. Accepted gestures retain the fence until the real
                // Android completion/cancellation callback, regardless of elapsed time.
                if (operationScope.canSettleOnTimeout()) settle(op, null, null)
            }.also { main.postDelayed(it, 12000) }
            try {
                val native = service ?: throw BridgeFailure("ACCESSIBILITY_DISABLED", "Accessibility is unavailable.")
                native.execute(method, params, op.generation, complete)
            } catch (e: BridgeFailure) { complete(null, e) }
            catch (_: Exception) { complete(null, BridgeFailure("UNAVAILABLE", "Android could not complete the operation.")) }
        } catch (e: BridgeFailure) {
            authorityChanged()
            send(t, id, null, e)
        }
    }
    private fun settle(op: Operation, result: JSONObject?, error: BridgeFailure?) {
        if (execution !== op) return
        val valid = isOperationCurrent(op.generation)
        op.timeout?.let { main.removeCallbacks(it) }
        if (valid && error == null && result != null && op.method in setOf("state", "screenshot")) {
            op.lease.needsObservation = false
            if (op.lease.controlId == null) op.transport.legacyNeedsObservation = false
        }
        execution = null
        check(operationScope.complete(op.id, op.generation))
        if (!op.replied && current(op.transport) && op.transport.connected)
            send(op.transport, op.id, if (valid) result else null,
                if (valid) error else BridgeFailure("CONTROL_EXPIRED", "This control task has ended. Acquire a new task explicitly."))
        authorityChanged()
    }
    private fun send(t: Transport, id: String, result: JSONObject?, error: BridgeFailure?) {
        if (!current(t) || !t.connected) return
        val message = JSONObject().put("id", id)
        if (error != null) message.put("error", JSONObject().put("code", error.code).put("message", error.message)
            .also { if (error.details.isNotEmpty()) it.put("details", JSONObject(error.details)) })
        else message.put("result", result ?: JSONObject())
        val encoded = message.toString()
        if (encoded.length > 3 * 1024 * 1024) pause(t, "Operation result exceeded the size limit.")
        else if (t.connected && t.socket?.send(encoded) != true) lost(t, "Result could not be delivered. Observe after reconnection; never retry automatically.")
    }
    private fun broadcastStatus() { transports.values.toList().forEach(::sendStatus) }
    private fun sendStatus(t: Transport) {
        if (!current(t)) return
        val owner = control.lease
        val message = TransportStatusPolicy.message(t.negotiatedV2, t.connected, !t.standby && t.record.actionsEnabled,
            t.id, owner?.computerId, owner?.name, control.waitingCount) ?: return
        val socket = t.socket ?: return
        if (!socket.send(message.toString())) main.post {
            if (current(t, socket)) lost(t, "Connection status could not be delivered.")
        }
    }
    fun refreshNotificationLanguage() { lastNotification = null; showNotification() }
    private fun taskStatus(value: ControlLeaseManager.TaskStatus): JSONObject = JSONObject()
        .put("controlId", value.controlId).put("state", value.state).apply {
            value.position?.let { put("position", it) }
            value.ownerName?.let { put("ownerName", it) }
            value.expiresInMs?.let { put("expiresInMs", it) }
        }
    private fun flushControlEvents() {
        control.drainControlEvents().forEach { event ->
            val t = transports[event.computerId] ?: return@forEach
            if (!current(t) || t.serial != event.connection || !t.connected || !t.negotiatedV2) return@forEach
            val message = JSONObject().put("type", "control_event").put("controlId", event.controlId).put("state", event.state)
            event.position?.let { message.put("position", it) }
            event.ownerName?.let { message.put("ownerName", it) }
            val socket = t.socket ?: return@forEach
            if (!socket.send(message.toString())) main.post {
                if (current(t, socket)) lost(t, "Control notification could not be delivered.")
            }
        }
    }
    private fun showNotification() {
        val value = context ?: return
        val manager = value.getSystemService(NotificationManager::class.java)
        if (transports.values.none { it.connected || it.connecting || it.retry != null }) {
            lastNotification = null
            service?.connectionNotification(NOTIFICATION_ID, null)
            manager.cancel(NOTIFICATION_ID); return
        }
        val stop = PendingIntent.getBroadcast(value, 1, Intent(value, StopSessionReceiver::class.java).setAction(STOP_ACTION), PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE)
        val open = PendingIntent.getActivity(value, 2, Intent(value, MainActivity::class.java), PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE)
        val strings = AppLanguage.resources(value)
        manager.createNotificationChannel(NotificationChannel(CHANNEL, strings.getString(R.string.session_channel), NotificationManager.IMPORTANCE_LOW))
        val owner = control.lease
        val presentation = SessionNotificationPolicy.present(transports.values.any { it.retry != null }, connected, actionsEnabled,
            owner?.name, control.pendingTaskCount, localUse.active, transports.values.any { it.connected && it.viaUsb })
        val (title, detail, short) = when (presentation.state) {
            SessionNotificationPolicy.State.RECONNECTING -> Triple(strings.getString(R.string.session_reconnecting), strings.getString(R.string.session_description), null)
            SessionNotificationPolicy.State.CONNECTING -> Triple(strings.getString(R.string.session_connecting), strings.getString(R.string.session_description), null)
            SessionNotificationPolicy.State.LOCAL_USE -> Triple(strings.getString(R.string.session_local_use),
                strings.getString(R.string.session_local_use_detail, presentation.waiting), strings.getString(R.string.session_local_use_short))
            SessionNotificationPolicy.State.CONTROLLING -> Triple(strings.getString(R.string.session_controlling),
                strings.getString(R.string.session_controlling_detail, presentation.ownerName) +
                    (if (presentation.waiting > 0) " " + strings.getString(R.string.session_queued_detail, presentation.waiting) else ""),
                strings.getString(R.string.session_controlling_short))
            SessionNotificationPolicy.State.QUEUED -> Triple(strings.getString(R.string.session_queued),
                strings.getString(R.string.session_queued_detail, presentation.waiting), strings.getString(R.string.session_queued_short, presentation.waiting))
            SessionNotificationPolicy.State.ACTIONS -> Triple(strings.getString(R.string.session_actions_enabled), strings.getString(R.string.session_description), null)
            SessionNotificationPolicy.State.READ_ONLY -> Triple(strings.getString(R.string.session_read_only), strings.getString(R.string.session_description), null)
        }
        val text = if (presentation.viaUsb) strings.getString(R.string.session_via_usb) + " · " + detail else detail
        // The lease timer calls this every second. Re-posting identical content made SystemUI
        // rebuild the notification about twice a second; only post real changes.
        val signature = listOf(title, text, presentation.promote, controlStartedAt.takeIf { presentation.state == SessionNotificationPolicy.State.CONTROLLING },
            service?.foregroundProtected, service != null).joinToString("\u0000")
        if (signature == lastNotification && service?.foregroundProtected == true) return
        lastNotification = signature
        val builder = Notification.Builder(value, CHANNEL).setSmallIcon(android.R.drawable.ic_menu_view)
            .setContentTitle(if (presentation.promote) title else "PhoneBridge • $title").setContentText(text)
            .setStyle(Notification.BigTextStyle().bigText(text))
            .setContentIntent(open).setOngoing(true).setOnlyAlertOnce(true).setVisibility(Notification.VISIBILITY_PRIVATE)
            .setCategory(if (presentation.promote) Notification.CATEGORY_PROGRESS else Notification.CATEGORY_SERVICE)
            .addAction(Notification.Action.Builder(null, strings.getString(R.string.session_stop), stop).build())
        if (presentation.state == SessionNotificationPolicy.State.CONTROLLING && controlStartedAt > 0) {
            builder.setWhen(controlStartedAt).setShowWhen(true).setUsesChronometer(true)
        }
        if (presentation.promote) {
            // Live Update request (Android 16 QPR1+). Earlier systems and OEM shades that do not
            // support promotion show the same content as an ordinary ongoing notification.
            builder.addExtras(android.os.Bundle().apply { putBoolean(REQUEST_PROMOTED_ONGOING, true) })
            if (Build.VERSION.SDK_INT >= 36 && short != null) runCatching { builder.setShortCriticalText(short) }
        }
        val notification = builder.build()
        service?.connectionNotification(NOTIFICATION_ID, notification)
    }
}

class StopSessionReceiver : BroadcastReceiver() {
    override fun onReceive(context: Context, intent: Intent) {
        if (intent.action == BridgeSession.STOP_ACTION) { BridgeSession.initialize(context); BridgeSession.disconnect() }
    }
}
