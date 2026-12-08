package nl.niek.doorbellcompanion

import android.content.Context
import android.net.ConnectivityManager
import android.net.Network
import okhttp3.Dns
import java.net.DatagramPacket
import java.net.DatagramSocket
import java.net.InetAddress
import java.net.Socket
import java.net.SocketAddress
import java.net.SocketTimeoutException
import java.util.concurrent.CopyOnWriteArrayList
import java.util.concurrent.CountDownLatch
import java.util.concurrent.TimeUnit
import java.util.concurrent.atomic.AtomicBoolean
import java.util.concurrent.atomic.AtomicInteger
import javax.net.SocketFactory
import kotlin.random.Random

/**
 * Confirms that a plain-HTTP address is the signed-in Home Assistant before it receives credentials.
 * Home Assistant's mDNS service record includes its instance ID, so a direct mDNS query to the address
 * must return `uuid=<instance ID>`. Another device that happens to use the same address can't do that.
 * Results are cached per active [Network], prechecked on network changes, and coalesced across callers.
 * Each approved request stays pinned to its verified [VerifiedRoute] even if the default network changes mid-flight.
 */
object LocalHomeAssistant {
    private const val MDNS_PORT = 5353
    private const val PROBE_TIMEOUT_MS = 800L
    private val RETRY_DELAYS_MS = longArrayOf(0L, 100L, 300L)

    data class VerifiedRoute(val host: String, val address: InetAddress, val network: Network)

    private val stateLock = Any()
    private val verified = mutableMapOf<String, VerifiedRoute>()
    private val inFlight = mutableMapOf<String, Probe>()
    private val activeRoute = ThreadLocal<VerifiedRoute?>()
    private var generation = 0
    private var currentNetwork: Network? = null
    @Volatile private var connectivity: ConnectivityManager? = null

    private val serviceName = listOf("_home-assistant", "_tcp", "local")
        .fold(byteArrayOf()) { name, label -> name + label.length.toByte() + label.toByteArray() } + 0.toByte()

    private class Probe(val generation: Int) {
        val done = CountDownLatch(1)
        val waiters = AtomicInteger(0)
        val sockets = CopyOnWriteArrayList<DatagramSocket>()
        @Volatile var route: VerifiedRoute? = null
        private val finished = AtomicBoolean(false)

        fun finish(result: VerifiedRoute?) {
            if (finished.compareAndSet(false, true)) {
                route = result
                done.countDown()
                closeSockets()
            }
        }

        fun cancel() = finish(null)

        fun closeSockets() {
            sockets.forEach { runCatching { it.close() } }
            sockets.clear()
        }
    }

    /** Clears checks when the default network changes, then prechecks [targets] (host to instance ID) on the new one. */
    @Synchronized
    fun watch(context: Context, targets: () -> Collection<Pair<String, String>>) {
        if (connectivity != null) return
        val manager = context.applicationContext.getSystemService(ConnectivityManager::class.java) ?: return
        connectivity = manager
        synchronized(stateLock) {
            currentNetwork = manager.activeNetwork
        }
        manager.registerDefaultNetworkCallback(object : ConnectivityManager.NetworkCallback() {
            override fun onAvailable(network: Network) {
                synchronized(stateLock) {
                    // The first callback reports the network already in use, so in-flight checks stay valid.
                    if (network != currentNetwork) changedLocked(network)
                }
                precheck(targets())
            }

            override fun onLost(network: Network) {
                synchronized(stateLock) {
                    // Ignore stale onLost callbacks after Android has already switched to a newer network.
                    if (network == currentNetwork) changedLocked(null)
                }
            }
        })
    }

    /** Warms the verification cache in the background so upcoming rings have zero verification overhead. */
    fun precheck(targets: Collection<Pair<String, String>>) {
        for ((host, instanceId) in targets) {
            if (instanceId.isBlank()) continue
            HomeAssistantAuth.ioExecutor.execute { verify(host, instanceId) }
        }
    }

    /** Clears all cached verifications (e.g., on disconnect or server change). */
    fun clear() {
        synchronized(stateLock) {
            changedLocked(currentNetwork)
        }
    }

    /** Runs [block] with OkHttp DNS and socket creation pinned to [route], unaffected by later cache clears. */
    fun <T> withRoute(route: VerifiedRoute, block: () -> T): T {
        val previous = activeRoute.get()
        activeRoute.set(route)
        return try {
            block()
        } finally {
            if (previous == null) activeRoute.remove() else activeRoute.set(previous)
        }
    }

    /** Confirms [host] has [instanceId] on the current network and returns the pinned route, coalescing concurrent checks. */
    fun verify(host: String, instanceId: String, isCanceled: () -> Boolean = { false }): VerifiedRoute? {
        if (instanceId.isBlank() || isCanceled()) return null
        val network = connectivity?.activeNetwork ?: return null
        val key = "$network/$host/$instanceId"

        val probe: Probe
        val shouldStart: Boolean
        synchronized(stateLock) {
            if (network != currentNetwork) changedLocked(network)
            verified[key]?.let { return it }
            val existing = inFlight[key]
            if (existing != null) {
                probe = existing
                shouldStart = false
            } else {
                probe = Probe(generation)
                inFlight[key] = probe
                shouldStart = true
            }
            probe.waiters.incrementAndGet()
        }

        if (shouldStart) {
            HomeAssistantAuth.ioExecutor.execute { runProbe(network, host, instanceId, key, probe) }
        }

        return try {
            while (!probe.done.await(50, TimeUnit.MILLISECONDS)) {
                if (isCanceled()) return null
            }
            probe.route
        } catch (_: InterruptedException) {
            Thread.currentThread().interrupt()
            null
        } finally {
            synchronized(stateLock) {
                if (probe.waiters.decrementAndGet() == 0 && probe.done.count > 0) {
                    probe.cancel()
                    if (inFlight[key] === probe) inFlight.remove(key)
                }
            }
        }
    }

