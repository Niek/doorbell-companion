package nl.niek.doorbellcompanion

import android.content.Context
import android.content.SharedPreferences
import android.content.pm.PackageManager
import android.os.Build
import android.util.Log
import io.flutter.FlutterInjector
import okhttp3.Call
import okhttp3.Callback
import okhttp3.FormBody
import okhttp3.HttpUrl
import okhttp3.HttpUrl.Companion.toHttpUrlOrNull
import okhttp3.MediaType.Companion.toMediaType
import okhttp3.OkHttpClient
import okhttp3.Request
import okhttp3.RequestBody.Companion.toRequestBody
import okhttp3.Response
import okhttp3.WebSocket
import okhttp3.WebSocketListener
import org.json.JSONArray
import org.json.JSONObject
import java.io.IOException
import java.util.UUID
import java.util.concurrent.ConcurrentHashMap
import java.util.concurrent.CountDownLatch
import java.util.concurrent.ExecutorService
import java.util.concurrent.Executors
import java.util.concurrent.TimeUnit
import java.util.concurrent.atomic.AtomicBoolean
import java.util.concurrent.atomic.AtomicInteger
import java.util.concurrent.atomic.AtomicReference

internal fun JSONObject.optNonBlankString(key: String): String? =
    if (isNull(key)) null else optString(key).takeIf { it.isNotBlank() }

// The network interceptor has no Android context. Resolve its error where it is displayed.
private class UnverifiedHost(val host: String) : IOException("Home Assistant at $host did not confirm its identity")

internal fun Throwable.userMessage(context: Context, fallback: Int): String =
    if (this is UnverifiedHost) context.getString(R.string.androidHostUnverified, host)
    else message ?: context.getString(fallback)

internal fun String.hasMdnsHost(): Boolean =
    toHttpUrlOrNull()?.host?.endsWith(".local", ignoreCase = true) == true

/** A Home Assistant entity that can be triggered with one tap from the call screen. */
data class ActionInfo(
    val entityId: String,
    val name: String,
    val supportsOpen: Boolean = false,
    val homeIcon: String? = null,
) {
    val domain: String get() = entityId.substringBefore('.')
}

internal class ActionSource(val cameraEntityId: String, private val doorbellName: String) {
    fun serviceData(action: ActionInfo): Map<String, Any> = buildMap {
        put("entity_id", action.entityId)
        if (action.domain == "script") {
            put("variables", mapOf("camera_entity_id" to cameraEntityId, "doorbell_name" to doorbellName))
        }
    }
}

data class DoorbellInfo(
    val cameraEntityId: String,
    val name: String,
    val ringEntityIds: List<String>,
    val nativeRingEvents: Set<String> = emptySet(),
)

object HomeAssistantAuth {
    val RELAY_BASE_URL: String = BuildConfig.RELAY_BASE_URL.trimEnd('/')
    val ANDROID_CLIENT_ID: String = "$RELAY_BASE_URL/android"
    val PUSH_RELAY_URL: String = "$RELAY_BASE_URL/push"
    private const val PREFS = "doorbell_companion"
    private const val PENDING_REVOCATION = "ha_pending_revocation"
    private const val PENDING_OUTCOME = "ha_pending_disconnect_outcome"
    private const val SYNCED_SUBSCRIPTION = "ha_synced_subscription"
    /** Whether the signed-in Home Assistant user is an administrator (refreshed on every discovery). */
    private const val IS_ADMIN = "ha_is_admin"
    /** Whether Home Assistant has the call signalling script (protocol 2), refreshed on discovery. */
    private const val CALL_SCRIPT = "ha_call_script"
    private const val USER_ID = "ha_user_id"
    const val CALL_SCRIPT_ID = CallScript.ID
    private val jsonMedia = "application/json; charset=utf-8".toMediaType()
    private val nonAlnum = Regex("[^a-z0-9]+")

    val ioExecutor: ExecutorService = Executors.newCachedThreadPool()

    /** Plain-HTTP Home Assistant origins other than the sign-in URL, with the host and instance ID each must confirm. */
    private val unverifiedHttpOrigins = ConcurrentHashMap<String, Pair<String, String>>()
    @Volatile private var instanceIdFetchedAt = 0L

    val httpClient: OkHttpClient = OkHttpClient.Builder()
        .connectTimeout(8, TimeUnit.SECONDS)
        .readTimeout(15, TimeUnit.SECONDS)
        .pingInterval(20, TimeUnit.SECONDS)
        .dns(LocalHomeAssistant.dns)
        .socketFactory(LocalHomeAssistant.socketFactory)
        .addInterceptor { chain ->
            // Only plain-HTTP calls wait here, on their own thread, so HTTPS calls in the same race start right away.
            val url = chain.request().url
            val instanceId = unverifiedHttpOrigins[origin(url)]?.second
            if (instanceId != null) {
                val route = LocalHomeAssistant.verify(url.host, instanceId) { chain.call().isCanceled() }
                    ?: throw UnverifiedHost(url.host)
                LocalHomeAssistant.withRoute(route) { chain.proceed(chain.request()) }
            } else {
                chain.proceed(chain.request())
            }
        }
        .build()

    @Volatile private var cachedToken: String? = null
    @Volatile private var cachedExpiresAt: Long = 0L
    private val tokenLock = Any()
    private val pushLock = Any()

    fun prefs(context: Context): SharedPreferences =
        context.getSharedPreferences(PREFS, Context.MODE_PRIVATE)

    fun isConfigured(context: Context): Boolean {
        val p = prefs(context)
        return !p.getString("ha_url", null).isNullOrBlank() &&
            !p.getString("ha_refresh_token", null).isNullOrBlank()
    }

    fun isPendingDisconnect(context: Context): Boolean =
        prefs(context).contains(PENDING_REVOCATION)

    fun isPushSynced(context: Context): Boolean {
        val p = prefs(context)
        val fcmToken = p.getString("fcm_token", null)?.takeIf { it.isNotBlank() } ?: return false
        return !p.contains(PENDING_REVOCATION) &&
            !p.getString("ha_webhook_id", null).isNullOrBlank() &&
            !p.getString("ha_notify_service", null).isNullOrBlank() &&
            p.getString("ha_push_url", null) == PUSH_RELAY_URL &&
            p.getString("ha_registered_push_token", null) == fcmToken &&
            p.getString(SYNCED_SUBSCRIPTION, null) == subscriptionFingerprint(context)
    }

    fun getBaseUrl(context: Context): String? = prefs(context).getString("ha_url", null)

    fun getInternalUrl(context: Context): String? {
        val p = prefs(context)
        val internal = p.getString("ha_internal_url", null)?.takeIf { it.isNotBlank() } ?: return null
        val external = p.getString("ha_url", null)?.trimEnd('/')
        return internal.trimEnd('/').takeIf { !it.equals(external, ignoreCase = true) }
    }

    fun getExternalUrl(context: Context): String? =
        prefs(context).getString("ha_external_url", null)?.takeIf { it.isNotBlank() }?.trimEnd('/')

    /**
     * Deduplicated Home Assistant endpoints ordered LAN-first, then external, then primary sign-in URL.
     * Plain-HTTP endpoints other than the sign-in URL only get requests after they confirm the instance ID.
     */
    fun endpoints(context: Context): List<String> {
        val signInUrl = getBaseUrl(context)?.trimEnd('/')
        val urls = listOfNotNull(getInternalUrl(context), getExternalUrl(context), signInUrl)
            .distinctBy { it.lowercase() }
        val instanceId = prefs(context).getString("ha_instance_id", null).orEmpty()
        val signInOrigin = signInUrl?.toHttpUrlOrNull()?.let(::origin)
        val activeUnverified = mutableMapOf<String, Pair<String, String>>()
        for (url in urls) {
            val parsed = url.toHttpUrlOrNull()?.takeIf { !it.isHttps } ?: continue
            val key = origin(parsed)
            if (key != signInOrigin) {
                activeUnverified[key] = parsed.host to instanceId
            }
        }
        unverifiedHttpOrigins.keys.retainAll(activeUnverified.keys)
        unverifiedHttpOrigins.putAll(activeUnverified)
        LocalHomeAssistant.watch(context) { unverifiedHttpOrigins.values.toList() }
        if (instanceId.isBlank() && unverifiedHttpOrigins.isNotEmpty()) fetchInstanceId(context, urls)
        return urls
    }

    private fun origin(url: HttpUrl) = "${url.scheme}://${url.host}:${url.port}"

    /** Installs from before local verification have no instance ID; fetch it in the background, at most once a minute. */
    private fun fetchInstanceId(context: Context, urls: List<String>) {
        val webhookId = prefs(context).getString("ha_webhook_id", null)?.takeIf { it.isNotBlank() } ?: return
        val now = System.currentTimeMillis()
        synchronized(this) {
            if (now - instanceIdFetchedAt < 60_000L) return
            instanceIdFetchedAt = now
        }
        val appContext = context.applicationContext
        val signInOrigin = getBaseUrl(appContext)?.trimEnd('/')?.toHttpUrlOrNull()?.let(::origin)
        val trustedUrls = urls.filter { candidate ->
            val parsed = candidate.toHttpUrlOrNull() ?: return@filter false
            parsed.isHttps || origin(parsed) == signInOrigin
        }
        ioExecutor.execute {
            if (trustedUrls.any { saveInstanceId(appContext, it, webhookId) }) {
                endpoints(appContext)
                LocalHomeAssistant.precheck(unverifiedHttpOrigins.values.toList())
            }
        }
    }

    fun saveInternalUrl(context: Context, rawUrl: String?) {
        val normalized = rawUrl?.trim()?.takeIf { it.isNotBlank() && it != "null" }
            ?.let(::validateBaseUrl) ?: return
        val base = getBaseUrl(context)?.trimEnd('/')
        if (normalized.equals(base, ignoreCase = true)) return
        prefs(context).edit().putString("ha_internal_url", normalized).apply()
    }

