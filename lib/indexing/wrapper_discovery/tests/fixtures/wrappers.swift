enum CoreLog {
    static func write(_ message: String, file: String = #fileID) {}
}

enum AppLog {
    static func inner(_ message: String, category: String) {
        CoreLog.write("[\(category)] \(message)")
    }
    static func outer(_ message: String, category: String) {
        AppLog.inner("outer \(message)!", category: category)
    }
}

enum Mixed {
    static func write(_ message: String, file: String = #fileID) {}
    static func write(_ message: Int) {}
}

enum AllSinks {
    static func write(_ message: String, file: String = #fileID) {}
    static func write(_ message: Any, line: Int = #line) {}
}

AppLog.outer("user \(id)", category: "test")
Mixed.write("ambiguous")
AllSinks.write("affirmative")
