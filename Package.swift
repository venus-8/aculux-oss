// swift-tools-version:6.4
import PackageDescription

// Each executable embeds its own plist: server identity and local-network text in acu-server, client in acu-client.
// The relative path is resolved against the package root (swift build runs the linker there).
func plist(_ path: String) -> [LinkerSetting] {
  [.unsafeFlags(["-Xlinker", "-sectcreate", "-Xlinker", "__TEXT", "-Xlinker", "__info_plist", "-Xlinker", path])]
}

let package = Package(
  name: "acu-lux",
  platforms: [.macOS("27.3")],
  products: [
    .executable(name: "acu-server", targets: ["acu-server"]),
    .executable(name: "acu-client", targets: ["acu-client"]),
    .executable(name: "acu-testpattern", targets: ["acu-testpattern"]),
  ],
  dependencies: [
    .package(url: "https://github.com/denisitpro/shared-ios.git", from: "0.10.1"),
  ],
  targets: [
    .target(name: "CGVirtualDisplayPrivate"),
    .target(name: "AcuShared", dependencies: [.product(name: "BuildInfo", package: "shared-ios")]),
    .executableTarget(name: "acu-server", dependencies: ["AcuShared", "CGVirtualDisplayPrivate"], linkerSettings: plist("Resources/ServerInfo.plist")),
    .executableTarget(name: "acu-client", dependencies: ["AcuShared"], linkerSettings: plist("Resources/Info.plist")),
    .executableTarget(name: "acu-testpattern"),
  ],
  swiftLanguageModes: [.v5]  // Swift 6 mode rejects the global mutable state (acuLogSink, main.swift globals); no concurrency refactor yet
)