    /**
     * Signs out of Home Assistant. Returns a notice when this phone's Mobile App entry is still
     * listed because only an administrator can delete it, and says whether it still gets rings.
     */
    fun disconnect(context: Context, forceLocal: Boolean = false): String? = synchronized(pushLock) {
        val p = prefs(context)
        val baseUrl = p.getString("ha_url", null) ?: return@synchronized null
        var outcome = RegistrationCleanup.Outcome.NONE
        if (!forceLocal) {
            val refresh = p.getString("ha_refresh_token", null)
                ?: error(context.getString(R.string.androidMissingCredentials))
            val candidates = endpoints(context).ifEmpty { listOf(baseUrl) }
            val webhookId = p.getString("ha_webhook_id", null)?.takeIf { it.isNotBlank() }
            var endpoint = p.getString(PENDING_REVOCATION, null)
            if (endpoint == null) {
                val token = try {
                    cameraAccessToken(context, forceRefresh = true)
                } catch (_: RefreshTokenRejected) {
                    // Home Assistant already rejected this refresh token (for example, after a backup restore or
                    // when the user was deactivated). The registration webhook keeps delivering rings, so retire
                    // it while this phone still knows it. httpClient only sends to verified local endpoints.
                    val retired = webhookId?.let { id ->
                        RegistrationCleanup.retireOnAny(candidates) { retireRegistration(context, it, id) }
                    }
                    val notice = notice(context, RegistrationCleanup.Outcome.of(retired))
                    clearLocalSession(context)
                    return@synchronized notice
                } ?: error(context.getString(R.string.androidSignInVerificationFailed))
                endpoint = firstReachableEndpoint(candidates, token)
                    ?: error(context.getString(R.string.androidCheckConnection))

                val isAdmin = if (p.contains(IS_ADMIN)) p.getBoolean(IS_ADMIN, false) else null
                val retire = when (RegistrationCleanup.plan(isAdmin, webhookId != null)) {
                    RegistrationCleanup.Plan.NOTHING -> false
                    RegistrationCleanup.Plan.RETIRE -> true
                    RegistrationCleanup.Plan.DELETE_ENTRY -> {
                        // A role saved before the user lost admin rights gets 401/403 here; retire instead.
                        val entryId = registrationEntryId(context, endpoint, token, webhookId)
                        entryId != null && !deleteRegistration(context, endpoint, token, entryId)
                    }
                }
                if (retire) {
                    // Deactivating a user does not stop its webhook either, so clear the push
                    // target and subscriptions before the session is revoked.
                    val retired = webhookId != null &&
                        RegistrationCleanup.retireOnAny(listOf(endpoint)) { retireRegistration(context, it, webhookId) }
                    outcome = RegistrationCleanup.Outcome.of(retired)
                }
                // A retry after revocation must work even if the server already invalidated this session,
                // and must still show the cleanup warning.
                check(
                    p.edit()
                        .putString(PENDING_REVOCATION, endpoint)
                        .putString(PENDING_OUTCOME, outcome.saved)
                        .commit()
                ) { context.getString(R.string.androidSaveDisconnectFailed) }
            } else {
                outcome = RegistrationCleanup.Outcome.fromSaved(p.getString(PENDING_OUTCOME, null))
            }

            check((listOf(endpoint) + candidates).distinct().any { revokeSession(it, refresh) }) {
                context.getString(R.string.nativeRevokeSessionFailed)
            }
        }
        val notice = notice(context, outcome)
        clearLocalSession(context)
        notice
    }

    private fun notice(context: Context, outcome: RegistrationCleanup.Outcome): String? = when (outcome) {
        RegistrationCleanup.Outcome.NONE -> null
        RegistrationCleanup.Outcome.REMOVABLE -> removableEntryNotice(context)
        RegistrationCleanup.Outcome.STILL_REGISTERED -> stillRegisteredNotice(context)
    }

    private fun removableEntryNotice(context: Context) =
        context.getString(R.string.nativeRemovableEntry, deviceName(context))

    private fun stillRegisteredNotice(context: Context) =
        context.getString(R.string.nativeStillRegistered, deviceName(context))

    /**
     * Leaves a registration that this session cannot delete without a push target or doorbells.
     * Returns true only when Home Assistant confirms both changes; throws [IOException] when the
     * endpoint can't be reached.
     */
    private fun retireRegistration(context: Context, endpoint: String, webhookId: String): Boolean {
        val service = prefs(context).getString("ha_notify_service", null)
        val subscription = JSONObject().put("service", service ?: JSONObject.NULL).put("doorbells", JSONObject())
        fun post(command: JSONObject): Pair<Int, JSONObject?> {
            val request = Request.Builder().url("$endpoint/api/webhook/$webhookId")
                .post(command.toString().toRequestBody(jsonMedia)).build()
            return cleanupCall(request).use { response ->
                response.code to runCatching { JSONObject(response.body?.string().orEmpty()) }.getOrNull()
            }
        }

        val (sensorStatus, sensorReply) = post(JSONObject().put("type", "register_sensor").put("data", JSONObject()
            .put("type", "sensor")
            .put("unique_id", "doorbell_companion_subscription")
            .put("name", "Doorbell subscription")
            .put("entity_category", "diagnostic")
            .put("state", 0)
            .put("attributes", JSONObject().put("doorbell_companion_subscription", subscription))))
        if (!RegistrationCleanup.sensorCleared(sensorStatus, sensorReply?.optBoolean("success") == true)) return false

        // Home Assistant ignores update_registration without the device fields, so send them all.
        val (status, reply) = post(JSONObject().put("type", "update_registration").put("data", JSONObject()
            .put("app_version", appVersion(context))
            .put("device_name", deviceName(context))
            .put("manufacturer", Build.MANUFACTURER)
            .put("model", Build.MODEL)
            .put("os_version", Build.VERSION.RELEASE)
            .put("app_data", JSONObject())))
        val appData = reply?.optJSONObject("app_data")?.let { data ->
            data.keys().asSequence().associateWith { data.opt(it) }
        }
        return RegistrationCleanup.registrationRetired(status, reply?.optString("app_id"), appData, context.packageName)
    }

    private fun clearLocalSession(context: Context) {
        val p = prefs(context)
        synchronized(tokenLock) {
            cachedToken = null
            cachedExpiresAt = 0L
            unverifiedHttpOrigins.clear()
            LocalHomeAssistant.clear()
            p.edit()
                .remove("ha_url")
                .remove("ha_internal_url")
                .remove("ha_external_url")
                .remove("ha_client_id")
                .remove("ha_access_token")
                .remove("ha_refresh_token")
                .remove("ha_token_expires_at")
                .remove("ha_doorbells")
                .remove("ha_disabled_cameras")
                .remove("ha_actions_available")
                .remove("ha_actions")
                .remove("ha_action_icons")
                .remove("ha_action_lock_screen")
                .remove("ha_ice_servers")
                .remove("ha_ice_servers_time")
                .remove("ha_notify_service")
                .remove("ha_webhook_id")
                .remove("ha_push_url")
                .remove("ha_two_way_cameras")
                .remove("ha_data_channels")
                .remove("ha_registered_push_token")
                .remove("ha_legacy_device")
                .remove("ha_instance_id")
                .remove("last_doorbell_name")
                .remove("last_ha_camera")
                .remove(SYNCED_SUBSCRIPTION)
                .remove(IS_ADMIN)
                .remove(CALL_SCRIPT)
                .remove(USER_ID)
                .remove(PENDING_REVOCATION)
                .remove(PENDING_OUTCOME)
                .apply()
        }
    }

    private fun registrationEntryId(context: Context, endpoint: String, token: String, webhookId: String?): String? {
        val deviceId = webhookId?.let { id ->
            val request = Request.Builder().url("$endpoint/api/webhook/$id")
                .post(JSONObject().put("type", "get_config").toString().toRequestBody(jsonMedia))
                .build()
            try {
                cleanupCall(request).use { response ->
                    when (response.code) {
                        404, 410 -> null
                        200 -> response.body?.string()?.takeIf { it.isNotBlank() }?.let { body ->
                            runCatching { JSONObject(body).optNonBlankString("hass_device_id") }.getOrNull()
                                ?: error(context.getString(R.string.nativeUnknownRegistration))
                        }
                        else -> error(context.getString(R.string.androidRegistrationHttpError, response.code.toString()))
                    }
                }
            } catch (_: IOException) {
                error(context.getString(R.string.androidRegistrationFailed))
            }
        }
        val expectedRegId = registrationDeviceId(context)
        val devices = registeredDevices(context, endpoint, token)
        val matching = (0 until devices.length()).mapNotNull { devices.optJSONObject(it) }.filter { device ->
            val identifiers = device.optJSONArray("identifiers") ?: return@filter false
            (0 until identifiers.length()).any {
                val identifier = identifiers.optJSONArray(it)
                identifier?.optString(0) == "mobile_app" && identifier.optString(1) == expectedRegId
            }
        }
        if (deviceId == null && matching.isEmpty()) return null
        val device = matching.singleOrNull { it.optString("id") == deviceId }
            ?: error(context.getString(R.string.nativeRegistrationMismatch))
        val entries = device.optJSONArray("config_entries")
        val entryId = if (entries == null) device.optNonBlankString("config_entry_id")
            else if (entries.length() == 1 && !entries.isNull(0)) entries.optString(0).takeIf { it.isNotBlank() } else null
        return entryId
            ?: error(context.getString(R.string.nativeUnknownMobileApp))
    }

    private fun registeredDevices(context: Context, endpoint: String, token: String): JSONArray {
        val devices = AtomicReference<JSONArray>()
        val done = CountDownLatch(1)
        val socket = httpClient.newWebSocket(Request.Builder().url(wsUrl(endpoint)).build(), object : WebSocketListener() {
            override fun onMessage(webSocket: WebSocket, text: String) {
                try {
                    val message = JSONObject(text)
                    when (message.optString("type")) {
                        "auth_required" -> webSocket.send(JSONObject().put("type", "auth").put("access_token", token).toString())
                        "auth_ok" -> webSocket.send("""{"id":1,"type":"config/device_registry/list"}""")
                        "auth_invalid" -> done.countDown()
                        "result" -> if (message.optInt("id") == 1) {
                            if (message.optBoolean("success")) devices.set(message.optJSONArray("result"))
                            done.countDown()
                        }
                    }
                } catch (_: Exception) {
                    done.countDown()
                }
            }

            override fun onClosing(webSocket: WebSocket, code: Int, reason: String) { done.countDown() }
            override fun onFailure(webSocket: WebSocket, t: Throwable, response: Response?) { done.countDown() }
        })
        try {
            done.await(8, TimeUnit.SECONDS)
            return devices.get() ?: error(context.getString(R.string.androidDeviceRegistryFailed))
        } finally {
            socket.cancel()
        }
    }

