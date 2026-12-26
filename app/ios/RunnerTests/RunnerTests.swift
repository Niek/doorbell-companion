import Darwin
import XCTest
import UserNotifications
import WebRTC
@testable import Runner

final class RunnerTests: XCTestCase {
  private let ring = "r20261216113200987654123456"

  @MainActor
  func testLiveViewRefreshesOnlyItsCameraAndKeepsTheMicrophoneMuted() throws {
    let suite = "nl.niek.doorbellcompanion.test.\(UUID().uuidString)"
    let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }
    let front = Doorbell(camera: "camera.front", name: "Front", triggers: [], actions: ["light.porch"])
    let back = Doorbell(camera: "camera.back", name: "Back", triggers: [], talkback: true)
    defaults.set(try JSONEncoder().encode([front, back]), forKey: "doorbells")
    let home = HomeAssistant(defaults: defaults, loadStoredCredentials: { nil },
                             saveStoredCredentials: { _ in }, deleteStoredCredentials: {})
    let enabled: JSON = ["success": true, "result": ["two_way_audio": true]]
    let disabled: JSON = ["success": true, "result": ["two_way_audio": false]]
    let live = CameraCall(bell: front, home: home, refreshTalkback: true)
    live.setMuted(true)
    XCTAssertTrue(live.applyLiveCapabilities(enabled))
    XCTAssertTrue(live.bell.talkback)
    XCTAssertTrue(live.muted)
    XCTAssertFalse(live.applyLiveCapabilities(disabled), "Only rebuild once per Live View")
    let saved = try JSONDecoder().decode([Doorbell].self, from: XCTUnwrap(defaults.data(forKey: "doorbells")))
    XCTAssertTrue(saved[0].talkback)
    XCTAssertEqual(saved[0].actions, front.actions)
    XCTAssertTrue(saved[1].talkback)

