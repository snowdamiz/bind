# Swift fact sheet (iOS, macOS, server-side)

Researched 2026-11-26. Status key: **V** = verified, read on the source in this session. **U** = unverified (secondary source, search snippet, or inference). **NF** = not found.
"Sampled" = counted by grep over a HEAD tarball of the repo on 2026-11-26 (regex counts, approximate).

## 1. Logging APIs in Swift apps

| API | Facts | St. | Source |
|---|---|---|---|
| `os.Logger` | `struct Logger`, iOS 14 / macOS 11 / watchOS 7. Methods `log, trace, debug, info, notice, warning, error, critical, fault`. Takes `OSLogMessage`. Interpolated strings and objects are redacted by default. | V | https://developer.apple.com/documentation/os/logger |
| `OSLogMessage` | `@frozen struct`, iOS 14. "You don't create instances of OSLogMessage directly." So a third-party wrapper cannot build or forward one. | V | https://developer.apple.com/documentation/os/oslogmessage |
| `os_log`, `NSLog`, `syslog`, ASL | Apple DTS calls `NSLog`, `CFShow`, ASL and `syslog` "effectively deprecated" in favour of the system log. Most still call through to it. | V | https://developer.apple.com/forums/thread/705868 |
| swift-log | `apple/swift-log` 1.17.2 released 2026-11-17. `main` manifest is `swift-tools-version:6.2.3`. 1.6.0 was tools 5.8, 1.8.0 was 6.0, 1.10.1 onward is 6.2. | V | https://github.com/apple/swift-log/releases , https://github.com/apple/swift-log/blob/main/Package.swift |
| CocoaLumberjack, XCGLogger, SwiftyBeaver | All three still appear in maintained apps (section 11). | V | sampled repos, section 11 |
| App-specific wrapper | The dominant shape in 6 of 10 sampled repos is a project-owned wrapper (`Logger.info`, `MXLog.info`, `Current.Log.info`, `logger.log(_:level:category:)`), not a direct library call. | V | sampled repos, section 11 |
| Usage statistics | No survey or binary-scan data found on the share of each API. Searched: "iOS developers survey logging framework usage os_log OSLog print CocoaLumberjack percentage apps". Only data point is the 10-repo sample in section 11. | NF | n/a |

## 2. Run-time capture on Apple platforms

### OSLogStore

| Fact | St. | Source |
|---|---|---|
| `OSLogStore` class: iOS 15, macOS 10.15, watchOS 8, tvOS 15, visionOS 1. | V | https://developer.apple.com/documentation/oslog/oslogstore |
| `init(scope:)` and `Scope` (`.currentProcessIdentifier`, `.system`): iOS 15, macOS 12. | V | https://developer.apple.com/documentation/oslog/oslogstore/scope |
| On iOS an app "can only read entries created by that specific process". No earlier runs, no app extensions. | V | https://developer.apple.com/forums/thread/705868 |
| `getEntries(with:at:matching:) throws -> AnySequence<OSLogEntry>`. Pull only. No streaming or callback API is documented. | V | https://developer.apple.com/documentation/oslog/oslogstore/getentries(with:at:matching:) |
| `OSLogEntryLog` conforms to `OSLogEntryWithPayload` and `OSLogEntryFromProcess`. Levels: `undefined, debug, info, notice, error, fault`. | V | https://developer.apple.com/documentation/oslog/oslogentrylog |
| `OSLogEntryWithPayload` exposes `formatString: String`, `components: [OSLogMessageComponent]`, `subsystem`, `category`. So format string and arguments are separate. | V | https://developer.apple.com/documentation/oslog/oslogentrywithpayload |
| `OSLogMessageComponent`: "one component for each placeholder in the formatString plus one component for any text after the last placeholder". Has `formatSubstring`, `placeholder`, `argumentCategory`, typed accessors (`argumentStringValue`, `argumentInt64Value`, `argumentUInt64Value`, `argumentDoubleValue`, `argumentDataValue`, `argumentNumberValue`). | V | https://developer.apple.com/documentation/oslog/oslogmessagecomponent |
| `ArgumentCategory`: `data, double, int64, string, uInt64, undefined`. `undefined` when the argument "cann't be decoded, for example if it were redacted". | V | https://developer.apple.com/documentation/oslog/oslogmessagecomponent/argumentcategory-swift.enum |
| Two known bugs with `.currentProcessIdentifier`: `.reverse` does not work (r. 87622922), and `getEntries` "doesn't honour its position argument" (r. 87416514), so "you always get all available log entries". Incremental polling therefore re-reads everything. | V | https://developer.apple.com/forums/thread/705868 |
| Each log type has a default disposition that decides whether an entry is enabled and whether it persists. Debug and info may not be retained. | V | https://developer.apple.com/forums/thread/705868 |
| Whether private (redacted) values are readable by the same process through `OSLogStore`. | NF | Searched Apple docs and forum threads 705868, 739047 |
| Measured CPU or latency cost of `getEntries` on device. Only forum anecdotes that it is slow. | NF | Searched: "OSLogStore currentProcessIdentifier iOS getEntries slow performance" |
| No call-site data. `OSLogEntry` properties listed do not include file, function or line. | U | inferred from the property lists above |

