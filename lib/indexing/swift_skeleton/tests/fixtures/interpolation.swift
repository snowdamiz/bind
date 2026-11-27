import Logging

func checkout(_ logger: Logger, order: Order, cents: Int) {
    logger.info("pré\norder \(order.id) paid \(cents) \u{1F680}")
    logger.info(#"raw \(literal) \#(cents) \#nfin"#)
    logger.info("""
        α
          \(order.id)
        done \
        again
        """)
    logger.info(##"""
        raw
         \##(cents)
        done
        """##)
    logger.info("")
    logger.info("a \(cents)\(order.id) z")
}