    let next = CameraCall(bell: live.bell, home: home, refreshTalkback: true)
    XCTAssertFalse(next.applyLiveCapabilities(["success": false]))
    XCTAssertFalse(next.applyLiveCapabilities(["success": true, "result": [:] as JSON]))
    XCTAssertTrue(next.bell.talkback)
    XCTAssertTrue(next.applyLiveCapabilities(disabled))
    XCTAssertFalse(next.bell.talkback)
    XCTAssertEqual(home.selectedDoorbell(camera: front.camera)?.talkback, false)
    XCTAssertEqual(home.selectedDoorbell(camera: back.camera)?.talkback, true)
    XCTAssertFalse(CameraCall(bell: front, home: home).applyLiveCapabilities(enabled))
    XCTAssertFalse(CameraCall(bell: front, home: home, refreshTalkback: true).applyLiveCapabilities(disabled))
  }

  @MainActor
  func testAudioRequiresBothPickupAndActivationInEitherOrder() throws {
    let suite = "nl.niek.doorbellcompanion.test.\(UUID().uuidString)"
    let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }
    let home = HomeAssistant(defaults: defaults, loadStoredCredentials: { nil },
                             saveStoredCredentials: { _ in }, deleteStoredCredentials: {})
    let bell = Doorbell(camera: "camera.front", name: "Front", triggers: [], talkback: true)
    let session = RTCAudioSession.sharedInstance()
    XCTAssertTrue(session.useManualAudio)
    for activateFirst in [true, false] {
      let call = CameraCall(bell: bell, home: home)
      if activateFirst { call.setAudioActive(true) } else { call.answer() }
      XCTAssertFalse(session.isAudioEnabled)
      if activateFirst { call.answer() } else { call.setAudioActive(true) }
      XCTAssertTrue(session.isAudioEnabled)
      XCTAssertFalse(call.muted)
      call.setMuted(true)
      XCTAssertTrue(session.isAudioEnabled)
      call.setAudioActive(false)
      XCTAssertFalse(session.isAudioEnabled)
      call.setAudioActive(true)
      XCTAssertTrue(session.isAudioEnabled)
      call.close()
      XCTAssertFalse(session.isAudioEnabled)
    }

    // View live sets mute before audio activation and pickup.
    let live = CameraCall(bell: bell, home: home)
    defer { live.close() }
    live.setMuted(true)
    live.setAudioActive(true)
    live.answer()
    XCTAssertTrue(live.muted)
    XCTAssertTrue(session.isAudioEnabled)
    live.setMuted(false)
    XCTAssertFalse(live.muted)
    XCTAssertTrue(session.isAudioEnabled)
  }

  @MainActor
  func testMuteDetachesOnlyTalkbackAndUnmuteRestoresIt() async throws {
    // Negotiate locally with the app's manual audio session still inactive.
    let session = RTCAudioSession.sharedInstance()
    try XCTSkipUnless(session.useManualAudio && !session.isAudioEnabled)
    let factory = RTCPeerConnectionFactory(
      audioDeviceModuleType: .platformDefault, bypassVoiceProcessing: false,
      encoderFactory: nil, decoderFactory: nil, audioProcessingModule: nil
    )
    let config = RTCConfiguration()
    config.sdpSemantics = .unifiedPlan
    let constraints = RTCMediaConstraints(mandatoryConstraints: nil, optionalConstraints: nil)
    let peer = try XCTUnwrap(factory.peerConnection(with: config, constraints: constraints, delegate: nil))
    defer { peer.close() }
    let audio = try XCTUnwrap(peer.addTransceiver(of: .audio, init: CameraCall.audioConfiguration(talkback: true)))
    let visitor = try XCTUnwrap(audio.receiver.track)
    let microphone = factory.audioTrack(withTrackId: "test-talkback")
    let remoteFactory = RTCPeerConnectionFactory()
    let remote = try XCTUnwrap(remoteFactory.peerConnection(with: config, constraints: constraints, delegate: nil))
    defer { remote.close() }
    let remoteTrack = remoteFactory.audioTrack(withTrackId: "test-visitor")
    _ = try XCTUnwrap(remote.addTransceiver(with: remoteTrack, init: RTCRtpTransceiverInit()))
    let offer = try await peer.offer(for: constraints)
    try await peer.setLocalDescription(offer)
    try await remote.setRemoteDescription(offer)
    let answer = try await remote.answer(for: constraints)
    try await remote.setLocalDescription(answer)
    try await peer.setRemoteDescription(answer)

    // A nil track alone does not silence the initial sendRecv stream.
    // Check negotiated state before the first call to updateTalkback.
    XCTAssertEqual(audio.sender.parameters.encodings.map(\.isActive), [false])

    // No ICE candidates are exchanged, so start playout without waiting for media.
    let device = factory.audioDeviceModule
    if !device.isPlayoutInitialized { XCTAssertEqual(device.initPlayout(), 0) }
    if !device.isPlaying { XCTAssertEqual(device.startPlayout(), 0) }
    defer { _ = device.stopPlayout() }

    CameraCall.updateTalkback(sender: audio.sender, microphone: nil, enabled: false)
    XCTAssertNil(audio.sender.track)
    for speaking in [true, false, false, true] {
      CameraCall.updateTalkback(sender: audio.sender, microphone: microphone, enabled: speaking)
      XCTAssertEqual(audio.sender.track?.trackId, speaking ? microphone.trackId : nil)
      XCTAssertEqual(microphone.isEnabled, speaking)
      XCTAssertEqual(audio.sender.parameters.encodings.map(\.isActive), [speaking])
      XCTAssertEqual(audio.receiver.track?.trackId, visitor.trackId)
      XCTAssertTrue(visitor.isEnabled)
      XCTAssertTrue(device.isPlaying)
      // Stopping recording while playing restarts the shared iOS audio unit.
      XCTAssertTrue(device.isRecording)
    }
  }

  @MainActor
  func testHomeAssistantScriptIconSurvivesDiscoveryAndLocalOverrides() throws {
    let actions = HAAction.discover(states: [
      ["entity_id": "script.message", "attributes": ["icon": "mdi:bullhorn"]]
    ])
    let data = try JSONEncoder().encode(actions)
    let script = try XCTUnwrap(JSONDecoder().decode([HAAction].self, from: data).first)
    XCTAssertEqual(script.flutterValue["mdiGlyph"] as? String, "\u{f00e6}")
    let image = try XCTUnwrap(CameraCallViewController.actionImage(for: script, override: nil))
    XCTAssertFalse(image.isSymbolImage)
    XCTAssertTrue(CameraCallViewController.actionImage(for: script, override: "bell")?.isSymbolImage == true)
    let unknown = HAAction(entityId: "script.other", name: "Other", supportsOpen: false, homeIcon: "mdi:unknown-icon")
    XCTAssertTrue(CameraCallViewController.actionImage(for: unknown, override: nil)?.isSymbolImage == true)
  }

  func testSharedScriptReceivesTheDoorbellOfEachCall() {
    let script = HAAction(entityId: "script.play_message", name: "Play message", supportsOpen: false)
    XCTAssertEqual(script.service.domain, "script")
    XCTAssertEqual(script.service.name, "turn_on")
    for (camera, name) in [("camera.front", "Front"), ("camera.back", "Back")] {
      let bell = Doorbell(camera: camera, name: name, triggers: [])
      let data = script.serviceData(for: bell)
      XCTAssertEqual(data["entity_id"] as? String, script.entityId)
      XCTAssertEqual(data["variables"] as? [String: String], ["camera_entity_id": camera, "doorbell_name": name])
    }
  }

  func testAutomationActionTogglesEvenWhenDisabled() throws {
    let actions = HAAction.discover(states: [
      ["entity_id": "automation.porch_lights", "state": "off", "attributes": ["friendly_name": "Porch lights"]]
    ])
    let action = try XCTUnwrap(actions.first)
    XCTAssertEqual(action.name, "Porch lights")
    XCTAssertEqual(action.service.domain, "automation")
    XCTAssertEqual(action.service.name, "toggle")
    let bell = Doorbell(camera: "camera.front", name: "Front", triggers: [])
    XCTAssertEqual(action.serviceData(for: bell) as? [String: String], ["entity_id": action.entityId])
  }

  func testCallStringsUseBundledCatalogAndPreserveDynamicValues() {
    XCTAssertNotEqual(localized("nativeJoinCall"), "nativeJoinCall")
    let name = "Lumière 100% · %@"
    let message = localized("iosActionFailed", name, "HTTP 403")
    XCTAssertTrue(message.contains(name))
    XCTAssertTrue(message.contains("HTTP 403"))
  }

  func testUserMessagesKeepRecoveryInstructionsAndHideRawErrorDetails() {
    let diagnostic = NSError(domain: "Test", code: 1, userInfo: [NSLocalizedDescriptionKey: "Private URL"])
    let cameraFailure = localized("nativeCameraFailed")
    XCTAssertEqual(userMessage(for: diagnostic, fallback: cameraFailure), cameraFailure)
    XCTAssertEqual(userMessage(for: HAHTTPError(status: 403)), localized("nativeHttpError", "403"))
    XCTAssertTrue(userMessage(for: HAHTTPError(status: 403)).contains("403"))
    XCTAssertEqual(userMessage(for: HAAuthRejectedError()), localized("nativeSignInAgain"))
    XCTAssertEqual(userMessage(for: URLError(.notConnectedToInternet)), localized("nativeReachFailed"))
  }

  func testPermissionExplanationsAreBundled() {
    for key in ["NSLocalNetworkUsageDescription", "NSCameraUsageDescription", "NSMicrophoneUsageDescription"] {
      let explanation = Bundle.main.localizedString(forKey: key, value: nil, table: "InfoPlist")
      XCTAssertNotEqual(explanation, key)
      XCTAssertFalse(explanation.isEmpty)
    }
  }

  func testJoinActionOpensAppFromAnsweredNotification() async throws {
    let categories = await UNUserNotificationCenter.current().notificationCategories()
    let category = try XCTUnwrap(categories.first { $0.identifier == "doorbell_answered" })
    let join = try XCTUnwrap(category.actions.first { $0.identifier == "doorbell_join" })
    XCTAssertEqual(join.title, localized("nativeJoinCall"))
    XCTAssertTrue(join.options.contains(.foreground))
  }

  func testTestRingAndMalformedIDHaveNoClaim() {
    XCTAssertNil(CallClaim(ringID: nil, id: UUID()))
    XCTAssertNil(CallClaim(ringID: "invalid", id: UUID()))
  }

  func testPickupAndLeaveRequireConfirmation() throws {
    var claim = try XCTUnwrap(CallClaim(ringID: ring, id: UUID()))
    let id = claim.callID
    claim.answer()
    XCTAssertEqual(claim.resolve(ring: "old", owner: "another", participants: ["another"], left: []), .ignore)
    XCTAssertEqual(claim.resolve(ring: ring, owner: id, participants: [id], left: []), .connected)
    XCTAssertEqual(claim.finish(), .leave)
    XCTAssertEqual(claim.request, "leave")
    XCTAssertEqual(claim.resolve(ring: ring, owner: id, participants: [id], left: []), .ignore)
    XCTAssertEqual(claim.resolve(ring: ring, owner: id, participants: ["guest"], left: [id]), .left)
    XCTAssertEqual(claim.finish(), .ignore)
  }

  func testHangupBeforeConfirmation() throws {
    var claim = try XCTUnwrap(CallClaim(ringID: ring, id: UUID()))
    let id = claim.callID
    claim.answer()
    XCTAssertEqual(claim.finish(), .ignore)
    XCTAssertEqual(claim.resolve(ring: ring, owner: id, participants: [id], left: []), .leave)
    XCTAssertEqual(claim.resolve(ring: ring, owner: id, participants: [], left: [id]), .left)
  }

  func testAnsweredElsewhereDoesNotDeclineOrEnd() throws {
    for pickup in [false, true] {
      var claim = try XCTUnwrap(CallClaim(ringID: ring, id: UUID()))
      if pickup { claim.answer() }
      XCTAssertEqual(claim.resolve(ring: ring, owner: "another", participants: ["another"], left: []), .elsewhere)
      XCTAssertEqual(claim.finish(), .ignore)
    }
    var local = try XCTUnwrap(CallClaim(ringID: ring, id: UUID()))
    XCTAssertEqual(local.finish(), .declined)
    XCTAssertEqual(local.finish(), .ignore)
  }

  func testJoinWaitsForMembershipAndLeavesIndependently() throws {
    var join = try XCTUnwrap(CallClaim(ringID: ring, id: UUID(), joining: true))
    let id = join.callID
    XCTAssertEqual(join.request, "join")
    XCTAssertEqual(join.resolve(ring: ring, owner: "one", participants: ["one"], left: []), .ignore)
    XCTAssertEqual(join.resolve(ring: ring, owner: "one", participants: ["one", id], left: []), .joined)
    XCTAssertEqual(join.finish(), .leave)
    XCTAssertEqual(join.resolve(ring: ring, owner: "one", participants: [], left: ["one", id]), .left)
  }

  func testCancelledJoinDoesNotOpenMediaOrDecline() throws {
    var join = try XCTUnwrap(CallClaim(ringID: ring, id: UUID(), joining: true))
    let id = join.callID
    XCTAssertEqual(join.finish(), .leave)
    XCTAssertEqual(join.resolve(ring: ring, owner: "one", participants: ["one", id], left: []), .ignore)
    XCTAssertEqual(join.resolve(ring: ring, owner: "one", participants: ["one"], left: [id]), .left)
  }

  func testStaleJoinIsRejected() throws {
    var join = try XCTUnwrap(CallClaim(ringID: ring, id: UUID(), joining: true))
    XCTAssertEqual(join.resolve(ring: ring, owner: "one", participants: [], left: ["one"]), .expired)
    XCTAssertEqual(join.finish(), .ignore)
  }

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

  @MainActor
  func testFreshInstallClearsStaleKeychainCredentials() {
    let suite = "nl.niek.doorbellcompanion.test.\(UUID().uuidString)"
    let defaults = UserDefaults(suiteName: suite)!
    defer { defaults.removePersistentDomain(forName: suite) }

    var stored: HACredentials? = HACredentials(
      url: URL(string: "https://ha.example.com")!,
      clientID: "https://relay.example.com/ios",
      refreshToken: "stale-refresh",
      accessToken: "stale-access",
      expiration: Date().addingTimeInterval(1800)
    )
    var deleted = false

    let home = HomeAssistant(
      defaults: defaults,
      loadStoredCredentials: { stored },
      saveStoredCredentials: { stored = $0 },
      deleteStoredCredentials: {
        deleted = true
        stored = nil
      }
    )

    XCTAssertTrue(deleted)
    XCTAssertNil(stored)
    XCTAssertNil(home.url)
    XCTAssertNotNil(defaults.string(forKey: "device_id"))
  }

  @MainActor
  func testFreshInstallRetriesKeychainResetAfterDeletionFailure() {
    let suite = "nl.niek.doorbellcompanion.test.\(UUID().uuidString)"
    let defaults = UserDefaults(suiteName: suite)!
    defer { defaults.removePersistentDomain(forName: suite) }

    var stored: HACredentials? = HACredentials(
      url: URL(string: "https://ha.example.com")!,
      clientID: "https://relay.example.com/ios",
      refreshToken: "stale-refresh",
      accessToken: "stale-access",
      expiration: Date().addingTimeInterval(1800)
    )
    var failDelete = true
    var deleteAttempts = 0

    let firstLaunch = HomeAssistant(
      defaults: defaults,
      loadStoredCredentials: { stored },
      saveStoredCredentials: { stored = $0 },
      deleteStoredCredentials: {
        deleteAttempts += 1
        if failDelete { throw DoorbellCompanionError("Keychain unavailable") }
        stored = nil
      }
    )

    XCTAssertEqual(deleteAttempts, 1)
    XCTAssertNil(firstLaunch.url)
    XCTAssertNil(defaults.string(forKey: "device_id"))
    XCTAssertNotNil(stored)

    failDelete = false
    let secondLaunch = HomeAssistant(
      defaults: defaults,
      loadStoredCredentials: { stored },
      saveStoredCredentials: { stored = $0 },
      deleteStoredCredentials: {
        deleteAttempts += 1
        if failDelete { throw DoorbellCompanionError("Keychain unavailable") }
        stored = nil
      }
    )

    XCTAssertEqual(deleteAttempts, 2)
    XCTAssertNil(secondLaunch.url)
    XCTAssertNil(stored)
    XCTAssertNotNil(defaults.string(forKey: "device_id"))
  }

  @MainActor
  func testExistingInstallPreservesKeychainCredentials() {
    let suite = "nl.niek.doorbellcompanion.test.\(UUID().uuidString)"
    let defaults = UserDefaults(suiteName: suite)!
    defer { defaults.removePersistentDomain(forName: suite) }
    defaults.set("existing12345", forKey: "device_id")

    let expectedURL = URL(string: "https://ha.example.com")!
    var stored: HACredentials? = HACredentials(
      url: expectedURL,
      clientID: "https://relay.example.com/ios",
      refreshToken: "valid-refresh",
      accessToken: "valid-access",
      expiration: Date().addingTimeInterval(1800)
    )
    var deleted = false

    let home = HomeAssistant(
      defaults: defaults,
      loadStoredCredentials: { stored },
      saveStoredCredentials: { stored = $0 },
      deleteStoredCredentials: {
        deleted = true
        stored = nil
      }
    )

    XCTAssertFalse(deleted)
    XCTAssertEqual(home.url, expectedURL)
  }

  @MainActor
  func testDisconnectRetiresRegistrationWhenRefreshTokenIsRejected() async throws {
    let suite = "nl.niek.doorbellcompanion.test.\(UUID().uuidString)"
    let defaults = UserDefaults(suiteName: suite)!
    defer { defaults.removePersistentDomain(forName: suite) }
    defaults.set("existing12345", forKey: "device_id")
    defaults.set("webhook-123", forKey: "registration")
    defaults.set(URL(string: "https://local.example.com"), forKey: "local_url")

    let haURL = URL(string: "https://ha.example.com")!
    var stored: HACredentials? = HACredentials(
      url: haURL,
      clientID: "https://relay.example.com/ios",
      refreshToken: "revoked-refresh",
      accessToken: "expired-access",
      expiration: Date().addingTimeInterval(-60)
    )
    // HA has revoked the session, but the registration webhook still accepts requests.
    let log = RequestLog()
    let session = StubURLProtocol.makeSession { request in
      let body = log.record(request)
      switch request.url?.path {
      case "/auth/token": return stubReply(request, 400, #"{"error":"invalid_grant"}"#)
      case "/api/webhook/webhook-123": return registrationWebhookReply(request, body)
      default:
        XCTFail("Unexpected request to \(request.url?.path ?? "")")
        return stubReply(request, 404, "{}")
      }
    }

    let home = HomeAssistant(
      defaults: defaults,
      session: session,
      loadStoredCredentials: { stored },
      saveStoredCredentials: { stored = $0 },
      deleteStoredCredentials: { stored = nil }
    )
    XCTAssertEqual(home.url, haURL)

    let notice = try await home.disconnect()

    XCTAssertEqual(notice, localized("nativeRemovableEntry", home.name))
    let webhook = log.requests.filter { $0.path == "/api/webhook/webhook-123" }
    XCTAssertEqual(webhook.map(\.type), ["register_sensor", "update_registration"])
    XCTAssertEqual(webhook.first?.host, "local.example.com")
    let subscription = (webhook.first?.data?["attributes"] as? [String: Any])?["doorbell_companion_subscription"]
    XCTAssertEqual(((subscription as? [String: Any])?["doorbells"] as? [String: Any])?.count, 0)
    XCTAssertEqual((webhook.last?.data?["app_data"] as? [String: Any])?.count, 0)
    XCTAssertNil(stored)
    XCTAssertNil(home.url)
    XCTAssertNil(defaults.string(forKey: "registration"))
    XCTAssertNil(defaults.url(forKey: "local_url"))
  }

  @MainActor
  func testDisconnectWarnsWhenRevokedRegistrationCannotBeCleared() async throws {
    let suite = "nl.niek.doorbellcompanion.test.\(UUID().uuidString)"
    let defaults = UserDefaults(suiteName: suite)!
    defer { defaults.removePersistentDomain(forName: suite) }
    defaults.set("existing12345", forKey: "device_id")
    defaults.set("webhook-123", forKey: "registration")
    defaults.set(URL(string: "https://local.example.com"), forKey: "local_url")

    var stored: HACredentials? = HACredentials(
      url: URL(string: "https://ha.example.com")!,
      clientID: "https://relay.example.com/ios",
      refreshToken: "revoked-refresh",
      accessToken: "expired-access",
      expiration: Date().addingTimeInterval(-60)
    )
    // An unknown webhook gets an empty 200 from HA, which must not count as a confirmed cleanup.
    let log = RequestLog()
    let session = StubURLProtocol.makeSession { request in
      log.record(request)
      if request.url?.path == "/auth/token" { return stubReply(request, 400, #"{"error":"invalid_grant"}"#) }
      return stubReply(request, 200, "")
    }

    let home = HomeAssistant(
      defaults: defaults,
      session: session,
      loadStoredCredentials: { stored },
      saveStoredCredentials: { stored = $0 },
      deleteStoredCredentials: { stored = nil }
    )

    let notice = try await home.disconnect()

    XCTAssertEqual(notice, localized("nativeStillRegistered", home.name))
    let tried = log.requests.filter { $0.path == "/api/webhook/webhook-123" }.map(\.host)
    XCTAssertEqual(Set(tried), ["local.example.com", "ha.example.com"])
    XCTAssertNil(stored)
    XCTAssertNil(defaults.string(forKey: "registration"))
  }

  @MainActor
  func testStandardUserDisconnectRetiresWithoutTheAdminDelete() async throws {
    let suite = "nl.niek.doorbellcompanion.test.\(UUID().uuidString)"
    let defaults = UserDefaults(suiteName: suite)!
    defer { defaults.removePersistentDomain(forName: suite) }
    defaults.set("existing12345", forKey: "device_id")
    defaults.set("webhook-123", forKey: "registration")
    defaults.set(false, forKey: "is_admin")

    var stored: HACredentials? = HACredentials(
      url: URL(string: "https://ha.example.com")!,
      clientID: "https://relay.example.com/ios",
      refreshToken: "refresh",
      accessToken: "access",
      expiration: Date().addingTimeInterval(1800)
    )
    let log = RequestLog()
    let session = StubURLProtocol.makeSession { request in
      let body = log.record(request)
      switch request.url?.path {
      case "/auth/token": return stubReply(request, 200, #"{"access_token":"fresh","expires_in":1800}"#)
      case "/api/", "/api": return stubReply(request, 200, #"{"message":"API running."}"#)
      case "/api/webhook/webhook-123": return registrationWebhookReply(request, body)
      case "/auth/revoke": return stubReply(request, 200, "")
      default:
        XCTFail("Unexpected request to \(request.url?.path ?? "")")
        return stubReply(request, 401, "{}")
      }
    }

    let home = HomeAssistant(
      defaults: defaults,
      session: session,
      loadStoredCredentials: { stored },
      saveStoredCredentials: { stored = $0 },
      deleteStoredCredentials: { stored = nil }
    )

    let notice = try await home.disconnect()

    XCTAssertEqual(notice, localized("nativeRemovableEntry", home.name))
    XCTAssertFalse(log.requests.contains { $0.path.contains("config_entries") })
    XCTAssertEqual(log.requests.filter { $0.path == "/api/webhook/webhook-123" }.map(\.type),
                   ["register_sensor", "update_registration"])
    XCTAssertNil(stored)
  }

  @MainActor
  func testRevokedDisconnectNeverSendsTheWebhookToAnUnverifiedLocalEndpoint() async throws {
    let suite = "nl.niek.doorbellcompanion.test.\(UUID().uuidString)"
    let defaults = UserDefaults(suiteName: suite)!
    defer { defaults.removePersistentDomain(forName: suite) }
    defaults.set("existing12345", forKey: "device_id")
    defaults.set("webhook-123", forKey: "registration")
    // Plain HTTP on the LAN with no instance ID to check it against.
    defaults.set(URL(string: "http://10.0.0.5:8123"), forKey: "local_url")

    var stored: HACredentials? = HACredentials(
      url: URL(string: "https://ha.example.com")!,
      clientID: "https://relay.example.com/ios",
      refreshToken: "revoked-refresh",
      accessToken: "expired-access",
      expiration: Date().addingTimeInterval(-60)
    )
    let log = RequestLog()
    let session = StubURLProtocol.makeSession { request in
      log.record(request)
      if request.url?.path == "/auth/token" { return stubReply(request, 400, #"{"error":"invalid_grant"}"#) }
      return stubReply(request, 200, "")
    }

    let home = HomeAssistant(
      defaults: defaults,
      session: session,
      loadStoredCredentials: { stored },
      saveStoredCredentials: { stored = $0 },
      deleteStoredCredentials: { stored = nil }
    )

    let notice = try await home.disconnect()

    XCTAssertEqual(notice, localized("nativeStillRegistered", home.name))
    XCTAssertFalse(log.requests.contains { $0.host == "10.0.0.5" })
    XCTAssertNil(stored)
  }

  @MainActor
  func testStandardUserDisconnectWarnsWhenCleanupIsNotConfirmed() async throws {
    let suite = "nl.niek.doorbellcompanion.test.\(UUID().uuidString)"
    let defaults = UserDefaults(suiteName: suite)!
    defer { defaults.removePersistentDomain(forName: suite) }
    defaults.set("existing12345", forKey: "device_id")
    defaults.set("webhook-123", forKey: "registration")
    defaults.set(false, forKey: "is_admin")

    var stored: HACredentials? = HACredentials(
      url: URL(string: "https://ha.example.com")!,
      clientID: "https://relay.example.com/ios",
      refreshToken: "refresh",
      accessToken: "access",
      expiration: Date().addingTimeInterval(1800)
    )
    let log = RequestLog()
    let session = StubURLProtocol.makeSession { request in
      log.record(request)
      switch request.url?.path {
      case "/auth/token": return stubReply(request, 200, #"{"access_token":"fresh","expires_in":1800}"#)
      case "/api/", "/api": return stubReply(request, 200, #"{"message":"API running."}"#)
      // HA accepted the sensor update but the registration still has a push target.
      case "/api/webhook/webhook-123": return stubReply(request, 200, #"{"success":true,"app_data":{"push_url":"x"}}"#)
      case "/auth/revoke": return stubReply(request, 200, "")
      default:
        XCTFail("Unexpected request to \(request.url?.path ?? "")")
        return stubReply(request, 401, "{}")
      }
    }

    let home = HomeAssistant(
      defaults: defaults,
      session: session,
      loadStoredCredentials: { stored },
      saveStoredCredentials: { stored = $0 },
      deleteStoredCredentials: { stored = nil }
    )

    let notice = try await home.disconnect()

    XCTAssertEqual(notice, localized("nativeStillRegistered", home.name))
    XCTAssertTrue(log.requests.contains { $0.path == "/auth/revoke" })
    XCTAssertNil(stored)
  }

  @MainActor
  func testRetriedDisconnectKeepsTheCleanupWarning() async throws {
    let suite = "nl.niek.doorbellcompanion.test.\(UUID().uuidString)"
    let defaults = UserDefaults(suiteName: suite)!
    defer { defaults.removePersistentDomain(forName: suite) }
    defaults.set("existing12345", forKey: "device_id")
    defaults.set("webhook-123", forKey: "registration")
    defaults.set(false, forKey: "is_admin")

    var stored: HACredentials? = HACredentials(
      url: URL(string: "https://ha.example.com")!,
      clientID: "https://relay.example.com/ios",
      refreshToken: "refresh",
      accessToken: "access",
      expiration: Date().addingTimeInterval(1800)
    )
    let log = RequestLog()
    let session = StubURLProtocol.makeSession { request in
      log.record(request)
      switch request.url?.path {
      case "/auth/token": return stubReply(request, 200, #"{"access_token":"fresh","expires_in":1800}"#)
      case "/api/", "/api": return stubReply(request, 200, #"{"message":"API running."}"#)
      // The push settings stay in place, so the cleanup is never confirmed.
      case "/api/webhook/webhook-123": return stubReply(request, 200, #"{"success":true,"app_data":{"push_url":"x"}}"#)
      case "/auth/revoke":
        let revokes = log.requests.filter { $0.path == "/auth/revoke" }.count
        return stubReply(request, revokes == 1 ? 503 : 200, "")
      default:
        XCTFail("Unexpected request to \(request.url?.path ?? "")")
        return stubReply(request, 401, "{}")
      }
    }

    let home = HomeAssistant(
      defaults: defaults,
      session: session,
      loadStoredCredentials: { stored },
      saveStoredCredentials: { stored = $0 },
      deleteStoredCredentials: { stored = nil }
    )

    do {
      _ = try await home.disconnect()
      XCTFail("The first Disconnect should fail when revoking the session fails")
    } catch {}
    XCTAssertNotNil(stored?.pendingRevocation)
    XCTAssertEqual(stored?.pendingOutcome, .stillRegistered)

    let webhookRequests = log.requests.filter { $0.path == "/api/webhook/webhook-123" }.count
    let notice = try await home.disconnect()

    XCTAssertEqual(notice, localized("nativeStillRegistered", home.name))
    // The retry goes straight to revoking the session.
    XCTAssertEqual(log.requests.filter { $0.path == "/api/webhook/webhook-123" }.count, webhookRequests)
    XCTAssertNil(stored)
  }

  @MainActor
  func testExistingAdminUpgradeInstallsTheCallScriptOnce() async throws {
    let suite = "nl.niek.doorbellcompanion.test.\(UUID().uuidString)"
    let defaults = UserDefaults(suiteName: suite)!
    defer { defaults.removePersistentDomain(forName: suite) }
    let bells = [Doorbell(camera: "camera.front", name: "Front", triggers: ["binary_sensor.front"])]
    defaults.set(try JSONEncoder().encode(bells), forKey: "doorbells")
    defaults.set("existing12345", forKey: "device_id")
    defaults.set("webhook-123", forKey: "registration")
    defaults.set("push", forKey: "registered_push_token")
    defaults.set("instance", forKey: "instance_id")
    defaults.set(true, forKey: "is_admin")
    // The previous version never saved the user ID. What it saved after its last sync: same doorbells and push token.
    let encoder = JSONEncoder()
    encoder.outputFormatting = .sortedKeys
    defaults.set(try Data("shared-calls-v2:".utf8) + encoder.encode(bells), forKey: "synced_doorbell_subscription")

    var stored: HACredentials? = HACredentials(
      url: URL(string: "https://ha.example.com")!,
      clientID: "https://relay.example.com/ios",
      refreshToken: "refresh",
      accessToken: "access",
      expiration: Date().addingTimeInterval(1800)
    )
    let log = RequestLog()
    let session = StubURLProtocol.makeSession { request in
      log.record(request)
      switch (request.httpMethod ?? "GET", request.url?.path ?? "") {
      case (_, "/api/"), (_, "/api"): return stubReply(request, 200, #"{"message":"API running."}"#)
      case ("GET", let path) where path.hasPrefix("/api/config/"):
        // After the first save, HA has our script.
        if path.hasPrefix("/api/config/script/"),
           log.requests.contains(where: { $0.method == "POST" && $0.path.hasPrefix("/api/config/script/") }) {
          return stubReply(request, 200, "{\"sequence\":[],\"description\":\"doorbell_companion_script: \(CallScript.version)\"}")
        }
        return stubReply(request, 400, #"{"message":"Resource not found"}"#)
      case ("POST", let path) where path.hasPrefix("/api/config/"): return stubReply(request, 200, #"{"result":"ok"}"#)
      case ("POST", "/api/webhook/webhook-123"): return stubReply(request, 201, #"{"success":true}"#)
      default:
        XCTFail("Unexpected request to \(request.url?.path ?? "")")
        return stubReply(request, 404, "{}")
      }
    }

    let home = HomeAssistant(
      defaults: defaults,
      session: session,
      loadStoredCredentials: { stored },
      saveStoredCredentials: { stored = $0 },
      deleteStoredCredentials: { stored = nil }
    )
    func subscription() -> JSON? {
      let sensor = log.requests.last { $0.type == "register_sensor" }
      return (sensor?.data?["attributes"] as? JSON)?["doorbell_companion_subscription"] as? JSON
    }

    // Push setup can run before discovery has saved the user ID: it must not be cached as done.
    try await home.setupPush(token: "push")
    XCTAssertNotNil(subscription())
    XCTAssertNil(subscription()?["user_id"])
    XCTAssertNil(defaults.data(forKey: "synced_doorbell_subscription"))

    // Discovery saves the user ID and syncs again.
    defaults.set("user-1", forKey: "user_id")
    try await home.setupPush(token: "push")

    let script = log.requests.filter { $0.method == "POST" && $0.path == "/api/config/script/config/doorbell_companion_call" }
    XCTAssertEqual(script.count, 1)
    XCTAssertEqual(CallScript.version(in: script.first?.body?["description"] as? String), CallScript.version)
    XCTAssertNil(script.first?.body?["variables"])
    XCTAssertEqual(subscription()?["user_id"] as? String, "user-1")
    XCTAssertTrue(home.hasCallScript)

    // The next sync has nothing to do.
    let before = log.requests.count
    try await home.setupPush(token: "push")
    XCTAssertEqual(log.requests.count, before)
  }

  func testCallScriptMarkerKeepsOtherScripts() {
    XCTAssertEqual(CallScript.install(existingMarker: nil, exists: false), .write)
    XCTAssertEqual(CallScript.install(existingMarker: 1, exists: true), .write)
    XCTAssertEqual(CallScript.install(existingMarker: CallScript.version, exists: true), .keepOurs)
    XCTAssertEqual(CallScript.install(existingMarker: CallScript.version + 1, exists: true), .keepOurs)
    XCTAssertEqual(CallScript.install(existingMarker: nil, exists: true), .leaveAlone)
    XCTAssertEqual(CallScript.version(in: "Lets phones signal calls. doorbell_companion_script: 3"), 3)
    XCTAssertEqual(CallScript.version(in: "doorbell_companion_script:12 and more text"), 12)
    // Someone else's script under the same ID has no marker, so phones never call it.
    XCTAssertNil(CallScript.version(in: "Turns on the porch light"))
    XCTAssertNil(CallScript.version(in: nil))
    XCTAssertNil(CallScript.version(in: "my_doorbell_companion_script: 3"))
    let services: JSON = ["script": ["doorbell_companion_call": ["description": "x doorbell_companion_script: 3"]]]
    XCTAssertEqual(CallScript.version(services: services), 3)
    XCTAssertNil(CallScript.version(services: ["script": ["doorbell_companion_call": ["description": "Porch light"]]]))
    XCTAssertTrue(CallScript.compatible(version: CallScript.version))
    XCTAssertTrue(CallScript.compatible(version: CallScript.version + 1))
    XCTAssertFalse(CallScript.compatible(version: 2))
    XCTAssertFalse(CallScript.compatible(version: nil))
  }

  func testOnlyARepliedStateForThisRingIsValid() {
    XCTAssertTrue(CallScript.validState(ring: "r1", reply: ["ring_id": "r1", "call_id": "a", "participants": ["a"], "left": []]))
    // Only {"status": "ok"}, another ring, no owner or lists with other values.
    XCTAssertFalse(CallScript.validState(ring: "r1", reply: ["status": "ok"]))
    XCTAssertFalse(CallScript.validState(ring: "r1", reply: nil))
    XCTAssertFalse(CallScript.validState(ring: "r1", reply: ["ring_id": "r2", "call_id": "a", "participants": ["a"], "left": []]))
    XCTAssertFalse(CallScript.validState(ring: "r1", reply: ["ring_id": "r1", "call_id": "", "participants": ["a"], "left": []]))
    XCTAssertFalse(CallScript.validState(ring: "r1", reply: ["ring_id": "r1", "call_id": "a", "participants": ["a", 1], "left": []]))
    XCTAssertFalse(CallScript.validState(ring: "r1", reply: ["ring_id": "r1", "call_id": "a", "participants": ["a"]]))
  }

  func testFailedScriptCheckRetriesInsteadOfStoppingTheCall() async throws {
    struct Timeout: Error {}
    // A timeout from /api/services reaches the call's retry loop instead of ending the ring.
    do {
      _ = try await CallScript.useScript(cached: false, isAdmin: false) { throw Timeout() }
      XCTFail("A failed check should throw so the call retries it")
    } catch is Timeout {}
    // Home Assistant confirmed the script is missing or incompatible.
    let confirmedMissing = try await CallScript.useScript(cached: false, isAdmin: false) { false }
    XCTAssertFalse(confirmedMissing)
    let compatible = try await CallScript.useScript(cached: false, isAdmin: false) { true }
    XCTAssertTrue(compatible)
    // A cached marker, or an admin's event fallback, needs no check.
    let cached = try await CallScript.useScript(cached: true, isAdmin: false) { throw Timeout() }
    XCTAssertTrue(cached)
    let admin = try await CallScript.useScript(cached: false, isAdmin: true) { throw Timeout() }
    XCTAssertFalse(admin)
  }

  func testOkRepliesWithoutACallStateStopWithoutResettingTimeouts() {
    var replies = ScriptReplies(maxTimeouts: 1)
    replies.reserve(1, action: "check")
    XCTAssertEqual(replies.reply(id: 1, success: true, errorCode: nil, status: "timeout", validState: false), .resend)
    // Five {"status": "ok"} replies used to reset the count and send a check each time.
    replies.reserve(2, action: "check")
    XCTAssertEqual(replies.reply(id: 2, success: true, errorCode: nil, status: "ok", validState: false), .stop)
    replies.reserve(3, action: "check")
    XCTAssertEqual(replies.reply(id: 3, success: true, errorCode: nil, status: "timeout", validState: false), .stop)
  }

  func testQuickHangUpSendsAnswerThenOneLeave() throws {
    var replies = ScriptReplies()
    var claim = try XCTUnwrap(CallClaim(ringID: "r20261223000000000000100001", id: UUID()))
    var sent: [String] = []
    var nextID = 0
    func send() {
      guard let action = claim.request, !replies.isPending(action) else { return }
      nextID += 1
      replies.reserve(nextID, action: action)
      sent.append(action)
    }

    claim.answer()
    send()
    // Hung up before HA confirmed the pickup: wait for the confirmation.
    XCTAssertEqual(claim.finish(), .ignore)
    // The reply can come back before the send returns; the ID is already recorded.
    XCTAssertEqual(replies.reply(id: 1, success: true, errorCode: nil, status: "ok", validState: true), .resolve)
    XCTAssertEqual(claim.resolve(ring: claim.ringID, owner: claim.callID, participants: [claim.callID], left: []), .leave)
    send()
    if replies.isEmpty { send() } // The reply handler asks again only when nothing is outstanding.
    XCTAssertEqual(sent, ["answer", "leave"])
  }

  func testScriptRepliesStopOnInvalidAndBoundTimeouts() {
    var replies = ScriptReplies(maxTimeouts: 3)
    replies.reserve(1, action: "check")
    XCTAssertEqual(replies.reply(id: 1, success: true, errorCode: nil, status: "invalid", validState: false), .stop)
    replies.reserve(2, action: "check")
    XCTAssertEqual(replies.reply(id: 2, success: true, errorCode: nil, status: nil, validState: false), .stop)

    let outcomes = (3...6).map { id -> ScriptReplies.Next? in
      replies.reserve(id, action: "check")
      return replies.reply(id: id, success: true, errorCode: nil, status: "timeout", validState: false)
    }
    XCTAssertEqual(outcomes, [.resend, .resend, .resend, .stop])
  }

  func testOverlappingNotFoundRepliesFallBackOnceAndLateRepliesAreIgnored() {
    var replies = ScriptReplies()
    replies.reserve(1, action: "check")
    replies.reserve(2, action: "answer")
    XCTAssertEqual(replies.reply(id: 1, success: false, errorCode: "not_found", status: nil, validState: false), .fallback)
    // The second not_found must not close the fallback before the answer goes out.
    XCTAssertEqual(replies.reply(id: 2, success: false, errorCode: "not_found", status: nil, validState: false), .ignore)

    replies.reserve(3, action: "check")
    replies.reset() // A new WebSocket.
    XCTAssertNil(replies.reply(id: 3, success: true, errorCode: nil, status: "ok", validState: true))
  }

  func testRegistrationCleanupChecksHomeAssistantReplies() {
    XCTAssertEqual(RegistrationCleanup.plan(isAdmin: false, hasWebhook: true), .retire)
    XCTAssertEqual(RegistrationCleanup.plan(isAdmin: false, hasWebhook: false), .nothing)
    XCTAssertEqual(RegistrationCleanup.plan(isAdmin: true, hasWebhook: true), .deleteEntry)
    XCTAssertEqual(RegistrationCleanup.plan(isAdmin: nil, hasWebhook: true), .deleteEntry)

    XCTAssertTrue(RegistrationCleanup.sensorCleared(Data(#"{"success":true}"#.utf8)))
    XCTAssertFalse(RegistrationCleanup.sensorCleared(Data()))

    let app = "nl.example.app"
    XCTAssertTrue(RegistrationCleanup.registrationRetired(Data(#"{"app_id":"nl.example.app","app_data":{}}"#.utf8), appID: app))
    XCTAssertFalse(RegistrationCleanup.registrationRetired(
      Data(#"{"app_id":"nl.example.app","app_data":{"push_url":"https://relay"}}"#.utf8), appID: app))
    XCTAssertFalse(RegistrationCleanup.registrationRetired(Data(#"{"app_id":"other","app_data":{}}"#.utf8), appID: app))
    XCTAssertFalse(RegistrationCleanup.registrationRetired(Data(), appID: app))
  }

  @MainActor
  func testDisconnectThrowsWhenUnreachableUnlessForceLocal() async throws {
    let suite = "nl.niek.doorbellcompanion.test.\(UUID().uuidString)"
    let defaults = UserDefaults(suiteName: suite)!
    defer { defaults.removePersistentDomain(forName: suite) }
    defaults.set("existing12345", forKey: "device_id")

    let haURL = URL(string: "https://ha.example.com")!
    var stored: HACredentials? = HACredentials(
      url: haURL,
      clientID: "https://relay.example.com/ios",
      refreshToken: "refresh",
      accessToken: "access",
      expiration: Date().addingTimeInterval(1800)
    )
    let session = StubURLProtocol.makeSession { _ in
      throw URLError(.cannotConnectToHost)
    }

    let home = HomeAssistant(
      defaults: defaults,
      session: session,
      loadStoredCredentials: { stored },
      saveStoredCredentials: { stored = $0 },
      deleteStoredCredentials: { stored = nil }
    )

    do {
      try await home.disconnect()
      XCTFail("Expected disconnect to throw when Home Assistant is unreachable")
    } catch {
      XCTAssertNotNil(stored)
      XCTAssertEqual(home.url, haURL)
    }

    try await home.disconnect(forceLocal: true)
    XCTAssertNil(stored)
    XCTAssertNil(home.url)
  }
}

/// Requests seen by a stubbed session, with the webhook command type and data decoded from the body.
private final class RequestLog: @unchecked Sendable {
  struct Entry {
    let host: String
    let method: String
    let path: String
    let type: String?
    let data: [String: Any]?
    let body: [String: Any]?
  }

  private let lock = NSLock()
  private var entries: [Entry] = []

  var requests: [Entry] {
    lock.lock()
    defer { lock.unlock() }
    return entries
  }

  @discardableResult
  func record(_ request: URLRequest) -> [String: Any]? {
    let body = requestJSON(request)
    lock.lock()
    entries.append(Entry(host: request.url?.host ?? "", method: request.httpMethod ?? "GET",
                         path: request.url?.path ?? "", type: body?["type"] as? String,
                         data: body?["data"] as? [String: Any], body: body))
    lock.unlock()
    return body
  }
}

/// URLProtocol moves request bodies into a stream, so read it back for assertions.
private func requestJSON(_ request: URLRequest) -> [String: Any]? {
  var data = request.httpBody
  if data == nil, let stream = request.httpBodyStream {
    stream.open()
    defer { stream.close() }
    var collected = Data()
    var buffer = [UInt8](repeating: 0, count: 4096)
    while stream.hasBytesAvailable {
      let count = stream.read(&buffer, maxLength: buffer.count)
      if count <= 0 { break }
      collected.append(buffer, count: count)
    }
    data = collected
  }
  return data.flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }
}

private func stubReply(_ request: URLRequest, _ status: Int, _ body: String) -> (HTTPURLResponse, Data) {
  (HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil, headerFields: nil)!, Data(body.utf8))
}

/// Answers the Mobile App webhook as Home Assistant does for an existing registration.
private func registrationWebhookReply(_ request: URLRequest, _ body: [String: Any]?) -> (HTTPURLResponse, Data) {
  switch body?["type"] as? String {
  case "register_sensor":
    return stubReply(request, 201, #"{"success":true}"#)
  case "update_registration":
    let appData = (body?["data"] as? [String: Any])?["app_data"] ?? [:]
    let reply: [String: Any] = ["app_id": Bundle.main.bundleIdentifier ?? "nl.niek.doorbellcompanion", "app_data": appData]
    let data = (try? JSONSerialization.data(withJSONObject: reply)) ?? Data()
    return (HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!, data)
  default:
    XCTFail("Unexpected webhook command \(body?["type"] ?? "none")")
    return stubReply(request, 400, "{}")
  }
}

private final class StubURLProtocol: URLProtocol {
  private static let lock = NSLock()
  private static var handlers: [String: (URLRequest) throws -> (HTTPURLResponse, Data)] = [:]

  static func makeSession(handler: @escaping (URLRequest) throws -> (HTTPURLResponse, Data)) -> URLSession {
    let id = UUID().uuidString
    lock.lock()
    handlers[id] = handler
    lock.unlock()
    let config = URLSessionConfiguration.ephemeral
    config.protocolClasses = [StubURLProtocol.self]
    config.httpAdditionalHeaders = ["X-Stub-ID": id]
    return URLSession(configuration: config)
  }

  override class func canInit(with request: URLRequest) -> Bool { true }
  override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

  override func startLoading() {
    let id = request.value(forHTTPHeaderField: "X-Stub-ID") ?? ""
    Self.lock.lock()
    let handler = Self.handlers[id]
    Self.lock.unlock()
    guard let handler else {
      client?.urlProtocol(self, didFailWithError: URLError(.badURL))
      return
    }
    do {
      let (response, data) = try handler(request)
      client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
      client?.urlProtocol(self, didLoad: data)
      client?.urlProtocolDidFinishLoading(self)
    } catch {
      client?.urlProtocol(self, didFailWithError: error)
    }
  }

  override func stopLoading() {}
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
