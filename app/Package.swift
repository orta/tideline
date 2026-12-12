// swift-tools-version:5.10
import PackageDescription

let package = Package(
  name: "Tideline",
  platforms: [.macOS(.v14)],
  dependencies: [
    // Opens Signal Desktop's encrypted database (the Signal current). Zetetic's official build.
    .package(url: "https://github.com/sqlcipher/SQLCipher.swift", exact: "4.21.0")
  ],
  targets: [
    .executableTarget(
      name: "Tideline",
      dependencies: [.product(name: "SQLCipher", package: "SQLCipher.swift")],
      path: "Sources/Tideline",
      cSettings: [.define("SQLITE_HAS_CODEC")],
      swiftSettings: [.define("SQLITE_HAS_CODEC")],
      linkerSettings: [.unsafeFlags(["-Xlinker", "-rpath", "-Xlinker", "@executable_path/../Frameworks"])]
    )
  ]
)
