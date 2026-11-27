import os

func account(logger: Logger, email: String) {
    logger.info("account \(email, privacy: .private(mask: .hash)); copy \(email); public \(email, privacy: .public); count \(2)")
}
