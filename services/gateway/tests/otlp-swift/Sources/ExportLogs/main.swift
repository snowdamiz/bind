import Foundation
import OpenTelemetryApi
import OpenTelemetryProtocolExporterCommon
import OpenTelemetryProtocolExporterHttp
import OpenTelemetrySdk

let environment = ProcessInfo.processInfo.environment
let endpoint = URL(string: environment["BIND_OTLP_URL"]!)!
let config = OtlpConfiguration(
  compression: .gzip,
  headers: [("Authorization", "Bearer \(environment["BIND_OTLP_TEST_KEY"]!)")],
  exportAsJson: false
)
let exporter = OtlpHttpLogExporter(endpoint: endpoint, config: config, envVarHeaders: nil)
let resource = Resource(attributes: [
  "service.name": .string("otlp-swift"),
  "deployment.environment.name": .string("integration"),
  "service.version": .string("swift-2.6.0")
])
let record = ReadableLogRecord(
  resource: resource,
  instrumentationScopeInfo: InstrumentationScopeInfo(name: "bind-gateway-interop"),
  timestamp: Date(),
  observedTimestamp: Date(),
  spanContext: nil,
  severity: .info,
  body: .string("swift exporter fixture@example.com"),
  attributes: ["code.file.path": .string("fixture.swift"), "code.line.number": .int(12)]
)
guard exporter.export(logRecords: [record]) == .success else {
  fatalError("Swift OTLP export failed")
}
