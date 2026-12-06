# QUICK_SEEMD

macOS 萬用預覽與轉檔工具（Swift 5、SwiftUI、macOS 14+、約 35k 行）。全離線處理，不上傳任何檔案。

## 硬性限制

- **PDF 編輯不能只蓋白框。** 被修改或塗白的原文字必須從內容串流真正移除（含不可見的 OCR 文字層、`/ActualText` 替代文字），存檔後要重新驗證。這條同時寫在 README 裡對使用者承諾，不能打折。
- **新增相依套件只用 Apache / BSD / MIT / LGPL。** 不用 AGPL（Ghostscript、MuPDF）。
- **架構改動要先經擁有者同意**（引擎介面、XPC、樣本庫）。
- **自簽憑證與鑰匙圈只讀路徑**，不輸出、不複製其內容。
- **不 commit、不 push，除非被明確要求。**

## 建置與驗證

```bash
scripts/build.sh      # 編譯 Release 並用本機憑證簽署，最後一行輸出 APP=<路徑>
scripts/install.sh    # 編譯 + 裝到 /Applications + 啟用擴充
scripts/uninstall.sh
```

**`scripts/release.sh <版本>` 會 push 到 origin/main 並建立 GitHub Release，沒有確認提示。** 不要試跑。

版本號來自 `VERSION`，`QS_VERSION=x.y.z` 可暫時覆寫。編譯記錄在 `build/build.log`。

### 沒有 XCTest

整個專案**沒有任何測試 target**。驗證靠 `Tools/` 下手寫的 CLI 檢查程式，用 `xcrun swiftc` 直接編譯原始碼來跑。不要憑印象寫指令，照 README「開發測試」或下表抄。

| 改了什麼 | 跑什麼 |
|---|---|
| `App/Tools/PDF/` 的編輯功能 | `pdf-edit-check`（改字、塗白、再編輯、像素比對、變造內容）；互動改動再跑 `pdf-edit-ui-check` |
| `App/Tools/Office/` 的 PDF 轉 Word／Excel（表格、版面） | `pdf-table-check`（框線／合併儲存格／無框線／防誤判，指令見 README「開發測試」） |
| 單一工具或轉換 | `qs-tool` 不開介面執行，檢查輸出檔 |
| `App/Converter/` | `qs-convert --list` / `--backends` / 實際轉一個檔 |
| `CVProcess`（外部指令執行器，28 處共用） | `process-check`（逾時、取消、SIGKILL、孫程序佔住管線、取消時整個 process group 一起終止） |
| 不確定影響範圍、交付前 | `scripts/check.sh`（全部檢查；`--app` 加 xcodebuild；`--no-gui` 跳過需要視窗的檢查，CI 用） |
| `Core/` 預覽渲染 | `qs-render <檔案> <輸出資料夾>`，用瀏覽器看產出的 HTML |
| UI、`App/Shell/`、整體 | `xcodebuild -scheme QUICK_SEEMD -configuration Debug build` |

```bash
# 只編譯某一分類的工具來測（例：PDF）
echo 'enum HarnessTools { static let tools = PDFToolCatalog.tools }' > /tmp/H.swift
xcrun swiftc -O App/Converter/*.swift App/Tools/Framework/*.swift App/Tools/PDF/*.swift \
  Shared/*.swift Tools/qs-tool/main.swift /tmp/H.swift -o /tmp/qs-tool
/tmp/qs-tool --list

# 預覽核心可單獨編譯，不需要整個 App target
xcrun swiftc -O Core/*.swift Tools/qs-render/main.swift -o /tmp/qs-render

# 用 App 本身在背景執行工具（自動化權限會記在 App 名下，不是 Terminal）
open -n -W /Applications/QUICK_SEEMD.app --args \
  --qs-run office.to-pdf --qs-out /tmp/out --qs-result /tmp/r.json --qs-files 報告.docx
```

沒跑到的檢查要明說，不要說「應該可以」。

## 架構要點

```
App/Shell/              主視窗、選單列、設定、自動更新
App/Tools/Framework/    ToolDefinition / ToolSession / ToolJob / ToolContext
App/Tools/UI/           工具大廳、工具頁、背景佇列、拖曳輪盤
App/Tools/{PDF,Office,Image,Media,Other}/
App/Converter/          萬用格式轉換引擎
Core/                   預覽渲染核心（App 與 PreviewExtension 共用）
Shared/                 右鍵與輪盤動作清單（App 與 FinderExtension 共用）
Tools/                  CLI 檢查工具
```

