import Logging
import os

struct MXLog {
    static let logger = Logger(label: "sync")
    static func info(_ message: Logger.Message, channel: String = "sync") {
        logger.info("[\(channel)] \(message)!")
    }
}

func sync(ms: Int) {
    MXLog.info("sync took \(ms) ms")
}

func privateWrapper(_ message: String, logger: os.Logger) {
    logger.info("forwarded \(message, privacy: .private)!")
}
