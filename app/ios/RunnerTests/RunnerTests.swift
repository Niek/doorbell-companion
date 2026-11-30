import Darwin
import XCTest
@testable import Runner

final class RunnerTests: XCTestCase {
  @MainActor
  func testSharedDoorbellAutomationIsBundled() throws {
    let automation = try HomeAssistant.sharedAutomationTemplate()
    XCTAssertEqual(automation["id"] as? String, "doorbell_companion_doorbell_call")
    XCTAssertEqual(automation["mode"] as? String, "parallel")
  }

  @MainActor
  func testDoorbellDiscoveryPrefersEnabledMediumCameraAndEventTrigger() {
    let devices: [JSON] = [["id": "door", "name_by_user": "Front Door"]]
    let entities: [JSON] = [
      ["device_id": "door", "entity_id": "camera.high", "unique_id": "front_0"],
      ["device_id": "door", "entity_id": "camera.medium", "unique_id": "front_1"],
      ["device_id": "door", "entity_id": "camera.medium_disabled", "disabled_by": "user"],
      ["device_id": "door", "entity_id": "binary_sensor.nvr_doorbell"],
      ["device_id": "door", "entity_id": "event.front_doorbell", "original_device_class": "doorbell",
       "platform": "unifiprotect"],
    ]
    let bells = HomeAssistant.discoverDoorbells(devices: devices, entities: entities, states: [], version: "2026.11.0")
    XCTAssertEqual(bells.count, 1)
    XCTAssertEqual(bells.first?.camera, "camera.medium")
    XCTAssertEqual(bells.first?.name, "Front Door")
    XCTAssertEqual(bells.first?.triggers, ["event.front_doorbell"])
    let trigger = bells.first?.automationTrigger(for: "event.front_doorbell", id: "front")
    XCTAssertEqual(trigger?["trigger"] as? String, "event.received")
    XCTAssertEqual(trigger?["id"] as? String, "front")
    XCTAssertEqual(trigger?["target"] as? [String: String], ["entity_id": "event.front_doorbell"])
    XCTAssertEqual(trigger?["options"] as? [String: [String]], ["event_type": ["ring"]])

    let older = HomeAssistant.discoverDoorbells(devices: devices, entities: entities, states: [], version: "2026.6.3")
    XCTAssertEqual(older.first?.triggers, ["event.front_doorbell"])
    XCTAssertEqual(older.first?.automationTrigger(for: "event.front_doorbell", id: "front")["trigger"] as? String, "state")

    let binaryOnly = HomeAssistant.discoverDoorbells(devices: devices, entities: Array(entities.dropLast()), states: [],
                                                    version: "2026.11.0")
    XCTAssertEqual(binaryOnly.first?.triggers, ["binary_sensor.nvr_doorbell"])
    XCTAssertEqual(binaryOnly.first?.automationTrigger(for: "binary_sensor.nvr_doorbell", id: "front")["to"] as? String, "on")
  }

  @MainActor
  func testDingAndChimeUseDoorbellClassFromState() {
    for event in ["ding", "chime"] {
      let ring = "event.front_\(event)"
      let entities: [JSON] = [
        ["device_id": "door", "entity_id": "camera.front"],
        ["device_id": "door", "entity_id": ring, "translation_key": event],
        ["device_id": "door", "entity_id": "event.front_motion", "translation_key": "motion"],
      ]
      let states: [JSON] = [
        ["entity_id": ring, "attributes": ["device_class": "doorbell", "event_types": ["ring"]]],
        ["entity_id": "event.front_motion", "attributes": ["device_class": "motion", "event_types": ["motion"]]],
      ]
      let bells = HomeAssistant.discoverDoorbells(devices: [], entities: entities, states: states,
                                                  version: "2026.11.3")
      XCTAssertEqual(bells.first?.camera, "camera.front")
      XCTAssertEqual(bells.first?.triggers, [ring])
      XCTAssertEqual(bells.first?.automationTrigger(for: ring, id: ring)["trigger"] as? String, "event.received")
    }
  }