- **`.xcodeproj` 用資料夾同步**（`PBXFileSystemSynchronizedRootGroup`），新增檔案不必改專案檔。`Core` 掛在 App + Preview 兩個 target，`Shared` 掛在 App + Finder。改這兩個目錄時要確認兩邊都編得過（`swiftc -application-extension -typecheck Core/*.swift`）。
- **`PTPDFWriter.swift` 是自製的低階 PDF 複製器**，存在理由是 PDFKit 在刪頁／合併時會破壞隱藏文字層（看起來正常，複製搜尋變亂碼）。不要為了省事改回 PDFKit 寫出。
- **工具一律從 `ToolRegistry.all` 查**，右鍵動作、`--qs-run`、工具大廳共用同一份清單。新增工具要同步更新 `Shared/QuickActions+分類.swift`，否則右鍵選單會缺項。
- **本機自簽憑證**（`scripts/sign.sh`）讓每次重編譯的 App 在 macOS 眼中是同一個，TCC 權限不必重給。改用臨時簽署會導致每次重編譯都重新要權限。

### 兩套重複實作（已知技術債）

- **行程執行器**：`CVProcess`（Converter 用，可選逾時、取消／逾時對整個 process group 先 SIGTERM 再 SIGKILL（孫程序一起結束）、事件式讀取管線，可逐行回呼）vs `OTProcess`（Office 用，輸出寫暫存檔、輪詢等待）。兩者取消／逾時都對整個 process group 送訊號；Converter 不能反過來依賴 Office 的 `OT*`（qs-tool／pdf-edit-check 不編 Office）。
- **LibreOffice 驅動**：`CVExternalTools.sofficeArguments` vs `OTLibreOffice.arguments`，兩者在 `--nolockcheck`、profile URL 編碼、逾時上都不一致，Converter 那份比較差。

改到這些區域時，優先往 `OT*` 的做法收斂，不要再加第三套。

## 已知的嚴重問題

2026-10 的全專案審查找到 21 項 Critical，以下經實測重現，修改相關程式碼時要留意不要讓情況更糟：

**預覽核心（`Core/`）— 按空白鍵即觸發，無需使用者操作**
- `QSMarkdown.swift:128` 原始 HTML 直通輸出；`.ipynb` 的 `text/html` 與 SVG 同樣直通（`QSPreviewEngine.swift:234`）
- `QSArchive.swift:31 / :123 / :267` 各有一個 <2KB 檔案即可觸發的當機
- `QSArchive.swift:443` 遞迴無深度上限 → SIGSEGV（Quick Look 擴充堆疊只有 512 KB）
- `QSData.swift:82` CSV 欄數無上限：204 KB 輸入 → 3.6 GB HTML、RSS 7.2 GB
- `QSSQLite.swift:61` 無 progress handler：遞迴 CTE view 會無限迴圈

**PDF 編輯**
- `PTEdit.swift:382` 驗證用字數比較而非身分比較；`:399` 單字元編輯完全跳過驗證。兩者疊加使「舊字真正移除」的保證失效。

**自動更新**
- `AppUpdater.swift:344` `requirement` 為 nil 時退化成「任何有效簽章皆可」
- 驗證過的 bundle 在使用者可寫目錄停留最多 60 秒，安裝腳本不再驗證
- DMG 走 `URLSession` 下載，不會有 quarantine，Gatekeeper 完全不介入 → codesign 是唯一防線

重現用的語料在 `/private/var/folders/.../T/opencode/qsrev/`（`a.zip`、`b.zip`、`c.tar`、`deep3.zip`、`bomb.csv`、`evil.db`、`x.ipynb`），值得收進 `Samples/` 當回歸測試。

## 慣例

- 註解與使用者字串用繁體中文，4 空格縮排。
- 錯誤不要用 `try?` 吞掉——這個專案已經有多處因此把失敗變成「靜默的錯誤結果」。
- 外部行程一律用 `Process` + 絕對路徑 + 參數陣列，**不要組 shell 字串**（目前全專案無 shell 注入，維持住）。
- 輸出檔案一律經 `CVFileNaming.commit`，它用 `renamex_np(RENAME_EXCL)` 保證絕不覆蓋既有檔案，同名自動加編號。不要繞過它自己寫檔。

## 進度與決策

此倉庫屬他人，協作者身分。進度與決策記在 `ClaudeVault/QUICK_SEEMD/`，依上層 `CLAUDE.md` 讀寫。本機專用筆記見 `CLAUDE.local.md`。
