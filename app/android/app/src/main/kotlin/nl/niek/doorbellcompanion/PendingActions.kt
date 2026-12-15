package nl.niek.doorbellcompanion

import java.util.concurrent.ConcurrentHashMap

/**
 * Tracks call-screen actions that are still waiting for Home Assistant, by entity ID.
 * Keeping them outside the buttons means a reconnect that rebuilds the buttons cannot send the same action twice.
 */
class PendingActions {
    private val ids = ConcurrentHashMap.newKeySet<String>()

    /** Returns false if this entity already has a request in flight. */
    fun tryStart(entityId: String): Boolean = ids.add(entityId)

    fun finish(entityId: String) {
        ids.remove(entityId)
    }

    fun isPending(entityId: String): Boolean = entityId in ids
}
