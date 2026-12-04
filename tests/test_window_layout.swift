import CoreGraphics
import Foundation

@main
enum WindowLayoutTestMain {
    static var failures = 0

    static func check(_ condition: Bool, _ message: String) {
        if !condition {
            failures += 1
            print("FAIL: \(message)")
        }
    }

    static func main() {
        let visible = CGRect(x: 0, y: 0, width: 1440, height: 875)
        let leftHalf = CGRect(x: 0, y: 0, width: 720, height: 875)
        let rightHalf = CGRect(x: 720, y: 0, width: 720, height: 875)
        let full = CGRect(x: 0, y: 0, width: 1440, height: 875)
        let floating = CGRect(x: 80, y: 60, width: 1100, height: 760)
        let manualHalf = CGRect(x: 100, y: 40, width: 720, height: 700)
        let manualLarge = CGRect(x: 40, y: 30, width: 1200, height: 800)

        check(WindowLayout.isTiled(frame: leftHalf, visibleFrame: visible), "left half")
        check(WindowLayout.isTiled(frame: rightHalf, visibleFrame: visible), "right half")
        check(WindowLayout.isTiled(frame: full, visibleFrame: visible), "full tile")
        check(!WindowLayout.isTiled(frame: floating, visibleFrame: visible), "floating minimum")
        check(!WindowLayout.isTiled(frame: manualHalf, visibleFrame: visible),
              "manually sized half with top gap")
        check(!WindowLayout.isTiled(frame: manualLarge, visibleFrame: visible),
              "ordinary large window")
        check(WindowLayout.minimumContentSize == CGSize(width: 1100, height: 760),
              "minimum size")

        if failures == 0 {
            print("PASS window layout: 7 geometry cases")
        }
        exit(failures == 0 ? 0 : 1)
    }
}