### swift-log

| Fact | St. | Source |
|---|---|---|
| Current requirement is `func log(event: LogEvent)`. `LogEvent.swift` exists from 1.11.0 and not in 1.10.1. | V | https://github.com/apple/swift-log/blob/main/Sources/Logging/LogHandler.swift |
| The older `log(level:message:metadata:source:file:function:line:)` and the 1.0 form without `source` are both `@available(*, deprecated, renamed: "log(event:)")`. A handler must support both eras if it targets old and new swift-log. | V | same file |
| `LogEvent` fields: `level`, `message: Logger.Message`, `error: (any Error)?`, `metadata: Logger.Metadata?`, `source: String`, `file: String`, `function: String`, `line: UInt`. | V | https://github.com/apple/swift-log/blob/main/Sources/Logging/LogEvent.swift |
| Call-site defaults on `Logger.log`: `file: String = #fileID`, `function: String = #function`, `line: UInt = #line`. `source` defaults to the module name derived from the file path. | V | https://github.com/apple/swift-log/blob/main/Sources/Logging/Logger.swift |
| `Logger.Message` stores one `private var value: String` and conforms to `ExpressibleByStringInterpolation` with the default interpolation. The handler sees a finished string. Template and arguments are gone. | V | same file, line 1365 |
| Structured data reaches the handler only through `metadata`. `main` also has `Logger.MetadataValueAttributes` (per-value attributes). | V | https://github.com/apple/swift-log/blob/main/Sources/Logging/Logger%2BAttributes.swift |
| Package traits `MaxLogLevelDebug` to `MaxLogLevelNone` compile log levels out. | V | https://github.com/apple/swift-log/blob/main/Package.swift |

### print, NSLog, os.Logger and file descriptors

| Fact | St. | Source |
|---|---|---|
| `Logger` "does not log to stdout or stderr unless you take unsupported actions". Mirroring to stderr under Xcode comes from `OS_ACTIVITY_DT_MODE`, which is not set when launched from the Home screen. | V | https://developer.apple.com/forums/thread/739047 |
| "There is no supported way to hook Logger so that it writes to a file." | V | same thread |
| A `dup2` pipe on fd 1 and fd 2 captured `write()` to stdout and stderr in the DTS test app launched from the Home screen. `Logger` output was not captured. | V | same thread |
| `print` writes to stdout, so fd redirection is the only observation point. No public hook found. | U | inferred, not tested |
| Whether `NSLog` still reaches stderr on current iOS. One developer report says capture stopped on iOS 17. | U | search summary of thread 739047 |
| Sentry Cocoa logging integrations are SwiftLog, CocoaLumberjack, SwiftyBeaver, Pulse. No `os.Logger`, `OSLogStore` or stdout capture is documented. | V | https://docs.sentry.io/platforms/apple/guides/ios/logs/ |

## 3. Template and arguments captured separately

