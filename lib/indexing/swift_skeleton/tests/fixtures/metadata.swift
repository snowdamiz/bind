import Logging

func place(logger: Logger, id: Int, key: String, café: String) {
    logger.info("order \(id) paid", metadata: [
        #"order_id"#: "\(id)",
        "café": ["nested": "\(café)"],
        key: "runtime key"
    ])
}
