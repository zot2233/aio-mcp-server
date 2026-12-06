import CoreGraphics
import Foundation

@main
enum IDEIconStyleTestMain {
    static var checks = 0
    static var failures = 0

    static func check(_ condition: Bool, _ message: String) {
        checks += 1
        if !condition {
            failures += 1
            print("FAIL: \(message)")
        }
    }

    static func close(_ lhs: CGFloat, _ rhs: CGFloat) -> Bool {
        abs(lhs - rhs) < 0.000_1
    }

    static func main() {
        let base: CGFloat = 28
        let defaultSize = IDEIconStyle.displayedSize(key: "workbuddy", baseSize: base)
        check(defaultSize == CGSize(width: 28, height: 28),
              "ordinary icons keep the base size")

        for key in ["trae", "qodercn", "doubao", "minimax"] {
            let scale = IDEIconStyle.scale(for: key)
            let size = IDEIconStyle.displayedSize(key: key, baseSize: base)
            check(scale == 1.0,
                  "\(key) does not enlarge the whole icon canvas")
            check(size == CGSize(width: base, height: base),
                  "\(key) matches the common outer icon frame")
        }

        check(IDEIconStyle.scale(for: "unknown") == 1.0,
              "unknown key uses the default scale")
        check(IDEIconStyle.scale(for: "x-custom-client") == 1.0,
              "x- prefixed keys use the default scale")

        let smallBase: CGFloat = 16
        for key in ["trae", "qodercn", "doubao", "minimax", "zcode"] {
            let large = IDEIconStyle.displayedSize(key: key, baseSize: base)
            let small = IDEIconStyle.displayedSize(key: key, baseSize: smallBase)
            let expected = smallBase / base
            check(close(small.width, large.width * expected)
                  && small.width == small.height,
                  "\(key) size scales proportionally with baseSize")
        }

        if failures == 0 {
            print("PASS IDE icon style: \(checks) checks")
        }
        exit(failures == 0 ? 0 : 1)
    }
}