  func testSavedDoorbellsWithoutDataChannelStillDecode() throws {
    let saved = Data(#"[{"camera":"camera.front","name":"Front","triggers":[],"talkback":false,"enabled":true}]"#.utf8)
    let bells = try JSONDecoder().decode([Doorbell].self, from: saved)
    XCTAssertEqual(bells.first?.camera, "camera.front")
    XCTAssertNil(bells.first?.dataChannel)

    var nest = bells[0]
    nest.dataChannel = "dataSendChannel"
    let roundTrip = try JSONDecoder().decode(Doorbell.self, from: JSONEncoder().encode(nest))
    XCTAssertEqual(roundTrip.dataChannel, "dataSendChannel")
  }

  @MainActor
  func testReolinkVisitorRingsWithDefaultEntityID() {
    let visitor = "binary_sensor.front_visitor"
    let entities: [JSON] = [
      ["device_id": "door", "entity_id": "camera.front_fluent", "platform": "reolink"],
      ["device_id": "door", "entity_id": visitor, "platform": "reolink", "translation_key": "visitor"],
      ["device_id": "door", "entity_id": "binary_sensor.front_person", "platform": "reolink",
       "translation_key": "person"],
      ["device_id": "other", "entity_id": "camera.other"],
      ["device_id": "other", "entity_id": "binary_sensor.other_visitor", "platform": "template",
       "translation_key": "visitor"],
    ]
    let bells = HomeAssistant.discoverDoorbells(devices: [], entities: entities, states: [], version: "2026.11.3")
    XCTAssertEqual(bells.count, 1)
    XCTAssertEqual(bells.first?.camera, "camera.front_fluent")
    XCTAssertEqual(bells.first?.triggers, [visitor])
    XCTAssertEqual(bells.first?.automationTrigger(for: visitor, id: "front")["to"] as? String, "on")
  }

  @MainActor
  func testEventDoorbellWithNoBinaryTrigger() {
    let entities: [JSON] = [
      ["device_id": "door", "entity_id": "camera.front"],
      ["device_id": "door", "entity_id": "event.front", "original_device_class": "doorbell"],
    ]
    let states: [JSON] = [
      ["entity_id": "camera.front", "attributes": ["friendly_name": "Front Door"]],
    ]
    let bells = HomeAssistant.discoverDoorbells(devices: [], entities: entities, states: states)
    XCTAssertEqual(bells.first?.name, "Front Door")
    XCTAssertEqual(bells.first?.triggers, ["event.front"])
  }

  func testNeedsVerificationOnlyGatesDiscoveredPlainHTTP() {
    let httpsSignIn = URL(string: "https://ha.example.com")!
    let httpSignIn = URL(string: "http://192.168.1.50:8123")!
    let localHTTP = URL(string: "http://192.168.1.50:8123")!
    let localHTTPS = URL(string: "https://192.168.1.50:8123")!

    XCTAssertTrue(HomeAssistant.needsVerification(localHTTP, signInURL: httpsSignIn))
    XCTAssertFalse(HomeAssistant.needsVerification(localHTTPS, signInURL: httpsSignIn))
    XCTAssertFalse(HomeAssistant.needsVerification(httpsSignIn, signInURL: httpsSignIn))
    XCTAssertFalse(HomeAssistant.needsVerification(localHTTP, signInURL: httpSignIn))
    XCTAssertFalse(HomeAssistant.needsVerification(URL(string: "http://192.168.1.50")!,
                                                   signInURL: URL(string: "http://192.168.1.50:80")!))
  }

  func testMatchingReplyRequiresResponseFlagAndExactTxtEntry() {
    let expected = LocalHomeAssistant.expectedTxtEntry("deadbeef1234")
    let validReply = Data([0x12, 0x34, 0x84, 0x00, 0, 0, 0, 1, 0, 0, 0, 0]) + expected
    let queryPacket = Data([0x12, 0x34, 0x00, 0x00, 0, 1, 0, 0, 0, 0, 0, 0]) + expected
    let wrongPrefix = Data([0x12, 0x34, 0x84, 0x00, 0, 0, 0, 1, 0, 0, 0, 0]) +
      LocalHomeAssistant.expectedTxtEntry("deadbeef12345")

    XCTAssertTrue(LocalHomeAssistant.isMatchingReply(validReply, expected: expected))
    XCTAssertFalse(LocalHomeAssistant.isMatchingReply(queryPacket, expected: expected))
    XCTAssertFalse(LocalHomeAssistant.isMatchingReply(wrongPrefix, expected: expected))
    XCTAssertFalse(LocalHomeAssistant.isMatchingReply(Data([0x84, 0x00]), expected: expected))
  }

  @MainActor
  func testLocalHomeAssistantVerifiesCachesCoalescesAndRetries() async throws {
    let instanceID = "0123456789abcdef0123456789abcdef"
    let responder = try LoopbackMDNSResponder(instanceID: instanceID, dropFirst: 1)
    defer { responder.stop() }

    let verifier = LocalHomeAssistant()
    verifier.port = responder.port
    verifier.retryDelaysNs = [0, 80_000_000, 200_000_000]
    verifier.probeTimeoutNs = 600_000_000

    // Two concurrent callers coalesce into one probe; dropping the first query recovers on the retry.
    async let first = verifier.isVerified(host: "127.0.0.1", instanceID: instanceID)
    async let second = verifier.isVerified(host: "127.0.0.1", instanceID: instanceID)
    let (r1, r2) = await (first, second)
    XCTAssertTrue(r1)
    XCTAssertTrue(r2)
    XCTAssertEqual(responder.receivedCount, 2)

    // Warm cache returns immediately without another UDP query.
    let cached = await verifier.isVerified(host: "127.0.0.1", instanceID: instanceID)
    XCTAssertTrue(cached)
    XCTAssertEqual(responder.receivedCount, 2)

    // Wrong instance ID does not verify.
    let wrong = await verifier.isVerified(host: "127.0.0.1", instanceID: "ffffffffffffffffffffffffffffffff")
    XCTAssertFalse(wrong)

    // Clearing invalidates the cache (as on network change or backgrounding).
    verifier.clear()
    responder.reset(dropFirst: 0)
    let afterClear = await verifier.isVerified(host: "127.0.0.1", instanceID: instanceID)
    XCTAssertTrue(afterClear)
    XCTAssertEqual(responder.receivedCount, 1)
  }
}

private final class LoopbackMDNSResponder: @unchecked Sendable {
  let port: UInt16
  private let fd: Int32
  private let instanceID: String
  private let lock = NSLock()
  private var dropFirst: Int
  private var count = 0
  private var running = true