| Technique | Facts | Needs | St. | Source |
|---|---|---|---|---|
| Custom `ExpressibleByStringInterpolation` type | SE-0228 redesign gives `appendLiteral` and typed `appendInterpolation` overloads, called in order. | Swift 5.0 | V | https://github.com/swiftlang/swift-evolution/blob/main/proposals/0228-fix-expressiblebystringinterpolation.md |
| Production precedent | `SentryLogMessage: ExpressibleByStringInterpolation` keeps `message`, `template` and `attributes`. Overloads for `String, Bool, Int, Double, Float` and generic `CustomStringConvertible`. Template placeholders are positional. | no macro | V | https://github.com/getsentry/sentry-cocoa/blob/main/Sources/Swift/Protocol/SentryLogMessage.swift |
| Field names at run time | Sentry emits `sentry.message.template` and `sentry.message.parameter.{index}`. Names are indices because the interpolation type never sees the expression text. | n/a | V | https://docs.sentry.io/platforms/apple/guides/ios/logs/ |
| Expression macro | A freestanding macro gets "the syntax tree for the macro expansion itself". The proposal's `#stringify(x + y)` returns `(x + y, "x + y")` using `argument.description`. So a macro can read the source text of each interpolated expression. | Swift 5.9 | V | https://github.com/swiftlang/swift-evolution/blob/main/proposals/0382-expression-macros.md |
| Macro call syntax | A freestanding expression macro is written `#name(...)`, not `log.info(...)`. | Swift 5.9 | V | same proposal |
| Macro as default argument | Non-built-in expression macros are allowed as caller-side default arguments, expanded with call-site context. This gives location, not the text of other arguments. | Swift 6.0 | V | https://github.com/swiftlang/swift-evolution/blob/main/proposals/0422-caller-side-default-argument-macro-expression.md |
| Macro build cost for customers (swift-syntax dependency, compile time) | Not measured or sourced in this session. | n/a | NF | n/a |

## 4. Call-site capture

| Fact | St. | Source |
|---|---|---|
| `#file`, `#fileID`, `#filePath`, `#line`, `#function` used as default arguments capture the call site, not the declaration site. | V | https://github.com/swiftlang/swift-evolution/blob/main/proposals/0274-magic-file.md |
| `#fileID` format is `<module-name>/<file-name>`. Split on `/`: first element is the module, last is the file. A disambiguator may sit between. | V | same |
| `#filePath` is the full path passed to `swiftc`. It "can inadvertently reveal private or sensitive information" such as the developer's username and build-farm layout. | V | same |
| Cost: shorter `#file` strings "reduced code size by up to 5%" in the Swift benchmark suite, with some benchmarks 22% faster. Values are compile-time string literals. | V | same |
| `#file` meaning `#fileID` is tied to Swift 6 language mode or the `ConciseMagicFile` upcoming-feature flag. In Swift 5 mode `#file` is still the full path. Proposal status reads "Implemented (Swift 5.8)". | V | same |
| Two files with the same name in one module are not allowed, so `module/file` plus line identifies a call site. | V | same |
| Real apps mix all three: Signal uses `#fileID`, Element X uses `#file`, Firefox uses `#filePath`. | V | section 11 repos |

## 5. Static analysis without building

