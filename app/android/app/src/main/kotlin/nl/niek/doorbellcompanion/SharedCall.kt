package nl.niek.doorbellcompanion

import android.content.Context
import android.os.Handler
import android.os.Looper
import android.util.Log
import okhttp3.Request
import okhttp3.Response
import okhttp3.WebSocket
import okhttp3.WebSocketListener
import org.json.JSONObject
import java.util.UUID

/** HA acknowledges membership changes. A phone can only leave its own call ID. */
internal class CallClaim(val ringId: String, val callId: String, joining: Boolean = false) {
    enum class Phase { RINGING, ANSWERING, JOINING, ACTIVE, LEAVING, CLOSED }
    enum class Result { IGNORE, ELSEWHERE, EXPIRED, CONNECTED, JOINED, LEAVE, LEFT, DECLINED }
    var phase = if (joining) Phase.JOINING else Phase.RINGING
        private set
    private var hungUp = false

    val request: String? get() = when (phase) {
        Phase.RINGING -> "check"
        Phase.ANSWERING -> "answer"
        Phase.JOINING -> "join"
        Phase.LEAVING -> "leave"
        else -> null
    }

    fun answer() { if (phase == Phase.RINGING) phase = Phase.ANSWERING }

    fun resolve(ring: String, owner: String, participants: List<String>, left: List<String>): Result {
        if (ring != ringId || owner.isBlank()) return Result.IGNORE
        if (phase == Phase.LEAVING) {
            if (callId !in left) return Result.IGNORE
            phase = Phase.CLOSED
            return Result.LEFT
        }
        if (phase == Phase.CLOSED || phase == Phase.ACTIVE) return Result.IGNORE
        if (participants.isEmpty() || callId in left) {
            phase = Phase.CLOSED
            return Result.EXPIRED
        }
        if (phase == Phase.JOINING) {
            if (callId !in participants) return Result.IGNORE
            phase = Phase.ACTIVE
            return Result.JOINED
        }
        if (owner != callId) {
            phase = Phase.CLOSED
            return Result.ELSEWHERE
        }
        if (phase != Phase.ANSWERING || callId !in participants) return Result.IGNORE
        phase = if (hungUp) Phase.LEAVING else Phase.ACTIVE
        return if (hungUp) Result.LEAVE else Result.CONNECTED
    }

    fun finish(): Result {
        if (hungUp) return Result.IGNORE
        hungUp = true
        return when (phase) {
            Phase.RINGING -> {
                phase = Phase.CLOSED
                Result.DECLINED
            }
            Phase.ACTIVE, Phase.JOINING -> {
                phase = Phase.LEAVING
                Result.LEAVE
            }
            else -> Result.IGNORE // A quick hang-up waits for pickup confirmation.
        }
    }
}

/**
 * Separate from the media socket: a snapshot-only doorbell must also stop ringing. Main thread only.
 *
 * Signals through the household's `script.doorbell_companion_call` when Home Assistant has it, so
 * standard users can take part: each request returns the call's state, and a pending `check` waits
 * on the server until someone answers. Without the script it falls back to firing the
 * automation's events and subscribing to `doorbell_companion_owner`, which needs an administrator.
 */