    /** Resolves a verified request's host to the exact address that answered the check. */
    val dns = object : Dns {
        override fun lookup(hostname: String): List<InetAddress> =
            activeRoute.get()?.takeIf { it.host.equals(hostname, ignoreCase = true) }?.let { listOf(it.address) }
                ?: Dns.SYSTEM.lookup(hostname)
    }

    /**
     * Binds a verified request's socket to the network the check ran on. If the phone switched networks
     * after verification passed, the connection stays bound to the verified network and fails if it is gone.
     */
    val socketFactory: SocketFactory = object : SocketFactory() {
        private val system = SocketFactory.getDefault()

        override fun createSocket(): Socket = object : Socket() {
            override fun connect(endpoint: SocketAddress?, timeout: Int) {
                activeRoute.get()?.network?.bindSocket(this)
                super.connect(endpoint, timeout)
            }
        }

        override fun createSocket(host: String?, port: Int): Socket = system.createSocket(host, port)
        override fun createSocket(host: String?, port: Int, localHost: InetAddress?, localPort: Int): Socket =
            system.createSocket(host, port, localHost, localPort)
        override fun createSocket(host: InetAddress?, port: Int): Socket = system.createSocket(host, port)
        override fun createSocket(address: InetAddress?, port: Int, localAddress: InetAddress?, localPort: Int): Socket =
            system.createSocket(address, port, localAddress, localPort)
    }

    private fun changedLocked(network: Network?) {
        currentNetwork = network
        generation++
        verified.clear()
        inFlight.values.forEach { it.cancel() }
        inFlight.clear()
    }

    private fun runProbe(network: Network, host: String, instanceId: String, key: String, probe: Probe) {
        try {
            val address = try {
                network.getByName(host)
            } catch (_: Exception) {
                probe.finish(null)
                return
            }
            val expected = expectedTxtEntry(instanceId)
            val deadlineNs = System.nanoTime() + TimeUnit.MILLISECONDS.toNanos(PROBE_TIMEOUT_MS)
            val remaining = AtomicInteger(RETRY_DELAYS_MS.size)

            for (delayMs in RETRY_DELAYS_MS) {
                HomeAssistantAuth.ioExecutor.execute {
                    try {
                        if (delayMs > 0 && probe.done.await(delayMs, TimeUnit.MILLISECONDS)) return@execute
                        if (probe.done.count == 0L) return@execute
                        val leftMs = TimeUnit.NANOSECONDS.toMillis(deadlineNs - System.nanoTime())
                        if (leftMs <= 0L) return@execute
                        if (queryOnce(network, address, expected, leftMs.toInt(), probe)) {
                            synchronized(stateLock) {
                                // A check that started before a network change says nothing about the new network.
                                if (probe.generation == generation) {
                                    val verifiedRoute = VerifiedRoute(host, address, network)
                                    verified[key] = verifiedRoute
                                    probe.finish(verifiedRoute)
                                } else {
                                    probe.finish(null)
                                }
                            }
                        }
                    } catch (_: Exception) {
                    } finally {
                        if (remaining.decrementAndGet() == 0) probe.finish(null)
                    }
                }
            }
            probe.done.await(PROBE_TIMEOUT_MS + 50, TimeUnit.MILLISECONDS)
            probe.finish(null)
        } finally {
            synchronized(stateLock) {
                if (inFlight[key] === probe) inFlight.remove(key)
            }
        }
    }

    private fun queryOnce(
        network: Network,
        address: InetAddress,
        expected: ByteArray,
        timeoutMs: Int,
        probe: Probe,
    ): Boolean {
        val socket = DatagramSocket()
        probe.sockets.add(socket)
        try {
            if (probe.done.count == 0L) return false
            network.bindSocket(socket)
            socket.connect(address, MDNS_PORT)
            socket.soTimeout = timeoutMs
            val packet = buildQueryPacket()
            socket.send(DatagramPacket(packet, packet.size))
            val buffer = ByteArray(9000)
            while (probe.done.count > 0L) {
                val reply = DatagramPacket(buffer, buffer.size)
                socket.receive(reply)
                if (isMatchingReply(buffer, reply.length, expected)) return true
            }
        } catch (_: SocketTimeoutException) {
        } catch (_: Exception) {
        } finally {
            probe.sockets.remove(socket)
            runCatching { socket.close() }
        }
        return false
    }

    internal fun buildQueryPacket(id: Int = Random.nextInt(0x10000)): ByteArray =
        byteArrayOf((id shr 8).toByte(), id.toByte(), 0, 0, 0, 1, 0, 0, 0, 0, 0, 0) +
            serviceName + byteArrayOf(0, 12, 0, 1) // PTR, IN

    internal fun expectedTxtEntry(instanceId: String): ByteArray {
        val raw = "uuid=$instanceId".toByteArray(Charsets.UTF_8)
        return if (raw.size <= 255) byteArrayOf(raw.size.toByte()) + raw else raw
    }

    internal fun isMatchingReply(packet: ByteArray, length: Int, expected: ByteArray): Boolean {
        if (length < 12 || length < expected.size) return false
        // QR bit must be set so reflected queries are ignored.
        if ((packet[2].toInt() and 0x80) == 0) return false
        return (12..length - expected.size).any { start ->
            expected.indices.all { packet[start + it] == expected[it] }
        }
    }
}