    private fun revokeSession(endpoint: String, token: String): Boolean {
        val form = FormBody.Builder().add("token", token)
        fun post(path: String, body: FormBody) = cleanupCall(Request.Builder().url("$endpoint/$path").post(body).build())
        return try {
            post("auth/revoke", form.build()).use {
                if (it.code != 404 && it.code != 405) return it.code == 200 && it.body?.string().orEmpty().isEmpty()
            }
            post("auth/token", form.add("action", "revoke").build()).use {
                it.code == 200 && it.body?.string().orEmpty().isEmpty()
            }
        } catch (_: IOException) {
            false
        }
    }

    private fun cleanupCall(request: Request): Response = httpClient.newCall(request).apply {
        timeout().timeout(8, TimeUnit.SECONDS)
    }.execute()

    /** Races all candidate endpoints in parallel and returns the first that responds OK to `/api/`. */
    private fun firstReachableEndpoint(endpoints: List<String>, token: String): String? {
        if (endpoints.isEmpty()) return null
        if (endpoints.size == 1) {
            val only = endpoints.first()
            return try {
                cleanupCall(haRequest(only, token, "/api/").build()).use { if (it.isSuccessful) only else null }
            } catch (_: IOException) {
                null
            }
        }
        val winner = AtomicReference<String?>(null)
        val pending = AtomicInteger(endpoints.size)
        val done = CountDownLatch(1)
        val calls = endpoints.map { url ->
            val call = httpClient.newCall(haRequest(url, token, "/api/").build()).apply {
                timeout().timeout(8, TimeUnit.SECONDS)
            }
            call.enqueue(object : Callback {
                override fun onFailure(call: Call, e: IOException) {
                    if (pending.decrementAndGet() == 0) done.countDown()
                }

                override fun onResponse(call: Call, response: Response) {
                    try {
                        response.use {
                            if (it.isSuccessful && winner.compareAndSet(null, url)) done.countDown()
                        }
                    } finally {
                        if (pending.decrementAndGet() == 0) done.countDown()
                    }
                }
            })
            call
        }
        return try {
            done.await(8, TimeUnit.SECONDS)
            winner.get()
        } finally {
            calls.forEach { it.cancel() }
        }
    }

    fun normalizeBaseUrl(raw: String): String {
        var trimmed = raw.trim()
        if (!trimmed.startsWith("http://", ignoreCase = true) && !trimmed.startsWith("https://", ignoreCase = true)) {
            trimmed = "https://$trimmed"
        }
        return trimmed.trimEnd('/')
    }

    /** Returns a normalized HTTP(S) base URL without credentials, query, or fragment, or null if invalid. */
    fun validateBaseUrl(raw: String): String? {
        val trimmed = raw.trim()
        if (trimmed.isEmpty()) return null
        val schemeIdx = trimmed.indexOf("://")
        if (schemeIdx != -1) {
            val scheme = trimmed.substring(0, schemeIdx).lowercase()
            if (scheme != "http" && scheme != "https") return null
        }
        val normalized = normalizeBaseUrl(trimmed)
        val parsed = normalized.toHttpUrlOrNull() ?: return null
        if (parsed.username.isNotEmpty() || parsed.password.isNotEmpty()) return null
        if (parsed.query != null || parsed.fragment != null) return null
        if (parsed.host.isBlank()) return null
        return normalized
    }

    fun wsUrl(baseUrl: String): String {
        val clean = baseUrl.trimEnd('/')
        return when {
            clean.startsWith("https://", ignoreCase = true) -> "wss://" + clean.substring(8) + "/api/websocket"
            clean.startsWith("http://", ignoreCase = true) -> "ws://" + clean.substring(7) + "/api/websocket"
            else -> "wss://$clean/api/websocket"
        }
    }

    fun exchangeCode(context: Context, baseUrl: String, code: String, clientId: String, verifier: String): Boolean {
        val cleanUrl = normalizeBaseUrl(baseUrl)
        val form = FormBody.Builder()
            .add("grant_type", "authorization_code")
            .add("code", code)
            .add("client_id", clientId)
            .add("code_verifier", verifier)
            .build()
        val req = Request.Builder().url("$cleanUrl/auth/token").post(form).build()
        // The URL the user signs in to is trusted as entered, even if an earlier sign-in found it on the LAN.
        unverifiedHttpOrigins.remove(origin(req.url))
        var lastError: Exception? = null
        for (attempt in 1..6) {
            try {
                httpClient.newCall(req).execute().use { resp ->
                    if (!resp.isSuccessful) return false
                    val body = JSONObject(resp.body?.string() ?: return false)
                    val access = body.optString("access_token")
                    val refresh = body.optString("refresh_token")
                    val expiresIn = body.optLong("expires_in", 1800L)
                    if (access.isBlank() || refresh.isBlank()) return false
                    val expiresAt = System.currentTimeMillis() + expiresIn * 1000L
                    synchronized(tokenLock) {
                        cachedToken = access
                        cachedExpiresAt = expiresAt
                        val prefs = prefs(context)
                        val editor = prefs.edit()
                        if (prefs.getString("ha_url", null) != cleanUrl) {
                            unverifiedHttpOrigins.clear()
                            LocalHomeAssistant.clear()
                            editor.remove("ha_internal_url")
                                .remove("ha_external_url")
                                .remove("ha_instance_id")
                                .remove("ha_webhook_id")
                                .remove("ha_push_url")
                                .remove("ha_registered_push_token")
                                .remove("ha_notify_service")
                                .remove("ha_doorbells")
                                .remove("ha_disabled_cameras")
                .remove("ha_actions_available")
                .remove("ha_actions")
                .remove("ha_action_icons")
                .remove("ha_action_lock_screen")
                                .remove("ha_two_way_cameras")
                                .remove("ha_data_channels")
                                .remove("ha_legacy_device")
                                .remove("ha_ice_servers")
                                .remove("ha_ice_servers_time")
                                .remove("last_doorbell_name")
                                .remove("last_ha_camera")
                                .remove(SYNCED_SUBSCRIPTION)
                                .remove(PENDING_REVOCATION)
                                .remove(PENDING_OUTCOME)
                        }
                        editor
                            .putString("ha_url", cleanUrl)
                            .putString("ha_client_id", clientId)
                            .putString("ha_access_token", access)
                            .putString("ha_refresh_token", refresh)
                            .putLong("ha_token_expires_at", expiresAt)
                            .apply()
                    }
                    return true
                }
            } catch (e: IOException) {
                lastError = e
                if (attempt < 6) Thread.sleep(350L)
            }
        }
        throw (lastError ?: IOException(context.getString(R.string.androidNetworkUnavailable)))
    }

    /** Fast non-blocking check for a still-valid access token. */
    fun peekAccessToken(context: Context): String? {
        val now = System.currentTimeMillis()
        cachedToken?.takeIf { it.isNotBlank() && now < cachedExpiresAt - 120_000L }?.let { return it }
        val p = prefs(context)
        val stored = p.getString("ha_access_token", null)
        val exp = p.getLong("ha_token_expires_at", 0L)
        if (!stored.isNullOrBlank() && now < exp - 120_000L) {
            cachedToken = stored
            cachedExpiresAt = exp
            return stored
        }
        return null
    }

    class RefreshTokenRejected : Exception()

    fun getAccessToken(context: Context, forceRefresh: Boolean = false): String? = try {
        cameraAccessToken(context, forceRefresh)
    } catch (_: RefreshTokenRejected) {
        null
    }

    fun cameraAccessToken(context: Context, forceRefresh: Boolean = false): String? {
        if (!forceRefresh) {
            peekAccessToken(context)?.let { return it }
        }
        synchronized(tokenLock) {
            val p = prefs(context)
            if (!forceRefresh) {
                peekAccessToken(context)?.let { return it }
            }
            val refresh = p.getString("ha_refresh_token", null) ?: return null
            val clientId = p.getString("ha_client_id", ANDROID_CLIENT_ID) ?: ANDROID_CLIENT_ID
            val candidates = endpoints(context)
            val refreshed = refreshOAuthToken(candidates, refresh, clientId) ?: return null
            cachedToken = refreshed.first
            cachedExpiresAt = refreshed.second
            p.edit()
                .putString("ha_access_token", refreshed.first)
                .putLong("ha_token_expires_at", refreshed.second)
                .apply()
            return refreshed.first
        }
    }

    private fun refreshOAuthToken(endpoints: List<String>, refreshToken: String, clientId: String): Pair<String, Long>? {
        val form = FormBody.Builder()
            .add("grant_type", "refresh_token")
            .add("refresh_token", refreshToken)
            .add("client_id", clientId)
            .build()
        val calls = endpoints.mapNotNull { endpoint ->
            val url = endpoint.toHttpUrlOrNull() ?: return@mapNotNull null
            val request = Request.Builder().url(url.newBuilder().addPathSegments("auth/token").build()).post(form).build()
            httpClient.newCall(request).apply { timeout().timeout(8, TimeUnit.SECONDS) }
        }
        if (calls.isEmpty()) return null
        val result = AtomicReference<Pair<String, Long>?>(null)
        val rejected = AtomicBoolean(false)
        val pending = AtomicInteger(calls.size)
        val done = CountDownLatch(1)
        val callback = object : Callback {
            override fun onFailure(call: Call, e: IOException) {
                if (pending.decrementAndGet() == 0) done.countDown()
            }

            override fun onResponse(call: Call, response: Response) {
                try {
                    response.use {
                        if (!it.isSuccessful && it.code != 400) return
                        val body = JSONObject(it.body?.string().orEmpty())
                        if (!it.isSuccessful) {
                            if (body.optString("error") == "invalid_grant") rejected.set(true)
                            return
                        }
                        val token = body.optString("access_token")
                        if (token.isBlank()) return
                        val expiresAt = System.currentTimeMillis() + body.optLong("expires_in", 1800L) * 1000L
                        if (result.compareAndSet(null, token to expiresAt)) done.countDown()
                    }
                } catch (_: Exception) {
                    // The other endpoint may still return a usable token.
                } finally {
                    if (pending.decrementAndGet() == 0) done.countDown()
                }
            }
        }
        return try {
            calls.forEach { it.enqueue(callback) }
            done.await(8, TimeUnit.SECONDS)
            val token = result.get()
            if (token == null && rejected.get()) throw RefreshTokenRejected()
            token.also { if (it == null) Log.w("DoorbellCompanion", "HA token refresh failed") }
        } finally {
            calls.forEach { it.cancel() }
        }
    }

