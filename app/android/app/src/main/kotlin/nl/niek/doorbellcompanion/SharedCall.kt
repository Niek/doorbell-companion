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

/** A local pickup is provisional until HA identifies the single owner of the press. */
internal class CallClaim(val ringId: String, val callId: String) {
    var answered = false
        private set
    var owner = false
        private set
    var finished = false
        private set

    enum class Result { IGNORE, ELSEWHERE, OWNED, ENDED, DECLINED }

    fun answer() { if (!finished) answered = true }

    fun resolve(ring: String, winner: String): Result {
        if (ring != ringId || winner.isBlank() || owner || (finished && !answered)) return Result.IGNORE
        if (winner != callId) {
            finished = true
            answered = false
            return Result.ELSEWHERE
        }
        if (!answered) return Result.IGNORE
        owner = true
        return if (finished) Result.ENDED else Result.OWNED
    }

    fun finish(): Result {
        if (finished) return Result.IGNORE
        finished = true
        return when {
            owner -> Result.ENDED
            answered -> Result.IGNORE // Hang-up overtook the response. Resolve it when HA replies.
            else -> Result.DECLINED
        }
    }
}

/** Separate from the media socket: a snapshot-only doorbell must also stop ringing. Main thread only. */
internal class SharedCall(
    private val context: Context,
    ringId: String,
    private val camera: String,
    var elsewhere: () -> Unit,
) {
    private val claim = CallClaim(ringId, UUID.randomUUID().toString())
    private val main = Handler(Looper.getMainLooper())
    private var socket: WebSocket? = null
    private var subscribed = false
    private var closed = false
    private var sequence = 1
    private val deadline = Runnable { close() }
    private val reconnect = Runnable { connect() }
    private val retry = Runnable { sendRequest(retryCheck = false) }

    fun start() {
        if (closed) return
        main.postDelayed(deadline, 45_000)
        connect()
    }

    fun answer() {
        claim.answer()
        if (subscribed) sendRequest()
    }

    fun finish(completion: () -> Unit = {}) {
        elsewhere = {}
        when (claim.finish()) {
            CallClaim.Result.DECLINED -> publish("declined", completion)
            CallClaim.Result.ENDED -> publish("ended", completion)
            else -> completion()
        }
    }

    fun close() {
        closed = true
        elsewhere = {}
        main.removeCallbacksAndMessages(null)
        socket?.cancel()
        socket = null
    }

    private fun data() = JSONObject().put("ring_id", claim.ringId).put("call_id", claim.callId)
        .put("camera_entity_id", camera)

    private fun publish(action: String, completion: () -> Unit = {}) {
        close()
        HomeAssistantAuth.ioExecutor.execute {
            try {
                HomeAssistantAuth.postCallEvent(context, data().put("action", action))
            } catch (_: Exception) {
                Log.w("DoorbellCompanion", "Could not report call $action")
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
                    "auth_ok" -> webSocket.send(JSONObject().put("id", 1).put("type", "subscribe_events")
                        .put("event_type", "doorbell_companion_owner").toString())
                    "auth_invalid" -> close()
                    "result" -> if (!msg.optBoolean("success")) {
                        close()
                    } else if (msg.optInt("id") == 1) {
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
                main.removeCallbacks(retry)
                main.postDelayed(reconnect, 1000)
            }
        }
    }

    private fun sendRequest(retryCheck: Boolean = true) {
        val event = if (claim.answered) "doorbell_companion_answer" else "doorbell_companion_check"
        socket?.send(JSONObject().put("id", ++sequence).put("type", "fire_event")
            .put("event_type", event).put("event_data", data()).toString())
        main.removeCallbacks(retry)
        if (claim.answered || retryCheck) main.postDelayed(retry, 2000)
    }

    private fun resolve(data: JSONObject) {
        when (claim.resolve(data.optString("ring_id"), data.optString("call_id"))) {
            CallClaim.Result.ELSEWHERE -> {
                elsewhere()
                close()
            }
            CallClaim.Result.OWNED -> close()
            CallClaim.Result.ENDED -> publish("ended")
            else -> Unit
        }
    }
}
