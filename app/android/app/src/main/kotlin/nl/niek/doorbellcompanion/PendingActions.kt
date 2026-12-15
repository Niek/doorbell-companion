package nl.niek.doorbellcompanion

import java.util.concurrent.ConcurrentHashMap
import java.util.concurrent.CopyOnWriteArraySet

/**
 * Tracks call-screen actions that are still waiting for Home Assistant, by entity ID.
 * Keeping them outside the buttons means a reconnect that rebuilds the buttons cannot send the same action twice,
 * and a call screen opened while a request is in flight still learns when it completes.
 */
class PendingActions {
    /** Called when a request finishes, with null on success or the error message. */
    fun interface Listener {
        fun onFinished(entityId: String, error: String?)
    }

    private val ids = ConcurrentHashMap.newKeySet<String>()
    private val listeners = CopyOnWriteArraySet<Listener>()

    /** Returns false if this entity already has a request in flight. */
    fun tryStart(entityId: String): Boolean = ids.add(entityId)

    /** Marks the request as done and tells every screen currently listening, not only the one that started it. */
    fun finish(entityId: String, error: String? = null) {
        if (!ids.remove(entityId)) return
        for (listener in listeners) listener.onFinished(entityId, error)
    }

    fun isPending(entityId: String): Boolean = entityId in ids

    fun addListener(listener: Listener) {
        listeners.add(listener)
    }

    fun removeListener(listener: Listener) {
        listeners.remove(listener)
    }
}