    fun syncPushTokenIfRegistered(context: Context, newToken: String) {
        ioExecutor.execute {
            synchronized(pushLock) {
                val p = prefs(context)
                if (p.contains(PENDING_REVOCATION)) return@synchronized
                val webhookId = p.getString("ha_webhook_id", null)?.takeIf { it.isNotBlank() } ?: return@synchronized
                val pushUrl = p.getString("ha_push_url", null)?.takeIf { it.isNotBlank() } ?: return@synchronized
                val candidates = endpoints(context)
                if (candidates.isEmpty()) return@synchronized
                try {
                    var result = RegistrationUpdateResult.FAILED
                    for (endpoint in candidates) {
                        result = try {
                            updateRegistration(context, endpoint, webhookId, pushUrl, newToken)
                        } catch (_: IOException) {
                            RegistrationUpdateResult.FAILED
                        }
                        if (result == RegistrationUpdateResult.UPDATED || result == RegistrationUpdateResult.NOT_FOUND) {
                            break
                        }
                    }
                    Log.i("DoorbellCompanion", "Push token sync via webhook: result=$result")
                    when (result) {
                        RegistrationUpdateResult.UPDATED ->
                            p.edit().putString("ha_registered_push_token", newToken).apply()
                        RegistrationUpdateResult.NOT_FOUND ->
                            setupPushAutomation(context)
                        RegistrationUpdateResult.FAILED -> Unit
                    }
                } catch (e: Exception) {
                    Log.w("DoorbellCompanion", "Push token sync failed: ${e.message}")
                }
            }
        }
    }

    fun discoverDoorbellsAndWarmup(context: Context): List<DoorbellInfo> {
        val candidates = endpoints(context)
        if (candidates.isEmpty()) error(context.getString(R.string.androidNotConfigured))
        val p = prefs(context)
        var token = getAccessToken(context) ?: error(context.getString(R.string.androidAuthenticationFailed))
        var endpoint = firstReachableEndpoint(candidates, token)
        var refreshed = false
        if (endpoint == null) {
            // A stale/revoked cached token returns 401 on reachable endpoints; refresh once and re-probe.
            token = getAccessToken(context, forceRefresh = true)
                ?: error(context.getString(R.string.androidAuthenticationFailed))
            refreshed = true
            endpoint = firstReachableEndpoint(candidates, token) ?: error(context.getString(R.string.nativeReachFailed))
        }

        var warmup = runWarmupSession(context, endpoint, token)
        if (warmup == null && !refreshed) {
            // The cached access token was rejected. Refresh it and retry once.
            token = getAccessToken(context, forceRefresh = true)
                ?: error(context.getString(R.string.androidAuthenticationRejected))
            val retryEndpoint = firstReachableEndpoint(candidates, token) ?: endpoint
            warmup = runWarmupSession(context, retryEndpoint, token)
        }
        val finalWarmup = warmup ?: error(context.getString(R.string.androidAuthenticationRejected))

        val doorbells = finalWarmup.doorbells
        val arr = JSONArray()
        for (db in doorbells) {
            arr.put(
                JSONObject()
                    .put("camera_entity_id", db.cameraEntityId)
                    .put("name", db.name)
                    .put("ring_entity_ids", JSONArray(db.ringEntityIds))
                    .put("native_ring_events", JSONArray(db.nativeRingEvents))
            )
        }

        // Push setup can run before discovery, and older versions never saved the user ID.
        val newUser = finalWarmup.userId != null && finalWarmup.userId != p.getString(USER_ID, null)
        val editor = p.edit().putString("ha_doorbells", arr.toString())
            .putBoolean(IS_ADMIN, finalWarmup.isAdmin)
            .putBoolean(CALL_SCRIPT, finalWarmup.hasCallScript)
            .apply { finalWarmup.userId?.let { putString(USER_ID, it) } }
        val actionsJson = JSONArray()
        for (action in finalWarmup.actions) {
            actionsJson.put(
                JSONObject().put("entity_id", action.entityId).put("name", action.name)
                    .put("supports_open", action.supportsOpen)
                    .put("icon", action.homeIcon)
            )
        }
        editor.putString("ha_actions_available", actionsJson.toString())
        val baseUrl = getBaseUrl(context)?.trimEnd('/')

        val configResult = finalWarmup.config
        configResult?.optNonBlankString("internal_url")
            ?.let(::validateBaseUrl)
            ?.takeIf { !it.equals(baseUrl, ignoreCase = true) }
            ?.let { advertised ->
                val existingInternal = getInternalUrl(context)
                val existingIsIp = existingInternal != null && !existingInternal.hasMdnsHost()
                val advertisedIsLocal = advertised.hasMdnsHost()
                if (!(existingIsIp && advertisedIsLocal)) {
                    editor.putString("ha_internal_url", advertised)
                }
            }

        if (configResult != null) {
            val advertisedExternal = configResult.optNonBlankString("external_url")?.let(::validateBaseUrl)
            if (advertisedExternal != null) {
                editor.putString("ha_external_url", advertisedExternal)
            } else {
                editor.remove("ha_external_url")
            }
        }

        doorbells.firstNotNullOfOrNull { db ->
            finalWarmup.clientConfigResults[db.cameraEntityId]
                ?.takeIf { it.optBoolean("success", false) }
                ?.optJSONObject("result")
                ?.optJSONObject("configuration")
                ?.optJSONArray("iceServers")
        }?.let {
            editor.putString("ha_ice_servers", it.toString())
            editor.putLong("ha_ice_servers_time", System.currentTimeMillis())
        }
        val twoWayCameras = mutableSetOf<String>()
        for (db in doorbells) {
            val capMsg = finalWarmup.capabilityResults[db.cameraEntityId]
            val supportsTwoWay = twoWayCapability(capMsg) ?: supportsTwoWayAudio(context, db.cameraEntityId)
            if (supportsTwoWay) twoWayCameras.add(db.cameraEntityId)
        }
        editor.putStringSet("ha_two_way_cameras", twoWayCameras)
        val dataChannels = JSONObject()
        for (db in doorbells) {
            // Keep the previous label if this camera's config did not arrive before the warmup finished.
            val configMsg = finalWarmup.clientConfigResults[db.cameraEntityId]
            val label = if (configMsg?.optBoolean("success", false) == true) {
                configMsg.optJSONObject("result")?.optNonBlankString("dataChannel")
            } else {
                dataChannel(context, db.cameraEntityId)
            }
            label?.let { dataChannels.put(db.cameraEntityId, it) }
        }
        editor.putString("ha_data_channels", dataChannels.toString())
        editor.apply()
        // The shared automation only accepts calls from subscribed users, so send the ID right away.
        if (newUser && !p.getString("ha_webhook_id", null).isNullOrBlank()) {
            runCatching { setupPushAutomation(context) }
                .onFailure { Log.w("DoorbellCompanion", "Push setup after discovery: ${it.message}") }
        }
        return doorbells
    }

    private data class WarmupResult(
        val doorbells: List<DoorbellInfo>,
        val actions: List<ActionInfo>,
        val config: JSONObject?,
        val isAdmin: Boolean,
        val userId: String?,
        val hasCallScript: Boolean,
        val capabilityResults: Map<String, JSONObject>,
        val clientConfigResults: Map<String, JSONObject>,
    )

    /** Returns null specifically on auth_invalid so caller can force-refresh and retry once. */
    private fun runWarmupSession(
        context: Context,
        baseUrl: String,
        token: String,
    ): WarmupResult? {
        val results = ConcurrentHashMap<Int, JSONObject>()
        val phase1Ids = listOf(1, 2, 3, 4, 5, 6)
        val phase2Started = AtomicBoolean(false)
        val expectedPhase2Ids = ConcurrentHashMap.newKeySet<Int>()
        val capIds = ConcurrentHashMap<String, Int>()
        val configIds = ConcurrentHashMap<String, Int>()
        val doorbellsRef = AtomicReference<List<DoorbellInfo>>(emptyList())
        val authRejected = AtomicBoolean(false)
        val errorRef = AtomicReference<String?>(null)
        val latch = CountDownLatch(1)

        val ws = httpClient.newWebSocket(Request.Builder().url(wsUrl(baseUrl)).build(), object : WebSocketListener() {
            override fun onMessage(webSocket: WebSocket, text: String) {
                try {
                    val msg = JSONObject(text)
                    when (msg.optString("type")) {
                        "auth_required" -> {
                            webSocket.send(JSONObject().put("type", "auth").put("access_token", token).toString())
                        }
                        "auth_invalid" -> {
                            authRejected.set(true)
                            latch.countDown()
                        }
                        "auth_ok" -> {
                            webSocket.send(JSONObject().put("id", 1).put("type", "config/device_registry/list").toString())
                            webSocket.send(JSONObject().put("id", 2).put("type", "config/entity_registry/list").toString())
                            webSocket.send(JSONObject().put("id", 3).put("type", "get_states").toString())
                            webSocket.send(JSONObject().put("id", 4).put("type", "get_config").toString())
                            webSocket.send(JSONObject().put("id", 5).put("type", "auth/current_user").toString())
                            // The call script's version is in its service description. Reading it runs nothing,
                            // and unlike the entity ID it can't be renamed away from the service phones call.
                            webSocket.send(JSONObject().put("id", 6).put("type", "get_services").toString())
                        }
                        "result" -> {
                            val id = msg.optInt("id")
                            results[id] = msg

                            if (phase1Ids.all { results.containsKey(it) } && phase2Started.compareAndSet(false, true)) {
                                val devices = results[1]?.optJSONArray("result") ?: JSONArray()
                                val entities = results[2]?.optJSONArray("result") ?: JSONArray()
                                val states = results[3]?.optJSONArray("result") ?: JSONArray()
                                val version = results[4]?.optJSONObject("result")?.optString("version")
                                val doorbells = parseDoorbells(devices, entities, states, version)
                                doorbellsRef.set(doorbells)

                                // Home Assistant requires strictly increasing message IDs on a WebSocket connection.
                                var nextId = phase1Ids.last() + 1
                                // camera/update_prefs needs an administrator; other users keep the household's setting.
                                val admin = results[5]?.optJSONObject("result")?.optBoolean("is_admin") == true
                                for (db in doorbells.takeIf { admin }.orEmpty()) {
                                    // Keep preload_stream=false so Protect flushes an immediate IDR keyframe on play
                                    webSocket.send(
                                        JSONObject()
                                            .put("id", nextId++)
                                            .put("type", "camera/update_prefs")
                                            .put("entity_id", db.cameraEntityId)
                                            .put("preload_stream", false)
                                            .toString()
                                    )
                                }
                                for (db in doorbells) {
                                    val capId = nextId++
                                    capIds[db.cameraEntityId] = capId
                                    expectedPhase2Ids.add(capId)
                                    webSocket.send(
                                        JSONObject().put("id", capId).put("type", "camera/capabilities")
                                            .put("entity_id", db.cameraEntityId).toString()
                                    )
                                    // Some cameras, such as Nest WebRTC models, need a data channel in the offer.
                                    val configId = nextId++
                                    configIds[db.cameraEntityId] = configId
                                    expectedPhase2Ids.add(configId)
                                    webSocket.send(
                                        JSONObject().put("id", configId).put("type", "camera/webrtc/get_client_config")
                                            .put("entity_id", db.cameraEntityId).toString()
                                    )
                                }
                                if (expectedPhase2Ids.isEmpty()) latch.countDown()
                            } else if (phase2Started.get() && expectedPhase2Ids.isNotEmpty() &&
                                expectedPhase2Ids.all { results.containsKey(it) }
                            ) {
                                latch.countDown()
                            }
                        }
                    }
                } catch (e: Exception) {
                    errorRef.set(e.message ?: context.getString(R.string.androidParseResponseFailed))
                    latch.countDown()
                }
            }

            override fun onClosing(webSocket: WebSocket, code: Int, reason: String) {
                if (!phase2Started.get()) errorRef.compareAndSet(null, context.getString(R.string.androidConnectionClosed))
                latch.countDown()
            }

            override fun onClosed(webSocket: WebSocket, code: Int, reason: String) {
                if (!phase2Started.get()) errorRef.compareAndSet(null, context.getString(R.string.androidConnectionClosed))
                latch.countDown()
            }

            override fun onFailure(webSocket: WebSocket, t: Throwable, response: Response?) {
                errorRef.set(t.userMessage(context, R.string.androidWebSocketFailed))
                latch.countDown()
            }
        })

        val completed = latch.await(15, TimeUnit.SECONDS)
        if (completed) ws.close(1000, null) else ws.cancel()
        if (authRejected.get()) return null
        errorRef.get()?.let { error(it) }
        if (!completed && !phase2Started.get()) error(context.getString(R.string.androidConnectionTimedOut))
        return WarmupResult(
            doorbells = doorbellsRef.get(),
            actions = parseActions(results[3]?.optJSONArray("result") ?: JSONArray()),
            config = results[4]?.optJSONObject("result"),
            isAdmin = results[5]?.optJSONObject("result")?.optBoolean("is_admin") == true,
            userId = results[5]?.optJSONObject("result")?.optString("id")?.takeIf { it.isNotBlank() },
            hasCallScript = CallScript.compatible(callScriptVersion(results[6]?.optJSONObject("result"))),
            capabilityResults = capIds.mapNotNull { (entityId, id) -> results[id]?.let { entityId to it } }.toMap(),
            clientConfigResults = configIds.mapNotNull { (entityId, id) -> results[id]?.let { entityId to it } }.toMap(),
        )
    }

