import Foundation

/// A chat service the call agent can use. Told apart by its address alone, so
/// a setup saved before platforms existed gets the right one. Models follow
/// https://github.com/hoobnn/modelbay, the quickest to answer first.
nonisolated enum ChatPlatform: String, CaseIterable, Identifiable, Sendable {
    case ark, bailian, deepseek, minimax, openai, custom

    var id: String { rawValue }

    init(baseURL: String) {
        let host = URL(string: baseURL.trimmingCharacters(in: .whitespacesAndNewlines))?.host()?.lowercased() ?? ""
        func isUnder(_ domains: String...) -> Bool {
            domains.contains { host == $0 || host.hasSuffix("." + $0) }
        }
        self = if isUnder("volces.com") { .ark }
            else if isUnder("aliyuncs.com") { .bailian }
            else if isUnder("deepseek.com") { .deepseek }
            else if isUnder("minimax.cn", "minimaxi.com", "minimax.io") { .minimax }
            else if isUnder("openai.com") { .openai }
            else { .custom }
    }

    var baseURL: String {
        switch self {
        case .ark: CredentialStore.AgentCredentials.defaultBaseURL
        case .bailian: "https://dashscope.aliyuncs.com/compatible-mode/v1"
        case .deepseek: "https://api.deepseek.com"
        case .minimax: "https://api.minimax.cn/v1"
        case .openai: "https://api.openai.com/v1"
        case .custom: ""
        }
    }

    var console: URL? {
        switch self {
        case .ark: URL(string: "https://console.volcengine.com/ark")
        case .bailian: URL(string: "https://bailian.console.aliyun.com/")
        case .deepseek: URL(string: "https://platform.deepseek.com/api_keys")
        case .minimax: URL(string: "https://platform.minimax.cn/")
        case .openai: URL(string: "https://platform.openai.com/api-keys")
        case .custom: nil
        }
    }

    /// Suggestions only; any model the service has can be typed in.
    var models: [String] {
        switch self {
        case .ark: ["doubao-seed-2-2-turbo-261215", "doubao-seed-2-1-lite-260915",
                    "doubao-seed-2-1-pro-260915", "deepseek-v4-1-flash-261214",
                    "glm-5-3-flash-260828", "kimi-k3-2-flash-261221", "glm-5-4-261123",
                    "kimi-k3-1-pro-261024"]
        case .bailian: ["deepseek-v4.1-flash-1214", "qwen4-35b-a3b", "qwen3.8-flash", "kimi-k3.1-pro",
                        "qwen3.8-max", "qwen4-max", "qwen3.7-plus", "glm-5.4"]
        case .deepseek: ["deepseek-flash", "deepseek-v4-pro"]
        case .minimax: ["MiniMax-M3.1-Flash", "MiniMax-M4-Highspeed", "MiniMax-M4"]
        case .openai: ["gpt-6-luna", "gpt-6.1-terra", "gpt-6.2-sol", "gpt-6.2-astra", "gpt-6.3-astra"]
        case .custom: []
        }
    }
}