| Tool | Facts | St. | Source |
|---|---|---|---|
| tree-sitter-swift | Repo `alex-pinkus/tree-sitter-swift`, MIT, 225 stars, last push 2026-11-26, release 0.7.3 (2026-06-01), README pins 0.7.4. `tree-sitter/tree-sitter-swift` is archived (last push 2022-01). | V | https://github.com/alex-pinkus/tree-sitter-swift , https://github.com/tree-sitter/tree-sitter-swift |
| Parse rate | README badge reads "Parse rate: 100.00%" against its top-repos workflow. | V | https://byob.yarr.is/alex-pinkus/tree-sitter-swift/parse_rate |
| String nodes | `line_string_literal` and `multi_line_string_literal` hold `text` fields (`line_str_text`, `str_escaped_char`) and `interpolation` fields aliased to `interpolated_expression`. `raw_string_literal` uses `raw_str_part` and `raw_str_interpolation`. | V | https://github.com/alex-pinkus/tree-sitter-swift/blob/main/grammar.js |
| Open accuracy issues (38 open) | #635 `#if` between `switch` cases is a parse error. #649 macro expansion with non-identifier generic argument fails. #634 binary operator at start of a continuation line. #637 closure parameter named `self` "breaks the enclosing type". #511 dictionary access indistinguishable from a call. #153 binary expressions with calls on the RHS misparsed. #397 unterminated strings have no error recovery. #532 AST differs between macOS and Linux wheels. | V | https://github.com/alex-pinkus/tree-sitter-swift/issues |
| Packaging | `parser.c` is not checked in. Generate it with the tree-sitter CLI or take it from a workflow artifact. Crate, npm and PyPI packages exist. | V | README of the repo |
| SwiftSyntax | `swiftlang/swift-syntax`, Apache-2.0. Latest stable 604.0.0 (2026-09-15). Major version tracks the Swift release (509 = Swift 5.9). `main` is tools 6.2. | V | https://github.com/swiftlang/swift-syntax |
| SwiftSyntax on Linux | Swift Package Index lists Linux, Wasm and Android among compatible platforms for 604.0.0. It is a pure parser and needs no project build. | V | https://swiftpackageindex.com/swiftlang/swift-syntax |
| SwiftSyntax string tree | `StringLiteralExprSyntax` children: `openingPounds?`, `openingQuote`, `segments: StringLiteralSegmentListSyntax`, `closingQuote`, `closingPounds?`. Segments are `StringSegmentSyntax` (`content`) or `ExpressionSegmentSyntax` (`backslash`, `pounds?`, `leftParen`, `expressions: LabeledExprListSyntax`, `rightParen`). Labels such as `privacy: .public` appear in `expressions`. | V | https://github.com/swiftlang/swift-syntax/tree/main/Sources/SwiftSyntax/generated/syntaxNodes |
| IndexStoreDB | Queries "symbols, symbol occurrences, and relations". Raw data comes from compilers run with `-index-store-path`. So it needs a compile of every file. | V | https://github.com/swiftlang/indexstore-db |
| SourceKit-LSP | Supports SwiftPM projects and `compile_commands.json`. Background indexing is on by default from Swift 6.1. Known issue: it "is only supported for SwiftPM projects". Initial indexing "might take 2-3x more time than a regular build". | V | https://github.com/swiftlang/sourcekit-lsp/blob/main/Documentation/Enable%20Experimental%20Background%20Indexing.md |
| Xcode-project iOS apps on Linux | Indexing needs the Apple SDKs and an Xcode build, which a Linux container lacks. | U | inferred from the two rows above |

## 6. OpenTelemetry Swift

| Fact | St. | Source |
|---|---|---|
| "Logs are considered stable." Tracing, Baggage and Metrics are also stable. | V | https://github.com/open-telemetry/opentelemetry-swift#current-status |
| Log exporters: "OpenTelemetry (OTLP) grpc/http". HTTP product is `OpenTelemetryProtocolExporterHTTP`. Source file `OtlpHttpLogExporter.swift`. | V | same README, https://github.com/open-telemetry/opentelemetry-swift/tree/main/Sources/Exporters/OpenTelemetryProtocolHttp/logs |
| Release 2.6.0 (2026-10-01): tools 6.0, iOS 13, macOS 12. `main`: tools 6.2, iOS 15. | V | same README |
| In 2.6.0 the API and SDK live in `opentelemetry-swift-core`. On `main` they moved back into `opentelemetry-swift`. README's trait example uses `from: "3.0.0"`. | V | same README |
| swift-log bridge exists: `OTelSwiftLog` under `Sources/Bridges`, behind the `SwiftObservabilityAPIBridges` trait on `main`. | V | https://github.com/open-telemetry/opentelemetry-swift/tree/main/Sources/Bridges/OTelSwiftLog |
| No `os.Logger` or `OSLogStore` bridge. A path search of the repo tree for "oslog" and "os_log" returned nothing. | V | https://github.com/open-telemetry/opentelemetry-swift (tree API) |
| `OpenTelemetryProtocolExporterHTTP` "no longer depends on swift-log" on `main`. Consumers that enable no trait resolve only `swift-protobuf` and `swift-atomics`. | V | same README |