    private fun parseDoorbells(
        devices: JSONArray, entities: JSONArray, states: JSONArray, version: String?,
    ): List<DoorbellInfo> {
        val deviceNames = mutableMapOf<String, String>()
        for (i in 0 until devices.length()) {
            val d = devices.optJSONObject(i) ?: continue
            val id = d.optNonBlankString("id") ?: continue
            val name = d.optNonBlankString("name_by_user") ?: d.optNonBlankString("name")
            if (name != null) deviceNames[id] = name
        }

        val friendlyNames = mutableMapOf<String, String>()
        val doorbellStates = mutableSetOf<String>()
        val ringEvents = mutableSetOf<String>()
        for (i in 0 until states.length()) {
            val s = states.optJSONObject(i) ?: continue
            val eid = s.optNonBlankString("entity_id") ?: continue
            val attributes = s.optJSONObject("attributes")
            val fn = attributes?.optNonBlankString("friendly_name")
            if (fn != null) friendlyNames[eid] = fn
            if (attributes?.optNonBlankString("device_class") == "doorbell") doorbellStates.add(eid)
            val eventTypes = attributes?.optJSONArray("event_types") ?: continue
            if ((0 until eventTypes.length()).any { eventTypes.optString(it) == "ring" }) ringEvents.add(eid)
        }

        // The event.received trigger became available without opting in to Labs in 2026.7.
        val versionParts = version.orEmpty().split('.')
        val year = versionParts.first().toIntOrNull() ?: 0
        val month = versionParts.getOrNull(1)?.toIntOrNull() ?: 0
        val supportsEventTrigger = year > 2026 || (year == 2026 && month >= 7)

        val camerasByDevice = mutableMapOf<String, MutableList<JSONObject>>()
        val ringsByDevice = mutableMapOf<String, MutableList<String>>()
        val standaloneCameras = mutableListOf<JSONObject>()

        for (i in 0 until entities.length()) {
            val e = entities.optJSONObject(i) ?: continue
            if (!e.isNull("disabled_by")) continue
            val entityId = e.optString("entity_id")
            val deviceId = e.optString("device_id")
            val translationKey = e.optString("translation_key")
            val origClass = e.optString("original_device_class")
            // Reolink only creates its Visitor sensor for doorbell channels, and it has no device class.
            val reolinkVisitor = entityId.startsWith("binary_sensor.") &&
                e.optString("platform") == "reolink" && translationKey == "visitor"

            if (entityId.startsWith("camera.")) {
                if (deviceId.isNotBlank() && deviceId != "null") {
                    camerasByDevice.getOrPut(deviceId) { mutableListOf() }.add(e)
                } else {
                    standaloneCameras.add(e)
                }
            } else if ((entityId.startsWith("binary_sensor.") || entityId.startsWith("event.")) &&
                (entityId in doorbellStates || reolinkVisitor || translationKey == "doorbell" || origClass == "doorbell" ||
                    e.optString("device_class") == "doorbell" || entityId.endsWith("_doorbell"))
            ) {
                if (deviceId.isNotBlank() && deviceId != "null") {
                    ringsByDevice.getOrPut(deviceId) { mutableListOf() }.add(entityId)
                    if (entityId.startsWith("event.") && e.optString("platform") == "unifiprotect") {
                        ringEvents.add(entityId)
                    }
                }
            }
        }

        val doorbells = mutableListOf<DoorbellInfo>()
        for ((deviceId, ringIds) in ringsByDevice) {
            val cams = camerasByDevice[deviceId] ?: continue
            val chosen = cams.minBy {
                val uid = it.optString("unique_id")
                val eid = it.optString("entity_id")
                when {
                    uid.endsWith("_1") || eid.contains("medium") -> 0
                    uid.endsWith("_0") -> 1
                    eid.contains("package") || uid.endsWith("_3") -> 3
                    else -> 2
                }
            }
            val camId = chosen.optString("entity_id")
            val events = ringIds.filter { it.startsWith("event.") }
            val preferredRings = events.ifEmpty { ringIds }
            val nativeEvents = if (supportsEventTrigger) events.filter { it in ringEvents }.toSet() else emptySet()
            val name = deviceNames[deviceId] ?: friendlyNames[camId] ?: camId
            doorbells.add(DoorbellInfo(camId, name, preferredRings, nativeEvents))
        }

        if (doorbells.isEmpty()) {
            for (c in camerasByDevice.values.flatten() + standaloneCameras) {
                val camId = c.optString("entity_id")
                val devId = c.optString("device_id")
                val name = deviceNames[devId] ?: friendlyNames[camId] ?: camId
                doorbells.add(DoorbellInfo(camId, name, emptyList()))
            }
        }

        return doorbells.sortedBy { it.name.lowercase() }
    }

    private val actionDomains = setOf("lock", "cover", "light", "switch", "button", "input_button", "script", "automation")

    /** Key under which actions shown for every doorbell are stored. */
    const val GLOBAL_ACTIONS = "*"

    private fun parseActions(states: JSONArray): List<ActionInfo> {
        val actions = mutableListOf<ActionInfo>()
        for (i in 0 until states.length()) {
            val s = states.optJSONObject(i) ?: continue
            val entityId = s.optNonBlankString("entity_id") ?: continue
            if (entityId.substringBefore('.') !in actionDomains) continue
            val attributes = s.optJSONObject("attributes")
            val name = attributes?.optNonBlankString("friendly_name") ?: entityId
            // LockEntityFeature.OPEN is bit 0: those locks expose the lock.open service.
            val supportsOpen = (attributes?.optInt("supported_features", 0) ?: 0) and 1 != 0
            actions.add(ActionInfo(entityId, name, supportsOpen, attributes?.optNonBlankString("icon")))
        }
        return actions.sortedBy { it.name.lowercase() }
    }

    fun getAvailableActions(context: Context): List<ActionInfo> {
        val raw = prefs(context).getString("ha_actions_available", null) ?: return emptyList()
        return try {
            val arr = JSONArray(raw)
            (0 until arr.length()).mapNotNull { i ->
                val o = arr.optJSONObject(i) ?: return@mapNotNull null
                val id = o.optNonBlankString("entity_id") ?: return@mapNotNull null
                ActionInfo(id, o.optString("name", id), o.optBoolean("supports_open", false), o.optNonBlankString("icon"))
            }
        } catch (_: Exception) {
            emptyList()
        }
    }

    private fun actionMap(context: Context): JSONObject = try {
        JSONObject(prefs(context).getString("ha_actions", null) ?: "{}")
    } catch (_: Exception) {
        JSONObject()
    }

    /** Entity IDs chosen for one scope: a camera entity ID, or [GLOBAL_ACTIONS]. */
    fun getActionIds(context: Context, scope: String): List<String> {
        val arr = actionMap(context).optJSONArray(scope) ?: return emptyList()
        return (0 until arr.length()).map { arr.optString(it) }.filter { it.isNotBlank() }
    }

    private fun iconMap(context: Context): JSONObject = try {
        JSONObject(prefs(context).getString("ha_action_icons", null) ?: "{}")
    } catch (_: Exception) {
        JSONObject()
    }

    /** The icon key the user picked for this entity, or null for the default of its type. */
    fun getActionIcon(context: Context, entityId: String): String? =
        iconMap(context).optNonBlankString(entityId)?.takeIf { it != "null" }

    /** Every saved icon choice, including for entities Home Assistant no longer reports. */
    fun getActionIcons(context: Context): Map<String, String> {
        val map = iconMap(context)
        return map.keys().asSequence()
            .mapNotNull { id -> map.optNonBlankString(id)?.takeIf { it != "null" }?.let { id to it } }
            .toMap()
    }

