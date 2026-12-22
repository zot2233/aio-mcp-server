#!/bin/sh
# Swift 测试入口：把 tests/ 下的 @main Swift 用例编译并运行。
#
# 用法：
#   scripts/run_swift_tests.sh
#
# 退出码：0 = 全部通过；非 0 = 有用例编译失败或断言失败。
# 每个用例是一个独立的 @main 程序，必须单独编译（两个 @main 不能链在一起）。
set -eu
cd "$(dirname "$0")/.."

SDK=$(xcrun --sdk macosx --show-sdk-path)
BIN_DIR=$(mktemp -d "${TMPDIR:-/tmp}/aio-swift-tests.XXXXXX")
trap 'rm -rf "$BIN_DIR"' EXIT

# 用例名 → 依赖源文件（相对仓库根）。新增 Swift 用例必须在这里登记依赖，
# 否则该用例会被跳过并打印警告，不会静默消失。
case_deps() {
    case "$1" in
        test_window_layout) echo "gui/WindowLayout.swift" ;;
        test_l10n) echo "gui/L10n.swift" ;;
        test_client_catalog) echo "gui/ClientCatalog.swift gui/IDEIconStyle.swift" ;;
        test_ide_icon_style) echo "gui/IDEIconStyle.swift gui/ClientCatalog.swift" ;;
        test_icon_assets) echo "gui/IDEIconStyle.swift gui/ClientCatalog.swift" ;;
        test_main_window_visibility) echo "gui/MainWindowVisibility.swift" ;;
        test_help_hover) echo "gui/HelpHover.swift gui/RuntimeDiag.swift" ;;
        *) echo "" ;;
    esac
}

total=0
passed=0
failed=0
skipped=0

for test_src in tests/test_*.swift; do
    [ -e "$test_src" ] || continue
    name=$(basename "$test_src" .swift)
    deps=$(case_deps "$name")
    if [ -z "$deps" ]; then
        echo "SKIP $name: 未登记依赖源文件，请在 scripts/run_swift_tests.sh 的 case_deps() 里补一行"
        skipped=$((skipped + 1))
        continue
    fi

    total=$((total + 1))
    bin="$BIN_DIR/$name"
    echo "=== $name ==="
    # shellcheck disable=SC2086
    if ! swiftc -sdk "$SDK" -O "$test_src" $deps -o "$bin"; then
        echo "FAIL $name: 编译失败"
        failed=$((failed + 1))
        continue
    fi
    if "$bin"; then
        passed=$((passed + 1))
    else
        echo "FAIL $name: 断言未通过"
        failed=$((failed + 1))
    fi
done

echo "swift tests: ${passed}/${total} passed, ${failed} failed, ${skipped} skipped"
[ "$failed" -eq 0 ] || exit 1
[ "$total" -gt 0 ] || { echo "swift tests: 没有可执行的用例"; exit 1; }
[ "$skipped" -eq 0 ] || { echo "swift tests: 有 ${skipped} 个用例未登记依赖源文件，未编译未运行"; exit 1; }
exit 0
