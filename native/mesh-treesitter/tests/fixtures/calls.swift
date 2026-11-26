import os
@_exported import Foundation

struct Checkout {
    static let started = "checkout started"
    enum Status: String {
        case saved = "saved", failed = "failed"
    }

    init() {
        log.info("initialized")
    }

    func complete(_ id: Int, message: String = "ready", file: StaticString = #fileID, line: UInt = #line) {
        logger.info("order \(id, privacy: .private)", metadata: ["message": "\(message)"])
        os_log(#"raw \#(id)"#, type: .info)
        Bind.log(message)
        _ = messages["key"]
        observe("ready") { event in print("event", event) }
        #log("checkout complete")
        console("""
            multiple
            lines
            """)
    }
}
