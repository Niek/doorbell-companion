// swift-tools-version: 5.9
import PackageDescription

let package = Package(
  name: "WebRTC",
  platforms: [.iOS(.v15)],
  products: [.library(name: "WebRTC", targets: ["WebRTC"])],
  targets: [
    .binaryTarget(
      name: "WebRTC",
      url: "https://github.com/webrtc-sdk/Specs/releases/download/150.7871.09/WebRTC.xcframework.zip",
      checksum: "c8645d0253ead3728646d9df76b733e4ace847ae91148484765aeeb40db52039"
    ),
  ]
)
