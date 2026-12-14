import Foundation

struct ProxyConfig: Codable, Equatable {
    struct Proxy: Codable, Equatable {
        var host: String
        var port: Int
        var type: String
    }

    struct Mitm: Codable, Equatable {
        var modelRoutingEnabled: Bool

        enum CodingKeys: String, CodingKey {
            case modelRoutingEnabled = "model_routing_enabled"
        }
    }

    var logLevel: String
    var proxy: Proxy
    var mitm: Mitm?

    enum CodingKeys: String, CodingKey {
        case logLevel = "log_level"
        case proxy
        case mitm
    }

    static let `default` = ProxyConfig(
        logLevel: "warn",
        proxy: .init(host: "127.0.0.1", port: 7897, type: "socks5"),
        mitm: .init(modelRoutingEnabled: false)
    )
}