## 7. iOS SDK constraints

### Batching, persistence, upload (comparable SDK defaults)

| SDK | Facts | St. | Source |
|---|---|---|---|
| Datadog | Batches are files in `Library/Caches`, stored "in cleartext". | V | https://docs.datadoghq.com/logs/log_collection/ios/ |
| Datadog | Max batch file 5 MB ("matches the server's 5 MB per-batch limit"), max directory 512 MB, max event 1 MB, batches older than 18 h are not read. Mean batch age 3, 10 or 35 s. Base upload delay 0.5, 2 or 5 s, adaptive up to 10x. | V | https://github.com/DataDog/dd-sdk-ios/blob/develop/DatadogCore/Sources/PerformancePreset.swift |
| Datadog | Upload is blocked by battery level below 10%, by Low Power Mode, and by no network. | V | https://github.com/DataDog/dd-sdk-ios/blob/develop/DatadogCore/Sources/Core/Upload/DataUploadConditions.swift |
| PostHog | `flushAt` 20, `maxQueueSize` 1000, `maxBatchSize` 50, `flushIntervalSeconds` 30. A second preset uses 5 and 100. | V | https://github.com/PostHog/posthog-ios/blob/main/PostHog/PostHogConfig.swift |
| Sentry | "Logs can get lost in certain crash scenarios, if the SDK can not send the logs before the app terminates." Buffer sizes are not documented on the page. | V | https://docs.sentry.io/platforms/apple/guides/ios/logs/ |
| Compression used by these SDKs | Not confirmed in this session. | NF | checked the Datadog docs pages above |

### Background upload

| Fact | St. | Source |
|---|---|---|
| `URLSessionConfiguration.background(withIdentifier:)` hands transfers to a separate system process. They continue when the app is suspended or terminated by the system. | V | https://developer.apple.com/documentation/foundation/urlsessionconfiguration/background(withidentifier:) |
| If the user force-quits the app, "the system cancels all of the session's background transfers" and does not relaunch the app. | V | same |
| `isDiscretionary` lets the system delay transfers, for example until "plugged in and connected to the network via Wi-Fi". Transfers started in the background are always discretionary. | V | https://developer.apple.com/documentation/foundation/urlsessionconfiguration/isdiscretionary |
| Background sessions upload from a file, so a batch must be on disk first. | U | not read in this session |
| Published Apple data or energy budgets for SDKs. | NF | none found in the pages above |

### App Store rules

| Fact | St. | Source |
|---|---|---|
| File is `PrivacyInfo.xcprivacy`. An SDK should ship one if it "uses a required reasons API, collects data about the person using apps that include the third-party SDK, enables the app to collect data ..., or contacts tracking domains". A log SDK qualifies. | V | https://developer.apple.com/documentation/bundleresources/privacy-manifest-files |
| An SDK "can't rely on the privacy manifest files for apps that link" it. Apps without declared reasons are rejected by App Store Connect since 2024-05-01. | V | https://developer.apple.com/documentation/bundleresources/describing-use-of-required-reason-api |
| Required-reason categories: `FileTimestamp`, `SystemBootTime`, `DiskSpace`, `ActiveKeyboards`, `UserDefaults`. Useful codes: `C617.1` file metadata in the app container, `CA92.1` app-only user defaults, `35F9.1` boot time for elapsed time (not sent off device), `E174.1` disk-space check before writing. | V | https://developer.apple.com/documentation/bundleresources/app-privacy-configuration/nsprivacyaccessedapitypes |
| Static-library SDKs must use a static framework target (Xcode 15+) to bundle the manifest. | V | https://developer.apple.com/documentation/bundleresources/privacy-manifest-files |
| Apple's list of SDKs that must ship a manifest and signature does not include Sentry, Datadog or PostHog. It includes FirebaseCrashlytics and FirebaseCore. Signatures apply to listed SDKs used as binary dependencies. | V | https://developer.apple.com/support/third-party-SDK-requirements/ |
| Nutrition label: developers must disclose data collected by "third-party partners", which includes third-party SDKs. "Collect" means transmitting off device and keeping it longer than needed to serve the request. | V | https://developer.apple.com/app-store/app-privacy-details/ |
| Closest label category is Diagnostics: Crash Data, Performance Data, Other Diagnostic Data. Log text containing a user ID or email also triggers Identifiers or Contact Info and "linked to the user". | V (categories), U (mapping) | same |
| Tracking means linking app data with other companies' data "for targeted advertising or advertising measurement purposes", or sharing with data brokers. Log collection for diagnostics is not tracking by that definition. | V | https://developer.apple.com/app-store/user-privacy-and-data-use/ |
| Deriving device data "for the purpose of uniquely identifying it" (fingerprinting) is banned regardless of consent. | V | same |
| Sentry's manifest declares CrashData, PerformanceData, OtherDiagnosticData, and API categories UserDefaults, SystemBootTime, FileTimestamp. Datadog's declares PerformanceData, UserDefaults, FileTimestamp. | V | https://github.com/getsentry/sentry-cocoa/blob/main/Sources/Resources/PrivacyInfo.xcprivacy , https://github.com/DataDog/dd-sdk-ios/blob/develop/DatadogCore/Resources/PrivacyInfo.xcprivacy |