    /** Every entity allowed to run from the lock screen, including ones Home Assistant no longer reports. */
    fun getLockScreenEntityIds(context: Context): Set<String> =
        prefs(context).getStringSet("ha_action_lock_screen", emptySet())?.toSet() ?: emptySet()

    /** Whether this action may run from the lock screen. Off by default: the phone must be unlocked first. */
    fun allowsLockScreen(context: Context, entityId: String): Boolean =
        entityId in (prefs(context).getStringSet("ha_action_lock_screen", emptySet()) ?: emptySet())

    /** Saves the user's icon and lock-screen choice for one action. A null icon restores the default. */
    fun setActionOptions(context: Context, entityId: String, icon: String?, lockScreen: Boolean) {
        val map = iconMap(context)
        if (icon.isNullOrBlank()) map.remove(entityId) else map.put(entityId, icon)
        val allowed = HashSet(prefs(context).getStringSet("ha_action_lock_screen", emptySet()) ?: emptySet())
        if (lockScreen) allowed.add(entityId) else allowed.remove(entityId)
        prefs(context).edit()
            .putString("ha_action_icons", map.toString())
            .putStringSet("ha_action_lock_screen", allowed)
            .apply()
    }

    fun setActionIds(context: Context, scope: String, entityIds: List<String>) {
        val map = actionMap(context)
        if (entityIds.isEmpty()) map.remove(scope) else map.put(scope, JSONArray(entityIds))
        prefs(context).edit().putString("ha_actions", map.toString()).apply()
    }

    /** Actions for a call: the ones for every doorbell first, then this doorbell's own. */
    fun actionsForCamera(context: Context, cameraEntityId: String): List<ActionInfo> {
        val available = getAvailableActions(context).associateBy { it.entityId }
        val ids = (getActionIds(context, GLOBAL_ACTIONS) + getActionIds(context, cameraEntityId)).distinct()
        return ids.mapNotNull { available[it] }
    }

    /** The Home Assistant service that triggers this entity with a single tap. */
    fun serviceFor(action: ActionInfo): Pair<String, String> = when (action.domain) {
        "lock" -> "lock" to (if (action.supportsOpen) "open" else "unlock")
        "cover" -> "cover" to "open_cover"
        "light", "switch", "automation" -> action.domain to "toggle"
        "button", "input_button" -> action.domain to "press"
        else -> "script" to "turn_on"
    }

    fun callConnection(context: Context): Pair<String, String> {
        check(!isPendingDisconnect(context))
        val token = getAccessToken(context) ?: error(context.getString(R.string.androidNotAuthenticated))
        val urls = endpoints(context)
        val endpoint = urls.singleOrNull() ?: firstReachableEndpoint(urls, token)
            ?: error(context.getString(R.string.nativeReachFailed))
        return endpoint to token
    }

    fun postCallEvent(context: Context, data: JSONObject) {
        val (endpoint, token) = callConnection(context)
        val request = haRequest(endpoint, token, "/api/events/doorbell_companion_call")
            .post(data.toString().toRequestBody(jsonMedia)).build()
        cleanupCall(request).use { check(it.isSuccessful) }
    }

    internal fun runAction(context: Context, entityId: String, source: ActionSource) {
        val action = getAvailableActions(context).firstOrNull { it.entityId == entityId }
            ?: error(context.getString(R.string.androidActionUnavailable))
        val (domain, service) = serviceFor(action)
        val candidates = endpoints(context)
        if (candidates.isEmpty()) error(context.getString(R.string.androidNotConfigured))
        val token = getAccessToken(context) ?: error(context.getString(R.string.androidNotAuthenticated))
        val endpoint = candidates.singleOrNull() ?: firstReachableEndpoint(candidates, token)
            ?: error(context.getString(R.string.nativeReachFailed))
        val request = haRequest(endpoint, token, "/api/services/$domain/$service")
            .post(JSONObject(source.serviceData(action)).toString().toRequestBody(jsonMedia))
            .build()
        httpClient.newCall(request).execute().use { resp ->
            Log.i("DoorbellCompanion", "Action $domain.$service -> HTTP ${resp.code}")
            if (!resp.isSuccessful) error(context.getString(R.string.androidActionRefused, resp.code.toString()))
        }
    }

    fun getSavedDoorbells(context: Context): List<DoorbellInfo> {
        val raw = prefs(context).getString("ha_doorbells", null) ?: return emptyList()
        return try {
            val arr = JSONArray(raw)
            (0 until arr.length()).mapNotNull { i ->
                val o = arr.optJSONObject(i) ?: return@mapNotNull null
                val rings = o.optJSONArray("ring_entity_ids") ?: JSONArray()
                val nativeEvents = o.optJSONArray("native_ring_events") ?: JSONArray()
                DoorbellInfo(
                    cameraEntityId = o.optString("camera_entity_id"),
                    name = o.optString("name", context.getString(R.string.nativeDoorbell)),
                    ringEntityIds = (0 until rings.length()).map { rings.getString(it) },
                    nativeRingEvents = (0 until nativeEvents.length()).map { nativeEvents.getString(it) }.toSet(),
                )
            }
        } catch (_: Exception) {
            emptyList()
        }
    }

    fun supportsTwoWayAudio(context: Context, cameraEntityId: String): Boolean =
        cameraEntityId in (prefs(context).getStringSet("ha_two_way_cameras", emptySet()) ?: emptySet())

    fun twoWayCapability(message: JSONObject?): Boolean? =
        message?.takeIf { it.opt("success") == true }?.optJSONObject("result")?.opt("two_way_audio") as? Boolean

    fun saveTwoWayAudio(context: Context, cameraEntityId: String, supported: Boolean) {
        val p = prefs(context)
        val cameras = p.getStringSet("ha_two_way_cameras", null).orEmpty()
        if ((cameraEntityId in cameras) == supported) return
        val updated = if (supported) cameras + cameraEntityId else cameras - cameraEntityId
        p.edit().putStringSet("ha_two_way_cameras", updated).apply()
    }

    /** Data channel label Home Assistant asks for in this camera's WebRTC offer (Nest WebRTC cameras need one). */
    fun dataChannel(context: Context, cameraEntityId: String): String? = try {
        JSONObject(prefs(context).getString("ha_data_channels", null) ?: "{}")
            .optNonBlankString(cameraEntityId)?.takeIf { it != "null" }
    } catch (_: Exception) {
        null
    }

    fun saveDataChannel(context: Context, cameraEntityId: String, label: String?) {
        val p = prefs(context)
        val channels = try {
            JSONObject(p.getString("ha_data_channels", null) ?: "{}")
        } catch (_: Exception) {
            JSONObject()
        }
        val clean = label?.takeIf { it.isNotBlank() && it != "null" }
        if (clean == null) channels.remove(cameraEntityId) else channels.put(cameraEntityId, clean)
        p.edit().putString("ha_data_channels", channels.toString()).apply()
    }

    fun hasAnyTwoWayAudio(context: Context): Boolean =
        !(prefs(context).getStringSet("ha_two_way_cameras", emptySet()).isNullOrEmpty())

    /** Returns camera entity IDs explicitly unchecked by the user (empty by default = all selected). */
    fun getDisabledCameraIds(context: Context): Set<String> =
        prefs(context).getStringSet("ha_disabled_cameras", emptySet())?.toSet() ?: emptySet()

    fun setDoorbellEnabled(context: Context, cameraEntityId: String, enabled: Boolean) {
        val updated = HashSet(getDisabledCameraIds(context))
        if (enabled) updated.remove(cameraEntityId) else updated.add(cameraEntityId)
        prefs(context).edit().putStringSet("ha_disabled_cameras", updated).apply()
    }

    fun getEnabledDoorbells(context: Context): List<DoorbellInfo> {
        val disabled = getDisabledCameraIds(context)
        return getSavedDoorbells(context).filter { it.cameraEntityId !in disabled }
    }

    /** Picks the explicit push camera if provided, else the first selected doorbell (falling back to the first camera). */
    fun resolveCameraForPush(context: Context, data: Map<String, String>): Pair<String?, String> {
        val directEntity = data["camera_entity_id"]?.takeIf { it.isNotBlank() }
        val directName = data["doorbell_name"]?.takeIf { it.isNotBlank() }
        if (directEntity != null && directName != null) {
            return directEntity to directName
        }

        val allDoorbells = getSavedDoorbells(context)
        if (directEntity != null) {
            val name = allDoorbells.firstOrNull { it.cameraEntityId == directEntity }?.name
                ?: context.getString(R.string.nativeDoorbell)
            return directEntity to name
        }

        val first = getEnabledDoorbells(context).firstOrNull() ?: allDoorbells.firstOrNull()
        return first?.cameraEntityId to (directName ?: first?.name ?: context.getString(R.string.nativeDoorbell))
    }

    private fun subscriptionFingerprint(context: Context): String {
        val routes = sortedMapOf<String, String>()
        for (db in getEnabledDoorbells(context)) {
            for (ringEntity in db.ringEntityIds) {
                routes[ringEntity] = "${db.cameraEntityId}|${db.name}"
            }
        }
        // v3 adds the call script and the user ID. Bumping it makes existing admins run setup once.
        val user = prefs(context).getString(USER_ID, null).orEmpty()
        return "shared-calls-v3:$user:" + routes.entries.joinToString(";") { "${it.key}=${it.value}" }
    }

