import Foundation
import os

func paid(_ id: String, _ cents: Int) {
    os_log("order %{public}@ paid %{private}d, %{private}@ and 100%%", log: .default, type: .info, id, cents, id)
    NSLog("order %@ paid %ld", id, cents)
}