### Distribution

| Fact | St. | Source |
|---|---|---|
| A binary target is an XCFramework. Remote targets need a public zip plus a checksum from `swift package compute-checksum`. | V | https://developer.apple.com/documentation/xcode/distributing-binary-frameworks-as-swift-packages |
| "Binary dependencies are only available for Apple platforms." A Rust core shipped as an XCFramework cannot serve server-side Swift on Linux. | V | same |
| A package may mix source targets and binary targets. | V | same |
| Sentry ships `binaryTarget`s with checksums (static, dynamic, arm64e variants). Datadog ships source, tools 6.2, iOS 15, and depends on `opentelemetry-swift-core`. | V | https://github.com/getsentry/sentry-cocoa/blob/main/Package.swift , https://github.com/DataDog/dd-sdk-ios/blob/develop/Package.swift |
| Rust inside a Swift package: cross-compile a `staticlib` per device and simulator target, `lipo` the simulator slices, generate headers and `module.modulemap` (UniFFI), run `xcodebuild -create-xcframework -library ... -headers ...`, reference it as a `binaryTarget`, add a Swift source target for bindings. | U | https://stadiamaps.com/news/ferrostar-building-a-cross-platform-navigation-sdk-in-rust-part-2/ , https://mozilla.github.io/application-services/book/design/swift-package-manager.html (search summaries only) |

## 8. Client keys

| Vendor | Facts | St. | Source |
|---|---|---|---|
| Sentry | "DSNs are safe to keep public because they only allow submission of new events." Abuse risk is acknowledged. Mitigations: IP blocking, rotate and revoke DSNs, and remote DSN configuration for shipped apps. | V | https://docs.sentry.io/concepts/key-terms/dsn-explainer/ |
| Datadog | "You cannot use Datadog API keys to configure the dd-sdk-ios library." Client tokens are for end-user apps. A deleted client token "can't be recovered". | V | https://docs.datadoghq.com/logs/log_collection/ios/ , https://docs.datadoghq.com/account_management/api-app-keys/ |
| PostHog | "It is ok for your project token (starts with phc_) to be public." It captures events and evaluates flags but "doesn't have access to your private data". | V | https://posthog.com/docs/privacy |
| Firebase | API keys restricted to Firebase services "do not need to be treated as secrets". Protection comes from App Check and Security Rules. | V | https://firebase.google.com/docs/projects/api-keys |
| Firebase App Check | Apple providers are DeviceCheck and App Attest. Tokens expire and are cached. "It prevents some, but not all, abuse vectors." | V | https://firebase.google.com/docs/app-check |
| App Attest | `DCAppAttestService`, iOS 14. Creates a key in the Secure Enclave, Apple attests it, then `generateAssertion` signs requests. Requires a server-side verifier. | V | https://developer.apple.com/documentation/devicecheck/dcappattestservice |
| App Attest limits | "Not all devices can use the App Attest service." Check `isSupported` and "gracefully bypass". Most app-extension types are unsupported. It "can't definitively pinpoint a device with a compromised operating system". | V | https://developer.apple.com/documentation/devicecheck/establishing-your-app-s-integrity |
| DeviceCheck | `DCDevice`, iOS 11. Two bits of server-stored state per device plus proof the token came from the app on an Apple device. | V | https://developer.apple.com/documentation/devicecheck |
| Pattern | All four vendors ship a write-only public key and rely on server-side controls. None requires attestation by default. | U | summary of the rows above |

