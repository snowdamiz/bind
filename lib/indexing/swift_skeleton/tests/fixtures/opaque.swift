import Foundation
import Logging

func report(logger: Logger, error: Error, input: String, values: [Int]) {
    var message = "start"
    for value in values {
        message += String(value)
    }
    logger.info(message)
    logger.info(input)
    logger.info("\(error)")
    logger.info(error.localizedDescription)
    logger.info(String(localized: "status"))
    logger.info(String(describing: values))
    logger.info("details \(String(describing: values)) end")
    logger.info("call \(make(/* keep */ /[),]/, values)) done")
    logger.info("\(error)\(String(describing: values))")
}
