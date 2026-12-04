import Foundation

@main
enum ClientCatalogTestMain {
    static var failures = 0

    static func check(_ condition: Bool, _ message: String) {
        if !condition {
            failures += 1
            print("FAIL: \(message)")
        }
    }

    static func main() {
        let visibleCases = [
            ("claude-code", "claude"),
            ("Grok Build", "grok"),
            ("cursor", "cursor"),
            ("codex", "codex"),
            ("T3 Code", "t3code"),
            ("WorkBuddy", "workbuddy"),
            ("CodeBuddy", "codebuddy"),
            ("Trae CN", "trae"),
            ("mavis-local-runtime", "minimax"),
            ("zcode", "zcode"),
            ("qoderclicn", "qodercn"),
            ("qoder_cn", "qodercn"),
            ("qodercli-cn", "qodercn"),
            ("qoder", "qoder"),
            ("DeepSeek Harness", "deepseek"),
            ("Harness AI", "harness"),
            ("Kilo Code", "kilo"),
            ("kimi-code", "kimi"),
            ("local-runtime", "x-local-runtime"),
        ]
        for (raw, key) in visibleCases {
            check(ClientCatalog.isVisibleDownstream(raw), "visible: \(raw)")
            check(ClientCatalog.key(for: raw) == key,
                  "key \(raw) -> \(String(describing: ClientCatalog.key(for: raw))) expected \(key)")
        }

        let hidden = ["kc-via-aio", "kc-via-aio:session-1", "KimiCU", "kimi-cu-browser",
                      "kimi_cu_js", "Kimi Computer Use", "Kimi 浏览器", "kimi-browser",
                      "aio-mcp-manager", "verify-client"]
        for raw in hidden {
            check(!ClientCatalog.isVisibleDownstream(raw), "hidden: \(raw)")
        }

        check(ClientCatalog.displayName(for: "qoderclicn", unknownLabel: "Unknown") == "Qoder CN",
              "qoder cn label")
        check(ClientCatalog.displayName(for: "mavis", unknownLabel: "Unknown") == "MiniMax",
              "minimax label")
        check(ClientCatalog.displayName(for: "unknown", unknownLabel: "Unknown") == "Unknown",
              "unknown label")
        check(ClientCatalog.displayName(for: "some-new-client", unknownLabel: "Unknown") == "some-new-client",
              "fallback label")

        if failures == 0 {
            print("PASS client catalog: \(visibleCases.count) visible cases, \(hidden.count) hidden cases")
        }
        exit(failures == 0 ? 0 : 1)
    }
}
