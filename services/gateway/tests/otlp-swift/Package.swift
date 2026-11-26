// swift-tools-version:6.0
import PackageDescription

let package = Package(
  name: "BindOTLPInterop",
  platforms: [.macOS(.v12)],
  dependencies: [
    .package(url: "https://github.com/open-telemetry/opentelemetry-swift.git", exact: "2.6.0"),
    .package(url: "https://github.com/open-telemetry/opentelemetry-swift-core.git", exact: "2.6.0")
  ],
  targets: [
    .executableTarget(
      name: "ExportLogs",
      dependencies: [
        .product(name: "OpenTelemetryProtocolExporterHTTP", package: "opentelemetry-swift"),
        .product(name: "OpenTelemetryApi", package: "opentelemetry-swift-core"),
        .product(name: "OpenTelemetrySdk", package: "opentelemetry-swift-core")
      ])
  ]
)