    fun setupPushAutomation(context: Context, refreshTriggers: Boolean = false): String = synchronized(pushLock) {
        val p = prefs(context)
        check(!p.contains(PENDING_REVOCATION)) { context.getString(R.string.nativeFinishSignOut) }
        val candidates = endpoints(context)
        if (candidates.isEmpty()) error(context.getString(R.string.androidNotConfigured))
        val fcmToken = p.getString("fcm_token", null)?.takeIf { it.isNotBlank() }
            ?: error(context.getString(R.string.androidTokenNotReady))
        val pushUrl = PUSH_RELAY_URL
        val notifyService = "notify.${deviceSlug(context)}"
        val fingerprint = subscriptionFingerprint(context)
        var webhookId = p.getString("ha_webhook_id", null)

        if (!refreshTriggers &&
            !webhookId.isNullOrBlank() &&
            !p.getString("ha_instance_id", null).isNullOrBlank() &&
            p.getString("ha_push_url", null) == pushUrl &&
            p.getString("ha_registered_push_token", null) == fcmToken &&
            p.getString("ha_notify_service", null) == notifyService &&
            p.getString(SYNCED_SUBSCRIPTION, null) == fingerprint
        ) {
            return@synchronized notifyService
        }

        val token = getAccessToken(context) ?: error(context.getString(R.string.androidNotSignedIn))
        val endpoint = firstReachableEndpoint(candidates, token)
            ?: error(context.getString(R.string.nativeReachFailed))

        val needsTokenUpdate = p.getString("ha_registered_push_token", null) != fcmToken ||
            p.getString("ha_push_url", null) != pushUrl
        if (!webhookId.isNullOrBlank() && (needsTokenUpdate || refreshTriggers)) {
            when (updateRegistration(context, endpoint, webhookId, pushUrl, fcmToken)) {
                RegistrationUpdateResult.UPDATED -> Unit
                RegistrationUpdateResult.NOT_FOUND -> webhookId = null
                RegistrationUpdateResult.FAILED -> error(context.getString(R.string.androidUpdateRegistrationFailed))
            }
        }

        if (webhookId.isNullOrBlank()) {
            val regBody = JSONObject()
                .put("device_id", registrationDeviceId(context))
                .put("app_id", context.packageName)
                .put("app_name", "Doorbell Companion")
                .put("app_version", appVersion(context))
                .put("device_name", deviceName(context))
                .put("manufacturer", Build.MANUFACTURER)
                .put("model", Build.MODEL)
                .put("os_name", "Android")
                .put("os_version", Build.VERSION.RELEASE)
                .put("supports_encryption", false)
                .put("app_data", JSONObject().put("push_url", pushUrl).put("push_token", fcmToken))

            val req = haRequest(endpoint, token, "/api/mobile_app/registrations")
                .post(regBody.toString().toRequestBody(jsonMedia))
                .build()
            httpClient.newCall(req).execute().use { resp ->
                if (!resp.isSuccessful) {
                    error(context.getString(R.string.androidMobileAppRegistrationFailed, resp.code.toString()))
                }
                val body = JSONObject(resp.body?.string() ?: "{}")
                webhookId = body.optNonBlankString("webhook_id")
                    ?: error(context.getString(R.string.androidMissingWebhookId))
            }
            p.edit().putString("ha_webhook_id", webhookId).remove("ha_notify_service").apply()
            Thread.sleep(500)
        }
        if (refreshTriggers || p.getString("ha_instance_id", null).isNullOrBlank()) {
            webhookId?.let { saveInstanceId(context, endpoint, it) }
        }

        // The shared automation is household setup and needs an administrator. Everyone else only
        // registers this phone, so an admin's first sign-in sets up calls for the whole household.
        // Installs from before this check have no stored role: they keep the old behaviour.
        val householdReady = if (p.getBoolean(IS_ADMIN, true)) {
            syncSharedAutomation(context, endpoint, token, refreshTriggers)
            syncCallScript(context, endpoint, token)
            true
        } else {
            // Standard users call the script, so it must carry the compatible marker too.
            sharedAutomationEnabled(context, endpoint, token) && checkCallScript(context, endpoint, token)
        }
        val userId = p.getString(USER_ID, null)
        val routes = JSONObject()
        for (db in getEnabledDoorbells(context)) {
            for (ringEntity in db.ringEntityIds) {
                routes.put(
                    ringEntity,
                    JSONObject()
                        .put("camera_entity_id", db.cameraEntityId)
                        .put("doorbell_name", db.name)
                )
            }
        }
        // The shared automation only accepts call requests from the users of subscribed phones.
        val subscription = JSONObject().put("service", notifyService).put("doorbells", routes)
            .apply { userId?.let { put("user_id", it) } }
        val sensor = JSONObject()
            .put("type", "sensor")
            .put("unique_id", "doorbell_companion_subscription")
            .put("name", "Doorbell subscription")
            .put("entity_category", "diagnostic")
            .put("state", routes.length())
            .put("attributes", JSONObject().put("doorbell_companion_subscription", subscription))
        val command = JSONObject().put("type", "register_sensor").put("data", sensor)
        val request = Request.Builder().url("$endpoint/api/webhook/$webhookId")
            .post(command.toString().toRequestBody(jsonMedia)).build()
        httpClient.newCall(request).execute().use { response ->
            val result = runCatching { JSONObject(response.body?.string().orEmpty()) }.getOrNull()
            check(response.isSuccessful && result?.optBoolean("success") == true) {
                context.getString(R.string.nativeSaveSubscriptionsFailed)
            }
        }
        p.edit()
            .putString("ha_push_url", pushUrl)
            .putString("ha_registered_push_token", fcmToken)
            .putString("ha_notify_service", notifyService)
            // Without the shared automation or the user ID, sync again next time instead of caching success.
            // Discovery runs it as soon as it learns the user ID.
            .apply {
                if (householdReady && userId != null) putString(SYNCED_SUBSCRIPTION, fingerprint) else remove(SYNCED_SUBSCRIPTION)
            }
            .apply()
        // The phone is registered either way, so calls start as soon as an administrator signs in.
        check(householdReady) { context.getString(R.string.nativeNeedsHouseholdSetup) }
        notifyService
    }

    /**
     * Whether an administrator has installed the shared automation and it is on. Automation
     * entities expose their config ID as the `id` attribute, which any user can read.
     */
    private fun sharedAutomationEnabled(context: Context, endpoint: String, token: String): Boolean {
        val asset = FlutterInjector.instance().flutterLoader().getLookupKeyForAsset("assets/doorbell_automation.json")
        val id = context.assets.open(asset).bufferedReader().use { JSONObject(it.readText()) }.getString("id")
        val states = httpClient.newCall(haRequest(endpoint, token, "/api/states").get().build()).execute().use { resp ->
            if (!resp.isSuccessful) error(context.getString(R.string.androidReadStatesFailed, resp.code.toString()))
            JSONArray(resp.body?.string().orEmpty())
        }
        return (0 until states.length()).mapNotNull { states.optJSONObject(it) }.any { state ->
            state.optString("entity_id").startsWith("automation.") &&
                state.optJSONObject("attributes")?.optString("id") == id &&
                state.optString("state") == "on"
        }
    }

    /** Stores the instance ID that local plain-HTTP addresses must confirm before they get credentials. */
    private fun saveInstanceId(context: Context, endpoint: String, webhookId: String): Boolean {
        val request = Request.Builder().url("$endpoint/api/webhook/$webhookId")
            .post(JSONObject().put("type", "get_config").toString().toRequestBody(jsonMedia))
            .build()
        return try {
            httpClient.newCall(request).execute().use { response ->
                val instanceId = runCatching {
                    JSONObject(response.body?.string().orEmpty()).optNonBlankString("instance_id")
                }.getOrNull()
                (response.isSuccessful && instanceId != null).also { saved ->
                    if (saved) {
                        prefs(context).edit().putString("ha_instance_id", instanceId).apply()
                        endpoints(context)
                        LocalHomeAssistant.precheck(unverifiedHttpOrigins.values.toList())
                    }
                }
            }
        } catch (e: Exception) {
            Log.w("DoorbellCompanion", "Could not read the Home Assistant instance ID: ${e.message}")
            false
        }
    }

    private fun syncSharedAutomation(context: Context, baseUrl: String, token: String, refreshTriggers: Boolean) {
        val asset = FlutterInjector.instance().flutterLoader().getLookupKeyForAsset("assets/doorbell_automation.json")
        val config = context.assets.open(asset).bufferedReader().use { JSONObject(it.readText()) }
        val path = "/api/config/automation/config/${config.getString("id")}"
        val existing = httpClient.newCall(haRequest(baseUrl, token, path).get().build()).execute().use { resp ->
            val data = resp.body?.string().orEmpty()
            when {
                resp.isSuccessful -> JSONObject(data)
                resp.code == 404 || (resp.code == 400 &&
                    runCatching { JSONObject(data).optNonBlankString("message") }.getOrNull() == "Resource not found") -> null
                else -> error(context.getString(R.string.androidReadAutomationFailed, resp.code.toString()))
            }
        }
        // Preserve the household's triggers when upgrading the automation from cached settings.
        if (!refreshTriggers && existing != null) {
            if (jsonEquals(config.opt("actions"), existing.opt("actions"))) return
            config.put("triggers", existing.getJSONArray("triggers"))
            saveAutomation(context, baseUrl, token, path, config)
            return
        }
        val triggers = config.getJSONArray("triggers")
        val ringTriggers = sortedMapOf<String, JSONObject>()
        for (db in getSavedDoorbells(context)) {
            for (ringEntity in db.ringEntityIds) {
                val trig = JSONObject().put("id", ringEntity)
                if (ringEntity in db.nativeRingEvents) {
                    trig.put("trigger", "event.received")
                    trig.put("target", JSONObject().put("entity_id", ringEntity))
                    trig.put("options", JSONObject().put("event_type", JSONArray().put("ring")))
                } else {
                    trig.put("trigger", "state").put("entity_id", ringEntity)
                    if (ringEntity.startsWith("binary_sensor.")) {
                        trig.put("to", "on")
                    } else {
                        trig.put("not_from", JSONArray().put("unknown").put("unavailable"))
                        trig.put("not_to", JSONArray().put("unknown").put("unavailable"))
                    }
                }
                ringTriggers[ringEntity] = trig
            }
        }
        if (ringTriggers.isEmpty() && existing != null) return
        ringTriggers.values.forEach { triggers.put(it) }
        if (existing != null && config.keys().asSequence().all {
                it == "id" || jsonEquals(config.opt(it), existing.opt(it))
            }
        ) return
        saveAutomation(context, baseUrl, token, path, config)
    }