## 9. Tying logs to a release

| Fact | St. | Source |
|---|---|---|
| `CFBundleShortVersionString`: user-visible release version, three period-separated integers. | V | https://developer.apple.com/documentation/bundleresources/information-property-list/cfbundleshortversionstring |
| `CFBundleVersion`: build version, one to three period-separated integers, digits and periods only. "Required by the App Store." A git SHA cannot be stored in it. | V | https://developer.apple.com/documentation/bundleresources/information-property-list/cfbundleversion |
| Usual SHA embedding: a Run Script build phase runs `git rev-parse` and writes a custom key into the built product's `Info.plist` with PlistBuddy. Edit the built copy, not the source plist. | U | https://dev.to/daholino/fetch-and-display-the-latest-git-commit-hash-in-your-ios-apps-1fp2 , https://developer.apple.com/forums/thread/124699 (search summaries) |
| SwiftPM build-tool plugin that generates a version file. | NF | Searched: "embed git commit SHA ... SwiftPM build tool plugin generate version" |

## 10. Server-side Swift

| Fact | St. | Source |
|---|---|---|
| Vapor: "logging API is built on SwiftLog". `req.logger` adds a request ID. `app.logger` for boot. Default level `info`, `notice` in production. `--log` flag or `LOG_LEVEL`. `LoggingSystem.bootstrap(from: &env)` in `entrypoint.swift`. | V | https://docs.vapor.codes/basics/logging/ |
| Hummingbird: depends on `swift-log` from 1.14.0, tools 6.2. `RequestContext.logger: Logger`. Request ID is logger metadata key `hb.request.id`. | V | https://github.com/hummingbird-project/hummingbird/blob/main/Package.swift , https://github.com/hummingbird-project/hummingbird/blob/main/Sources/Hummingbird/Server/RequestContext.swift |
| One swift-log `LogHandler` covers both frameworks. `LoggingSystem.bootstrap` runs once per process, so the SDK handler must multiplex with the app's existing handler. | V (first clause), U (second) | sources above |
| Hummingbird prose docs page did not render through the fetch tool. | NF | https://docs.hummingbird.codes/2.0/documentation/hummingbird/loggingmetricsandtracing |

## 11. Evaluation targets

All verified by repo metadata and by sampling the Swift sources at HEAD on 2026-11-26. Counts are regex hits for `.info(" .debug(" .error(" ...` style calls with a string literal first argument, and how many contain `\(`.

