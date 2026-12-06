#!/bin/bash
# 一次跑完 Tools/ 下所有命令列檢查（不簽章、不安裝、不碰 /Applications）。
# 用法：scripts/check.sh [--app] [--no-gui]
#   --app     另外跑 xcodebuild Debug 編譯整個 App
#   --no-gui  跳過需要視窗伺服器的檢查（pdf-edit-ui-check、wheel-check、runner-check），給 CI 用
# 結果與暫存檔在 $TMPDIR/qs-check；任一項失敗時結束碼為 1。
set -uo pipefail
cd "$(dirname "$0")/.."
OUT="${TMPDIR:-/tmp}/qs-check"
rm -rf "$OUT"; mkdir -p "$OUT/bin"
failed=()
app=0; gui=1
for arg in "$@"; do
    case $arg in
        --app) app=1 ;;
        --no-gui) gui=0 ;;
        *) echo "未知參數：$arg"; exit 2 ;;
    esac
done

step() {   # step <名稱> <指令...>：記錄並顯示輸出最後幾行
    local name=$1; shift
    printf '== %s … ' "$name"
    local start=$SECONDS
    if "$@" > "$OUT/$name.log" 2>&1; then
        echo "通過（$((SECONDS - start)) 秒）"
    else
        echo "失敗（記錄：$OUT/$name.log）"
        tail -n 15 "$OUT/$name.log" | sed 's/^/   /'
        failed+=("$name")
    fi
}
swiftc() { xcrun swiftc -O "$@"; }

CONVERTER=(App/Converter/*.swift)
PDF=("${CONVERTER[@]}" App/Tools/Framework/*.swift App/Tools/PDF/*.swift Shared/*.swift)
sed '/^@main/d' App/Shell/AppMain.swift > "$OUT/AppMain.swift"
APP=($(find App -name '*.swift' ! -name AppMain.swift) Core/*.swift Shared/*.swift "$OUT/AppMain.swift")

# 預覽核心也掛在擴充裡，要用擴充的限制編得過；每個樣本都要渲染成功
step core-typecheck xcrun swiftc -application-extension -typecheck Core/*.swift
render_samples() {
    swiftc Core/*.swift Tools/qs-render/main.swift -o "$OUT/bin/qs-render" &&
    "$OUT/bin/qs-render" Samples/* "$OUT/render" &&
    [ "$(find "$OUT/render" -maxdepth 1 -name '*.html' | wc -l)" -ge "$(ls Samples | wc -l)" ]
}
step core-render render_samples

# 依序編譯檢查程式，避免多個 swiftc 同時吃滿 CPU 與記憶體
build() { local name=$1; shift; swiftc "$@" Tools/"$name"/main.swift -o "$OUT/bin/$name" > "$OUT/build-$name.log" 2>&1; }
printf '== 編譯檢查程式 … '; start=$SECONDS
build process-check "${PDF[@]}" App/Tools/Office/*.swift
build pdf-edit-check "${PDF[@]}"
build pdf-table-check "${PDF[@]}" App/Tools/Office/*.swift
if [ $gui = 1 ]; then
    build pdf-edit-ui-check "${PDF[@]}"
    build wheel-check "${APP[@]}"
    build runner-check "${APP[@]}"
fi
echo "完成（$((SECONDS - start)) 秒）"

bin() {   # bin <名稱> [參數...]：沒編出來就顯示編譯錯誤
    local name=$1; shift
    [ -x "$OUT/bin/$name" ] || { grep -m 10 ' error:' "$OUT/build-$name.log"; return 1; }
    "$OUT/bin/$name" "$@"
}
step process-check bin process-check
t_pdf_edit() { KEEP_DIR="$OUT/pdf-edit" bin pdf-edit-check; }
step pdf-edit-check t_pdf_edit
step pdf-table-check bin pdf-table-check
if [ $gui = 1 ]; then
    step pdf-edit-ui-check bin pdf-edit-ui-check "$OUT/pdf-edit/sample.pdf"   # 用 pdf-edit-check 產生的虛構樣本
    step wheel-check bin wheel-check
    step runner-check bin runner-check
fi

if [ $app = 1 ]; then
    step xcodebuild xcodebuild build -project QUICK_SEEMD.xcodeproj -scheme QUICK_SEEMD -configuration Debug \
        -destination 'platform=macOS' -derivedDataPath "$OUT/DerivedData" CODE_SIGNING_ALLOWED=NO
fi

if [ ${#failed[@]} -eq 0 ]; then echo "全部通過"; else echo "失敗：${failed[*]}"; exit 1; fi