  var receivedCount: Int {
    lock.lock()
    defer { lock.unlock() }
    return count
  }

  init(instanceID: String, dropFirst: Int = 0) throws {
    self.instanceID = instanceID
    self.dropFirst = dropFirst
    let sock = socket(AF_INET, SOCK_DGRAM, IPPROTO_UDP)
    guard sock >= 0 else { throw URLError(.cannotOpenFile) }
    var addr = sockaddr_in()
    addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
    addr.sin_family = sa_family_t(AF_INET)
    addr.sin_port = 0
    addr.sin_addr = in_addr(s_addr: inet_addr("127.0.0.1"))
    let bound = withUnsafePointer(to: &addr) {
      $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
        bind(sock, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
      }
    }
    guard bound == 0 else {
      close(sock)
      throw URLError(.cannotOpenFile)
    }
    var boundAddr = sockaddr_in()
    var len = socklen_t(MemoryLayout<sockaddr_in>.size)
    _ = withUnsafeMutablePointer(to: &boundAddr) {
      $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
        getsockname(sock, $0, &len)
      }
    }
    self.fd = sock
    self.port = UInt16(bigEndian: boundAddr.sin_port)
    var tv = timeval(tv_sec: 0, tv_usec: 100_000)
    setsockopt(sock, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))

    DispatchQueue.global(qos: .userInitiated).async { [weak self] in
      self?.serve()
    }
  }

  func reset(dropFirst: Int) {
    lock.lock()
    self.dropFirst = dropFirst
    self.count = 0
    lock.unlock()
  }

  func stop() {
    lock.lock()
    running = false
    lock.unlock()
    close(fd)
  }

  private func serve() {
    var buffer = [UInt8](repeating: 0, count: 2048)
    let replyPayload = Data([0x00, 0x00, 0x84, 0x00, 0, 0, 0, 1, 0, 0, 0, 0]) +
      LocalHomeAssistant.expectedTxtEntry(instanceID)
    while true {
      lock.lock()
      let active = running
      lock.unlock()
      if !active { break }
      var peer = sockaddr_in()
      var peerLen = socklen_t(MemoryLayout<sockaddr_in>.size)
      let n = withUnsafeMutablePointer(to: &peer) {
        $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
          recvfrom(fd, &buffer, buffer.count, 0, $0, &peerLen)
        }
      }
      guard n >= 12 else { continue }
      lock.lock()
      count += 1
      let shouldReply = count > dropFirst
      lock.unlock()
      guard shouldReply else { continue }
      var response = replyPayload
      response[0] = buffer[0]
      response[1] = buffer[1]
      response.withUnsafeBytes { raw in
        _ = withUnsafePointer(to: &peer) {
          $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
            sendto(fd, raw.baseAddress, raw.count, 0, $0, peerLen)
          }
        }
      }
    }
  }
}