| Repo | License | Last push | Logging API seen | Calls / interpolated |
|---|---|---|---|---|
| https://github.com/duckduckgo/apple-browsers | Apache-2.0 | 2026-11-26 | `os.Logger` (150 `Logger(subsystem:`), 44 `os_log(`, 288 `print(` | 3129 / 2039 |
| https://github.com/Ranchero-Software/NetNewsWire | MIT | 2026-11-25 | `os.Logger` (53 `Logger(subsystem:`), 38 `print(` | 613 / 405 |
| https://github.com/signalapp/Signal-iOS | AGPL-3.0 | 2026-11-25 | Own static `Logger.info/warn/error` wrapper (`@autoclosure () -> String`, `#fileID`, `#function`, `#line`). Imports CocoaLumberjack in 5 files. | 2019 / 841 |
| https://github.com/home-assistant/iOS | Apache-2.0 | 2026-11-26 | XCGLogger behind `Current.Log.info/error/verbose` (1595 calls), 26 `NSLog(` | 1425 / 1044 |
| https://github.com/element-hq/element-x-ios | AGPL-3.0 | 2026-11-26 | Own `MXLog.info(_ message: Any, file: #file, ...)` wrapper (1181 calls) | 1208 / 801 |
| https://github.com/wikimedia/wikipedia-ios | MIT | 2026-11-26 | CocoaLumberjack macros (`DDLogError` etc., 320 calls, 95 imports) | 320 DDLog calls |
| https://github.com/mozilla-mobile/firefox-ios | MPL-2.0 | 2026-11-26 | Own `logger.log(_ message: String, level:, category:, extra:, file: #filePath ...)` (about 800 calls), SwiftyBeaver underneath | multi-line calls, not counted |
| https://github.com/SwiftPackageIndex/SwiftPackageIndex-Server | Apache-2.0 | 2026-11-24 | swift-log through Vapor (`import Logging`, `Logger(label:`). Server-side target. | 141 / 118 |

Weak targets, also sampled: `mastodon/mastodon-ios` (GPL-3.0, 6 log calls) and `Dimillian/IceCubesApp` (AGPL-3.0, 8 log calls).

## 12. Pricing of comparable products

| Vendor | Unit and price | St. | Source |
|---|---|---|---|
| Sentry | Plans: Developer free, Team $29/mo, Business $89/mo. Errors per event (5k free, 50k on paid plans). Logs 5 GB included, then $0.50/GB. Spans 5M included. Replays 50 included. No mobile-specific unit. | V | https://sentry.io/pricing/ |
| Datadog | Log ingest $0.10 per GB. Indexing per 1M events: $1.70 (15-day, annual), $2.50 (30-day). Flex storage $0.05 per 1M events. RUM Measure $0.15 and RUM Investigate $3 per 1,000 sessions (annual). Session Replay $2.50 per 1,000 sessions. Error Tracking $25 for the first 50k errors. No separate mobile RUM price listed. | V | https://www.datadoghq.com/pricing/list/ |
| PostHog | Events: 1M free, then about $0.0000343 per event at the 2M tier. Mobile replay: 2,500 free, then $0.01 per recording. Exceptions: 100k free, then $0.00006. Logs priced per GB with a free allowance (50 GB in the FAQ, rate not retrieved). | U | https://posthog.com/pricing (page body did not load, figures from search snippets) |
| Firebase | Crashlytics, Analytics and Performance Monitoring are no-cost on Spark and Blaze for mobile apps. App Check no-cost subject to provider quotas. | V | https://firebase.google.com/pricing |
| Pattern | Logs are per GB at Sentry, Datadog and PostHog. Mobile-shaped units are per session (Datadog RUM), per recording (PostHog) and per event (Sentry errors). None of the four prices per MAU. | V for the three fetched pages | rows above |

## Assumptions checked

| Assumption | Verdict | Why |
|---|---|---|
| swift-log passes `file`, `function`, `line` to the handler on every call | True, with an API change | The values arrive inside `LogEvent` through `log(event:)` from 1.11.0. The flat-parameter method is deprecated. `file` is `#fileID` (module/file), not a path. Wrapper loggers that do not forward these report the wrapper's location. |
| `OSLogStore` reads the process's own `os.Logger` entries on iOS 15+, including the format string | Partly true | The API and `formatString` plus `components` are documented for iOS 15. It is poll-only, the position argument is ignored for this scope, low levels may not persist, redacted arguments decode as `undefined`, and there is no call-site data. Not run-tested here. |
| A custom string interpolation type captures literals and values separately with no macro | True for values, false for names | Sentry ships exactly this. The type sees values and literal segments but not the expression source text, so fields are positional. Names need static analysis or a macro. |
| tree-sitter Swift is good enough to locate logging calls and split interpolated literals | Partly true | The grammar exposes `interpolated_expression` nodes and reports a 100% parse rate on its corpus. Open issues show misparses around `#if` in `switch`, macros with generic arguments, and call versus subscript ambiguity. It gives no types or cross-file resolution, and most real apps log through wrappers. |
