import OSLog

/// Centralized OSLog categories for Jiest subsystems.
public enum BSLog {
    private static let subsystem = "com.jiest.app"

    public static let app = Logger(subsystem: subsystem, category: "app")
    public static let capture = Logger(subsystem: subsystem, category: "capture")
    public static let canvas = Logger(subsystem: subsystem, category: "canvas")
    public static let tools = Logger(subsystem: subsystem, category: "tools")
    public static let ui = Logger(subsystem: subsystem, category: "ui")
    public static let system = Logger(subsystem: subsystem, category: "system")
}
