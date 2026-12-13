import Foundation

@main
enum L10nTestMain {
    static var failures = 0
    static var assertions = 0

    static func check(_ condition: Bool, _ message: String) {
        assertions += 1
        if !condition {
            failures += 1
            print("FAIL: \(message)")
        }
    }

    /// %@ / %d / %% 计数（与界面格式化口径一致）。
    static func placeholders(_ s: String) -> Int {
        var n = 0
        var i = s.startIndex
        while i < s.endIndex {
            if s[i] == "%" {
                let next = s.index(after: i)
                if next < s.endIndex, "%@d".contains(s[next]) {
                    n += 1
                    i = s.index(after: next)
                    continue
                }
            }
            i = s.index(after: i)
        }
        return n
    }

    static func main() {
        let zh = L10n.table[.zh] ?? [:]
        let en = L10n.table[.en] ?? [:]
        check(!zh.isEmpty && !en.isEmpty, "语言表不能为空")

        let onlyZH = Set(zh.keys).subtracting(en.keys)
        let onlyEN = Set(en.keys).subtracting(zh.keys)
        check(onlyZH.isEmpty, "中文表多出的键: \(onlyZH.sorted())")
        check(onlyEN.isEmpty, "英文表独有的键（中文界面会回显键名）: \(onlyEN.sorted())")

        var mismatched: [String] = []
        for (key, value) in zh {
            if let other = en[key], placeholders(value) != placeholders(other) {
                mismatched.append(key)
            }
        }
        check(mismatched.isEmpty, "中英占位符数量不一致: \(mismatched.sorted())")

        check(L10n.get("detail.summary.status", .zh) != "detail.summary.status", "中文 summary 键必须有译文")
        check(L10n.get("copy.summary", .zh) == "复制摘要", "copy.summary 中文译文")

        // 默认语言：与 secretcli（密钥管家）2026-12-13 的口径一致。
        check(L10n.defaultLang(preferredLanguages: ["en-US", "zh-Hans-US"]) == .zh, "首选列表含中文 → 中文")
        check(L10n.defaultLang(preferredLanguages: ["zh-Hans-CN"]) == .zh, "纯中文系统 → 中文")
        check(L10n.defaultLang(preferredLanguages: ["en-US"]) == .en, "纯英文系统 → 英文")
        check(L10n.defaultLang(preferredLanguages: ["fr-FR", "de-DE"]) == .en, "非中英系统 → 英文")
        check(L10n.defaultLang(preferredLanguages: []) == .en, "空偏好 → 英文")

        print("assertions=\(assertions) failures=\(failures)")
        if failures > 0 { exit(1) }
    }
}
