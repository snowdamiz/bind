import Foundation
import Logging

func report(log: Logger, ms: Double, name: String, count: UInt, hex: UInt, plain: UnsafePointer<CChar>) {
    log.info(String(format: "took %.2f ms for %@, %d %u %e %g %s %04x 100%%", ms, name, count, count, ms, ms, plain, hex))
    log.info(String(format: "second %2$@ first %1$d second %2$@", count, name))
    log.info(String(format: "variable %*d", 3, count))
    log.info(String(format: "missing %d %d", count))
}
