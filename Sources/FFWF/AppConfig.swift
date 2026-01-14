import Foundation

struct AppConfig: Codable {
    var excludedBundleIdentifiers: [String]
    var functionKeySwitching: [String: String]

    static let `default` = AppConfig(
        excludedBundleIdentifiers: [],
        functionKeySwitching: [:]
    )

    static func load(from url: URL) -> AppConfig? {
        guard FileManager.default.fileExists(atPath: url.path) else {
            return nil
        }
        do {
            let data = try Data(contentsOf: url)
            return try JSONDecoder().decode(AppConfig.self, from: data)
        } catch {
            print("Failed to load config from \(url.path): \(error)")
            return nil
        }
    }
}

final class AppConfigManager {
    static let shared = AppConfigManager()

    private let queue = DispatchQueue(label: "ffwf.app-config", attributes: .concurrent)
    private var storedConfig: AppConfig = .default

    var config: AppConfig {
        queue.sync { storedConfig }
    }

    private init() {
        reload()
    }

    func reload() {
        let url = AppConfigManager.configURL()
        let loaded = AppConfig.load(from: url) ?? .default
        queue.sync(flags: .barrier) {
            self.storedConfig = loaded
        }
    }

    static func configURL() -> URL {
        let base =
            FileManager.default.urls(
                for: .applicationSupportDirectory,
                in: .userDomainMask
            ).first ?? URL(fileURLWithPath: NSHomeDirectory())
        return base.appendingPathComponent("FFWF/config.json")
    }
}