    /**
     * Installs or updates the script that lets any signed-in user check, answer, join, leave and
     * decline calls (the general event APIs need an administrator). Older phones keep firing the
     * automation's events directly, so both can share a call.
     */
    private fun syncCallScript(context: Context, baseUrl: String, token: String) {
        val asset = FlutterInjector.instance().flutterLoader().getLookupKeyForAsset("assets/doorbell_call_script.json")
        val config = context.assets.open(asset).bufferedReader().use { JSONObject(it.readText()) }
        config.remove("id")
        val path = "/api/config/script/config/$CALL_SCRIPT_ID"
        val existing = httpClient.newCall(haRequest(baseUrl, token, path).get().build()).execute().use { resp ->
            val data = resp.body?.string().orEmpty()
            val json = runCatching { JSONObject(data) }.getOrNull()
            when {
                resp.isSuccessful -> json ?: error(context.getString(R.string.androidReadScriptFailed))
                // The config API answers 400 "Resource not found" for a script that isn't there.
                resp.code == 404 || (resp.code == 400 && json?.optString("message") == "Resource not found") -> null
                else -> error(context.getString(R.string.androidReadScriptHttpError, resp.code.toString()))
            }
        }
        // Test builds of version 2 kept the marker in the script variables.
        val marker = CallScript.version(existing?.optString("description"))
            ?: (existing?.optJSONObject("variables")?.opt(CallScript.MARKER) as? Number)?.toInt()
        when (CallScript.install(marker, existing != null)) {
            CallScript.Install.LEAVE_ALONE -> {
                // Someone else's script uses this ID: don't overwrite it. Calls fall back to events for admins.
                Log.w("DoorbellCompanion", "Leaving an unrelated script.$CALL_SCRIPT_ID untouched")
                prefs(context).edit().putBoolean(CALL_SCRIPT, false).apply()
                return
            }
            CallScript.Install.KEEP_OURS -> Unit
            CallScript.Install.WRITE -> {
                val request = haRequest(baseUrl, token, path).post(config.toString().toRequestBody(jsonMedia)).build()
                httpClient.newCall(request).execute().use { resp ->
                    if (!resp.isSuccessful) error(context.getString(R.string.androidSaveScriptFailed, resp.code.toString()))
                }
            }
        }
        prefs(context).edit().putBoolean(CALL_SCRIPT, true).apply()
    }

    fun hasCallScript(context: Context): Boolean = prefs(context).getBoolean(CALL_SCRIPT, false)

    fun forgetCallScript(context: Context) {
        prefs(context).edit().putBoolean(CALL_SCRIPT, false).apply()
    }

    /** The marker version in the call script's description, from a `get_services` result. */
    private fun callScriptVersion(services: JSONObject?): Int? =
        CallScript.version(services?.optJSONObject("script")?.optJSONObject(CALL_SCRIPT_ID)?.optString("description"))

    /**
     * Reads the call script's marker from its service description, which any user can do without
     * running the script, and saves whether it is compatible.
     */
    fun checkCallScript(context: Context, endpoint: String, token: String): Boolean {
        val domains = httpClient.newCall(haRequest(endpoint, token, "/api/services").get().build()).execute().use { resp ->
            if (!resp.isSuccessful) error(context.getString(R.string.androidReadServicesFailed, resp.code.toString()))
            JSONArray(resp.body?.string().orEmpty())
        }
        val script = (0 until domains.length()).mapNotNull { domains.optJSONObject(it) }
            .firstOrNull { it.optString("domain") == "script" }
        val ready = CallScript.compatible(callScriptVersion(script?.let { JSONObject().put("script", it.optJSONObject("services")) }))
        prefs(context).edit().putBoolean(CALL_SCRIPT, ready).apply()
        return ready
    }

    /** Installs from before the role was stored were signed in as administrators. */
    fun isAdmin(context: Context): Boolean = prefs(context).getBoolean(IS_ADMIN, true)

    /** Runs one call signalling request without waiting for the call's state (used to decline). */
    fun callScript(context: Context, data: JSONObject) {
        val (endpoint, token) = callConnection(context)
        val request = haRequest(endpoint, token, "/api/services/script/$CALL_SCRIPT_ID")
            .post(data.toString().toRequestBody(jsonMedia)).build()
        cleanupCall(request).use { check(it.isSuccessful) }
    }

    private fun saveAutomation(context: Context, baseUrl: String, token: String, path: String, config: JSONObject) {
        val request = haRequest(baseUrl, token, path).post(config.toString().toRequestBody(jsonMedia)).build()
        httpClient.newCall(request).execute().use { resp ->
            if (!resp.isSuccessful) error(context.getString(R.string.androidSaveAutomationFailed, resp.code.toString()))
        }
    }

    private fun jsonEquals(a: Any?, b: Any?): Boolean = when {
        a === b -> true
        a is JSONObject && b is JSONObject ->
            a.length() == b.length() && a.keys().asSequence().all { key -> b.has(key) && jsonEquals(a.opt(key), b.opt(key)) }
        a is JSONArray && b is JSONArray ->
            a.length() == b.length() && (0 until a.length()).all { i -> jsonEquals(a.opt(i), b.opt(i)) }
        else -> a == b
    }

    fun doorbellPreview(context: Context, camera: String): ByteArray? {
        if (isPendingDisconnect(context) || camera in getDisabledCameraIds(context) ||
            getSavedDoorbells(context).none { it.cameraEntityId == camera }
        ) return null
        val token = getAccessToken(context) ?: return null
        val urls = endpoints(context)
        val endpoint = urls.singleOrNull() ?: firstReachableEndpoint(urls, token) ?: return null
        val request = haRequest(endpoint, token, "/api/camera_proxy/$camera").build()
        return httpClient.newCall(request).execute().use { response ->
            if (response.isSuccessful) response.body?.bytes() else null
        }
    }

    fun sendTestPushViaHa(context: Context, camera: String? = null) {
        val candidates = endpoints(context)
        if (candidates.isEmpty()) error(context.getString(R.string.androidNotConfigured))
        val token = getAccessToken(context) ?: error(context.getString(R.string.androidNotAuthenticated))
        val endpoint = firstReachableEndpoint(candidates, token) ?: error(context.getString(R.string.nativeReachFailed))
        val notifyService = prefs(context).getString("ha_notify_service", null)?.takeIf { it.isNotBlank() }
            ?: setupPushAutomation(context)
        val serviceSlug = notifyService.removePrefix("notify.")
        val (camId, name) = resolveCameraForPush(context, mapOf("camera_entity_id" to camera.orEmpty()))
        val payload = JSONObject()
            .put("title", name)
            .put("message", "Someone is at the door")
            .put(
                "data",
                JSONObject()
                    .put("type", "doorbell_ring")
                    .put("camera_entity_id", camId ?: "")
                    .put("doorbell_name", name)
                    .put("event_ms", System.currentTimeMillis().toString())
            )
        val req = haRequest(endpoint, token, "/api/services/notify/$serviceSlug")
            .post(payload.toString().toRequestBody(jsonMedia))
            .build()
        httpClient.newCall(req).execute().use { resp ->
            Log.i("DoorbellCompanion", "Test push via $notifyService -> HTTP ${resp.code}")
            if (!resp.isSuccessful) error(context.getString(R.string.androidNotifyFailed, resp.code.toString()))
        }
    }

    private fun haRequest(baseUrl: String, token: String, path: String): Request.Builder =
        Request.Builder().url("$baseUrl$path").header("Authorization", "Bearer $token")

    /** Returns false when only an administrator may delete the entry. */
    private fun deleteRegistration(context: Context, endpoint: String, token: String, entryId: String): Boolean {
        val path = "/api/config/config_entries/entry/$entryId"
        return try {
            cleanupCall(haRequest(endpoint, token, path).delete().build()).use { response ->
                when {
                    response.isSuccessful || response.code == 404 -> true
                    response.code == 401 || response.code == 403 -> false
                    else -> error(context.getString(R.string.androidDeleteRegistrationHttpError, response.code.toString()))
                }
            }
        } catch (_: IOException) {
            error(context.getString(R.string.androidDeleteRegistrationFailed))
        }
    }

    private enum class RegistrationUpdateResult { UPDATED, NOT_FOUND, FAILED }

    private fun updateRegistration(
        context: Context,
        baseUrl: String,
        webhookId: String,
        pushUrl: String,
        fcmToken: String,
    ): RegistrationUpdateResult {
        val payload = JSONObject().put("type", "update_registration").put(
            "data",
            JSONObject()
                .put("app_version", appVersion(context))
                .put("device_name", deviceName(context))
                .put("manufacturer", Build.MANUFACTURER)
                .put("model", Build.MODEL)
                .put("os_version", Build.VERSION.RELEASE)
                .put("app_data", JSONObject().put("push_url", pushUrl).put("push_token", fcmToken)),
        )
        val req = Request.Builder()
            .url("$baseUrl/api/webhook/$webhookId")
            .post(payload.toString().toRequestBody(jsonMedia))
            .build()
        return httpClient.newCall(req).execute().use { resp ->
            val body = try { resp.body?.string().orEmpty() } catch (_: Exception) { "" }
            val result = when {
                resp.code == 404 || resp.code == 410 -> RegistrationUpdateResult.NOT_FOUND
                resp.isSuccessful && body.trim().startsWith("{") -> RegistrationUpdateResult.UPDATED
                else -> RegistrationUpdateResult.FAILED
            }
            Log.i("DoorbellCompanion", "updateRegistration -> HTTP ${resp.code} len=${body.length} result=$result")
            result
        }
    }

    private fun appVersion(context: Context): String = try {
        val info = if (Build.VERSION.SDK_INT >= 33) {
            context.packageManager.getPackageInfo(context.packageName, PackageManager.PackageInfoFlags.of(0))
        } else {
            @Suppress("DEPRECATION")
            context.packageManager.getPackageInfo(context.packageName, 0)
        }
        info.versionName?.takeIf { it.isNotBlank() } ?: "1.0.0"
    } catch (_: Exception) {
        "1.0.0"
    }

    /**
     * Preserves legacy Build.MODEL-based registration IDs for existing installs until disconnect,
     * while giving new installs a unique per-install ID (matching iOS) so identical phone models
     * in the same household never collide.
     */
    private fun deviceIdentity(context: Context): Pair<String, String> {
        val p = prefs(context)
        val hasExistingLegacyReg = p.getBoolean("ha_legacy_device", false) ||
            (!p.getString("ha_webhook_id", null).isNullOrBlank() && p.getString("device_id", null).isNullOrBlank())
        if (hasExistingLegacyReg) {
            p.edit().putBoolean("ha_legacy_device", true).apply()
            return "doorbell_companion_${sanitizeSlug(Build.MODEL)}" to "Doorbell Companion ${Build.MODEL}"
        }
        val id = p.getString("device_id", null)?.takeIf { it.isNotBlank() }
            ?: UUID.randomUUID().toString().replace("-", "").take(12).lowercase().also {
                p.edit().putString("device_id", it).apply()
            }
        return id to "Doorbell Companion Android $id"
    }

    private fun sanitizeSlug(raw: String): String = raw.lowercase().replace(nonAlnum, "_").trim('_')
    private fun deviceName(context: Context): String = deviceIdentity(context).second
    private fun registrationDeviceId(context: Context): String = deviceIdentity(context).first
    private fun deviceSlug(context: Context): String = "mobile_app_${sanitizeSlug(deviceName(context))}"
}