internal class SharedCall(
    private val context: Context,
    val ringId: String,
    val camera: String,
    joining: Boolean = false,
    var elsewhere: (Boolean) -> Unit = {},
) {
    private val claim = CallClaim(ringId, UUID.randomUUID().toString(), joining)
    var joinResult: ((Boolean) -> Unit)? = null
    private val main = Handler(Looper.getMainLooper())
    private var socket: WebSocket? = null
    private var subscribed = false
    private var closed = false
    private var sequence = 1
    private var useScript = HomeAssistantAuth.hasCallScript(context)
    /** Script requests awaiting a reply, by WebSocket message ID. */
    private val pending = HashMap<Int, String>()
    private val deadline = Runnable {
        if (claim.phase == CallClaim.Phase.JOINING) {
            val callback = joinResult
            finish() // Clean up if HA accepted the join but its reply was lost.
            callback?.invoke(false)
        } else close()
    }
    private val reconnect = Runnable { connect() }
    private val retry = Runnable { sendRequest(retryCheck = false) }

    fun start() {
        if (closed) return
        main.postDelayed(deadline, if (claim.phase == CallClaim.Phase.JOINING) 8_000 else 45_000)
        connect()
    }

    fun answer() {
        claim.answer()
        if (subscribed) sendRequest()
    }

    fun finish(completion: () -> Unit = {}) {
        elsewhere = {}
        joinResult = null
        when (claim.finish()) {
            CallClaim.Result.DECLINED -> publishDecline(completion)
            CallClaim.Result.LEAVE -> {
                leave()
                completion()
            }
            else -> completion()
        }
    }

    private fun leave() {
        main.removeCallbacks(deadline)
        main.postDelayed(deadline, 12_000)
        if (closed) {
            closed = false
            connect()
        } else if (subscribed) sendRequest()
    }

    fun close() {
        closed = true
        subscribed = false
        pending.clear()
        elsewhere = {}
        joinResult = null
        main.removeCallbacksAndMessages(null)
        socket?.cancel()
        socket = null
    }

    private fun data() = JSONObject().put("ring_id", claim.ringId).put("call_id", claim.callId)
        .put("camera_entity_id", camera)

    private fun scriptData(op: String) = JSONObject().put("op", op).put("ring", claim.ringId)
        .put("phone", claim.callId).put("camera", camera)

    private fun subscribe(webSocket: WebSocket) {
        webSocket.send(JSONObject().put("id", ++sequence).put("type", "subscribe_events")
            .put("event_type", "doorbell_companion_owner").toString())
        subscription = sequence
    }

    private var subscription = 0

    /** Handles a script reply. Returns false for messages that are not script replies. */
    private fun scriptReply(webSocket: WebSocket, msg: JSONObject): Boolean {
        val op = pending.remove(msg.optInt("id")) ?: return false
        if (!msg.optBoolean("success")) {
            if (msg.optJSONObject("error")?.optString("code") == "not_found") {
                // An administrator has not updated the household yet: use the automation's events.
                useScript = false
                pending.clear()
                subscribe(webSocket)
            } else {
                failed()
            }
            return true
        }
        val reply = msg.optJSONObject("result")?.optJSONObject("response")
        if (reply?.optString("status") == "ok") resolve(reply)
        // Timed out, or a state this phone had to ignore: ask again unless a request is outstanding.
        if (!closed && claim.request != null && pending.isEmpty()) sendRequest()
        Log.d("DoorbellCompanion", "Call $op -> ${reply?.optString("status")}")
        return true
    }

    private fun publishDecline(completion: () -> Unit) {
        close()
        HomeAssistantAuth.ioExecutor.execute {
            try {
                if (useScript) {
                    HomeAssistantAuth.callScript(context, scriptData("decline"))
                } else {
                    HomeAssistantAuth.postCallEvent(context, data().put("action", "declined"))
                }
            } catch (_: Exception) {
                Log.w("DoorbellCompanion", "Could not report call decline")
            } finally {
                completion()
            }
        }
    }

    private fun connect() {
        if (closed) return
        HomeAssistantAuth.ioExecutor.execute {
            val connection = runCatching { HomeAssistantAuth.callConnection(context) }.getOrNull()
            main.post {
                if (closed) return@post
                if (connection == null) {
                    main.postDelayed(reconnect, 1500)
                    return@post
                }
                val (url, token) = connection
                val request = Request.Builder().url(HomeAssistantAuth.wsUrl(url)).build()
                socket = HomeAssistantAuth.httpClient.newWebSocket(request, Listener(token))
            }
        }
    }

    private inner class Listener(val token: String) : WebSocketListener() {
        override fun onMessage(webSocket: WebSocket, text: String) {
            val msg = runCatching { JSONObject(text) }.getOrNull() ?: return
            main.post {
                if (socket !== webSocket) return@post
                when (msg.optString("type")) {
                    "auth_required" -> webSocket.send(JSONObject().put("type", "auth").put("access_token", token).toString())
                    "auth_ok" -> if (useScript) {
                        subscribed = true
                        sendRequest()
                    } else subscribe(webSocket)
                    "auth_invalid" -> failed()
                    "result" -> if (scriptReply(webSocket, msg)) {
                        Unit
                    } else if (!msg.optBoolean("success")) {
                        failed()
                    } else if (msg.optInt("id") == subscription) {
                        subscribed = true
                        sendRequest()
                    }
                    "event" -> msg.optJSONObject("event")?.optJSONObject("data")?.let { resolve(it) }
                }
            }
        }

        override fun onFailure(webSocket: WebSocket, t: Throwable, response: Response?) = disconnected(webSocket)
        override fun onClosing(webSocket: WebSocket, code: Int, reason: String) = disconnected(webSocket)

        private fun disconnected(ws: WebSocket) {
            main.post {
                if (socket !== ws) return@post
                socket = null
                ws.cancel()
                subscribed = false
                pending.clear()
                main.removeCallbacks(retry)
                main.postDelayed(reconnect, 1000)
            }
        }
    }

    private fun sendRequest(retryCheck: Boolean = true) {
        val action = claim.request ?: return
        if (useScript) {
            // Replies carry the state, so there is nothing to retry until one arrives.
            if (action in pending.values) return
            val socket = socket ?: return
            val id = ++sequence
            pending[id] = action
            socket.send(JSONObject().put("id", id).put("type", "call_service").put("domain", "script")
                .put("service", HomeAssistantAuth.CALL_SCRIPT_ID).put("service_data", scriptData(action))
                .put("return_response", true).toString())
            return
        }
        socket?.send(JSONObject().put("id", ++sequence).put("type", "fire_event")
            .put("event_type", "doorbell_companion_$action").put("event_data", data()).toString())
        main.removeCallbacks(retry)
        if (action != "check" || retryCheck) main.postDelayed(retry, 1000)
    }

    private fun failed() {
        val callback = joinResult
        close()
        callback?.invoke(false)
    }

    private fun resolve(data: JSONObject) {
        fun ids(key: String): List<String> {
            val array = data.optJSONArray(key) ?: return emptyList()
            return List(array.length()) { array.optString(it) }
        }
        val owner = data.optString("call_id")
        val participants = if (data.has("participants")) ids("participants") else listOf(owner)
        when (val result = claim.resolve(data.optString("ring_id"), owner, participants, ids("left"))) {
            CallClaim.Result.IGNORE -> return
            CallClaim.Result.LEAVE -> return leave()
            CallClaim.Result.ELSEWHERE, CallClaim.Result.EXPIRED -> {
                elsewhere(result == CallClaim.Result.ELSEWHERE)
                joinResult?.invoke(false)
            }
            CallClaim.Result.JOINED -> joinResult?.invoke(true)
            else -> Unit
        }
        close()
    }
}
