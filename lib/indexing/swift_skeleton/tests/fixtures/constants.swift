import Foundation
import Logging

let started = "local ready"
struct Strings {
    static let started = "checkout started"
    static let dynamic = "live \(Date())"
}
enum Status: String {
    case saved = "checkout saved", failed = "checkout failed"
}

func report(logger: Logger) {
    logger.info(started)
    logger.info(Strings.started)
    logger.info("\(Status.saved.rawValue)")
    logger.info(Status.failed.rawValue)
    logger.info(Strings.dynamic)
}
