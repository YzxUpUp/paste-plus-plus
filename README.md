# Paste++

[中文](#中文) · [English](#english)

## 中文

Paste++ 是一个 macOS 菜单栏工具，用来搜索、收藏和粘贴复制过的文本。

### 下载

从 [GitHub Releases](https://github.com/YzxUpUp/paste-plus-plus/releases/latest) 下载 macOS 通用版 ZIP，解压后将 `Paste++.app` 拖到「应用程序」。支持 macOS 14 或更新版本，适用于 Apple 芯片和 Intel Mac。

下载版未经 Apple 公证。如果首次打开时系统提示无法验证开发者，请确认下载来源和发布页上的 SHA-256 后，参阅 [Apple 的打开说明](https://support.apple.com/zh-cn/102445)。

### 构建和启动

需要 macOS 14 或更新版本，以及带有 Swift 6 的 Xcode Command Line Tools。在项目目录运行：

```bash
./build.sh
open 'Paste++.app'
```

脚本会为当前电脑的架构构建应用；若当前项目目录下的 `Paste++.app` 正在运行，脚本会在构建完成后自动退出旧进程并重启新版（如需跳过自动重启，可设置 `PASTEPLUSPLUS_NO_RESTART=1`）。首次启动后，从 macOS 菜单栏打开 Paste++。

其他常用脚本命令：

```bash
./test.sh                # 运行核心逻辑单元测试（历史去重、分词搜索、大小上限、快捷键与剪贴板过滤）
./build.sh --universal   # 本地构建 Apple 芯片 + Intel 双架构通用版 Paste++.app
./build.sh --release     # 在 dist/ 生成带 SHA-256 的通用版发布 ZIP（不影响本机运行中的 Paste++）
```

#### 避免每次更新重复授权辅助功能

默认构建使用临时签名（ad-hoc），每次重新编译后应用的签名哈希都会变化，macOS 辅助功能权限会失效。可以在本机创建一张自签名代码签名证书，让后续更新自动沿用授权（首次从临时签名切换到证书签名时，仍需在辅助功能中移除旧条目并重新授权一次）：

1. 打开系统自带的「钥匙串访问」（Keychain Access），在顶部菜单选择「钥匙串访问 → 证书助理 → 创建证书…」。
2. 名称填写 `Paste++ Local`，身份类型选择「自签名根证书」，证书类型选择「代码签名」，点击创建并完成。
3. 在「钥匙串访问 → 登录 → 证书」中双击 `Paste++ Local`，展开「信任」，将「代码签名」设为「始终信任」并关闭保存（可用 `security find-identity -v -p codesigning` 确认已出现 `Paste++ Local`）。
4. 之后直接运行 `./build.sh` 即可：脚本会自动检测并使用 `Paste++ Local` 签名；如果使用其他证书名，也可通过 `PASTEPLUSPLUS_SIGN_IDENTITY='你的证书名' ./build.sh` 指定。
5. 如果你是从 GitHub Releases 下载预构建 ZIP 更新，也可以在替换 `/Applications/Paste++.app` 后运行 `codesign --force --sign "Paste++ Local" /Applications/Paste++.app` 用同一张本机证书重签名，从而沿用授权。

### 使用方法

1. 复制文本后，按 **⌘⇧V** 打开查询窗口，也可以从菜单栏选择「打开历史记录」。
2. 「历史」默认保留最近 100 次不重复的文本复制（重复复制同一内容会自动置顶，单条超过 1 MB 的超大文本会自动跳过以保持流畅）。历史页左下角显示当前条数和上限，满额时提示新记录会替换最旧的记录。输入关键词搜索（支持空格分隔多关键词 AND 匹配并在列表与预览区高亮命中词），按 **↑ / ↓** 选择并在预览区查看多行内容及复制时间/字数，再按回车或双击粘贴。按 **Tab**、**⌘1 / ⌘2** 或在搜索框为空时按 **← / →** 切换标签，按 **Esc** 关闭窗口。
3. 在「历史」中选中一条记录，点击「收藏」或按 **⌘S** 即可收藏。切换到「收藏」标签即可搜索和粘贴收藏。收藏条数不限，清空历史或新记录覆盖旧历史时，收藏仍会保留。选中收藏后，点击右下角「删除」、搜索框为空时按 **⌫**，或在搜索时按 **⌘⌫** 可删除；删除前会再次确认，历史记录不受影响。

点击查询窗口右上角的齿轮，或在菜单栏选择「设置…」，可以自定义快捷键、切换外观、切换视图布局（左右视图 / 上下视图）、开关「液态玻璃」、调整历史记录上限、开关「开机自动启动」与「点击外部自动收起」，或清空历史。外观默认跟随系统，视图布局默认左右双栏，「液态玻璃」默认开启（macOS 26/27 使用原生 Liquid Glass，macOS 14/15 自动回退为毛玻璃材质），历史记录上限可设置为 100 到 9999 条。若把上限调到当前条数以下，会先提示将从最旧的记录开始删除到新上限，二次确认后才生效。

首次读取剪贴板时，macOS 可能会弹出权限提示。要让 Paste++ 自动粘贴到原应用，在齿轮菜单中选择「授权自动粘贴…」，并在「系统设置 → 隐私与安全性 → 辅助功能」允许 Paste++。应用会检测授权并恢复自动粘贴，必要时自动重新打开。可在同一个菜单点「关闭自动粘贴」，之后选中记录时自行按 **⌘V** 粘贴。临时签名的版本更新后如果需要重新授权，请移除旧的辅助功能条目并添加当前的 `Paste++.app`。

### 记录管理与隐私

- 在「历史」中点击「删除」或按 **⌫** 删除单条记录，搜索时用 **⌘⌫**。确认后只删除历史，保留收藏。
- 菜单栏或齿轮菜单中选择「暂停记录」，可暂停 5 分钟、30 分钟或直到手动恢复。暂停状态跨重启保留，恢复时跳过剪贴板现有内容。暂停期间仍能搜索和粘贴旧记录。
- 「应用黑名单」可添加当前应用、选择其他应用或移除已添加的应用。仅影响之后的复制。新记录显示来源图标，搜索框右侧可按应用筛选。旧记录没有来源信息。
- 来源按检测到剪贴板变化时的前台应用推断，后台写入、快速切换应用时可能误判。处理敏感信息前建议暂停记录。
- 长文本自动定位搜索结果，**⌘G** / **⇧⌘G** 循环跳转，点击「全文」展开。「粘贴」始终使用完整原文。

历史和收藏保存在本机的 `~/Library/Application Support/Paste++/`。应用会跳过剪贴板上明确标记为保密的内容。

### 1.5 存储与迁移

- 首次启动时自动从 `history.json` 和 `favorites.json` 导入历史与收藏，保留原顺序、复制时间和来源。导入完成后使用 `history.sqlite3`，每次只更新变化的条目，并在同一事务中更新 `history.sqlite3.backup`。搜索和长文本预览准备在后台执行。
- 在「设置 → 存储与自动清理」中查看文本用量、选择保留时间（1、7、30、90 天或永久）和容量（10、50、100、250、500 MiB 或不限）。默认永久、不限容量，已有条数上限仍然有效。按复制时间计算过期，启动时和运行期间每分钟检查。超出容量时先淘汰旧历史。新规则会立即删除记录时，应用先显示数量并请求确认。
- 容量只计历史文本的 UTF-8 字节数。收藏、数据库开销、镜像和旧文件不计入。删除历史、自动清理或清空历史均不影响收藏。
- 读取失败会停止写入。菜单栏「历史读取失败 · 恢复…」可用备份恢复历史和收藏，或在主库正常时重建备份。替换前会归档原文件。迁移前若旧历史损坏，可从 `history.json.backup` 恢复。旧收藏损坏时需先修复收藏文件。
- **旧 JSON 文件保留升级时的快照**，之后不会同步新版的新增或删除操作。降级只能看到旧快照，重新升级不会自动合并旧版新增的数据。旧 JSON 和 `*.damaged-*` 归档可能含有敏感内容，清空历史不会删除这些文件。确认无需回退后可自行移除旧快照。请保留 `history.sqlite3.migrated`，以免主库和备份同时丢失时误导入旧记录。

### 许可证

[MIT](LICENSE)

## English

Paste++ is a macOS menu bar app for searching, saving, and pasting text from your clipboard history. The app's interface is currently in Chinese. The Chinese labels below match the controls you'll see.

### Download

Get the universal macOS ZIP from [GitHub Releases](https://github.com/YzxUpUp/paste-plus-plus/releases/latest), extract it, and drag `Paste++.app` to Applications. Paste++ supports macOS 14 or later on Apple silicon and Intel Macs.

The download is not notarized by Apple. If macOS can't verify the developer on first launch, check the download source and the SHA-256 on the release page, then see [Apple's instructions for opening the app](https://support.apple.com/en-us/102445).

### Build and launch

You need macOS 14 or later and Xcode Command Line Tools with Swift 6. Run these commands from the project directory.

```bash
./build.sh
open 'Paste++.app'
```

The script builds the app for your Mac's architecture. If `Paste++.app` from this directory is already running, the script quits it cleanly and relaunches the new build automatically (set `PASTEPLUSPLUS_NO_RESTART=1` to skip auto-restart). Once it launches, look for Paste++ in the menu bar.

Additional helper commands:

```bash
./test.sh                # Run unit tests (deduplication, multi-keyword search, size cap, shortcuts, clipboard)
./build.sh --universal   # Build a local universal (Apple silicon + Intel) Paste++.app
./build.sh --release     # Package a universal release ZIP with SHA-256 into dist/
```

#### Retain Accessibility permission across updates

By default, `./build.sh` uses ad-hoc signing (`-`), whose binary hash changes on every rebuild and invalidates macOS Accessibility permission. You can create a local self-signed code signing certificate so subsequent updates retain the permission automatically (switching from ad-hoc signing to the certificate requires removing the old Accessibility entry and granting permission once):

1. Open **Keychain Access**, then choose **Keychain Access → Certificate Assistant → Create a Certificate…** from the menu bar.
2. Enter `Paste++ Local` as the Name, choose **Self Signed Root** for Identity Type, and **Code Signing** for Certificate Type, then click **Create** and **Done**.
3. In **Keychain Access → login → Certificates**, double-click `Paste++ Local`, expand **Trust**, set **Code Signing** to **Always Trust**, and close the window to save (verify with `security find-identity -v -p codesigning`).
4. Run `./build.sh` as usual: it automatically detects and signs with `Paste++ Local`. To use another certificate name, pass `PASTEPLUSPLUS_SIGN_IDENTITY='Your Cert Name' ./build.sh`.
5. If you update from the prebuilt GitHub Releases ZIP instead of building from source, you can also re-sign `/Applications/Paste++.app` with the same local certificate after replacing it: `codesign --force --sign "Paste++ Local" /Applications/Paste++.app`.

### Use Paste++

1. After copying text, press **⌘⇧V** to open the search window. You can also select **Open History** (「打开历史记录」) from the menu bar.
2. The **History** tab (「历史」) keeps the last 100 unique text copies by default (re-copying an existing item moves it to the top, and single clips over 1 MB are skipped to stay responsive). The bottom left shows the current count and limit. When history is full, new entries replace the oldest ones. Enter space-separated search keywords (all terms are matched and highlighted in both the list and preview pane), use **↑ / ↓** to select an entry and inspect its multi-line preview, timestamp, and character count, then press **Return** or double-click to paste. Press **Tab**, **⌘1 / ⌘2**, or **← / →** (when the search box is empty) to switch tabs, and press **Esc** to close the window.
3. To save an entry, select it in History and press **⌘S** or click **Save** (「收藏」). Switch to the **Favorites** tab (「收藏」) to search and paste saved entries. Favorites have no count limit and stay saved when you clear history or older entries roll off. Select a favorite and click **Delete** (「删除」) at the bottom-right, press **⌫** when the search box is empty, or press **⌘⌫** while searching to remove it; a confirmation is required and history is left untouched.

Click the gear in the upper-right corner of the search window, or choose **Settings** (「设置…」) from the menu bar, to customize the shortcut, change the appearance, switch layout (**Side-by-Side** / **Stacked**, 「左右视图 / 上下视图」), toggle **Liquid Glass** (「液态玻璃」), set the history limit, toggle **Launch at Login** (「开机自动启动」) or **Auto-Hide on Click Outside** (「点击外部自动收起」), or clear history. Appearance follows the system by default, layout defaults to Side-by-Side, and Liquid Glass is enabled by default (using native Liquid Glass on macOS 26/27 with an `NSVisualEffectView` fallback on macOS 14/15). You can set the history limit to any whole number from 100 to 9,999. If you set the limit below the current entry count, Paste++ warns that the oldest entries will be removed down to the new limit and applies the change only after a second confirmation.

macOS may ask for clipboard access the first time Paste++ reads it. To paste into the previous app automatically, choose **Authorize Auto-Paste** (「授权自动粘贴…」) from the gear menu and allow Paste++ under **System Settings → Privacy & Security → Accessibility**. Paste++ checks for the grant and reopens itself if macOS requires a fresh process. Choose **Disable Auto-Paste** (「关闭自动粘贴」) to paste manually with **⌘V** after selecting an entry. If an ad-hoc signed update needs a fresh grant, remove the old Accessibility entry and add the current `Paste++.app`.

Use **Delete** (or **⌘⌫** while searching) to remove a history entry without removing its favorite. For long clips, use **⌘G** and **⇧⌘G** to navigate matches and 「全文」 to expand. Filter by app on the right of the search field.

The menu bar and settings offer 「暂停记录」 (pause for 5 minutes, 30 minutes, or until resumed) and 「应用黑名单」 (exclude apps). Pauses persist across restarts. Resuming skips the current clipboard. App attribution uses the foreground app when a change is detected. Background writes and rapid switching can be misattributed. Pause before copying sensitive data.

### Storage and migration in 1.5

On first launch, Paste++ imports `history.json` and `favorites.json` into `history.sqlite3` and preserves order, timestamps and sources. Each change updates the affected rows and the local mirror `history.sqlite3.backup` in one transaction. Search and long-preview preparation run in the background.

Settings → 「存储与自动清理」 shows text usage. Optionally expire history after 1, 7, 30 or 90 days or cap it at 10, 50, 100, 250 or 500 MiB. Both policies default to off. The existing count limit still applies. Expiry runs on launch and every minute. Only history text counts toward the UTF-8 byte limit. Favorites, database overhead, mirrors and archives are excluded. Changes that immediately remove entries require confirmation.

If loading fails, recording stops. The menu bar recovery item can restore both history and favorites from the mirror or rebuild a damaged mirror from a healthy database. Original JSON files are retained as a snapshot for rollback. Changes after migration do not sync back, and subsequent upgrades do not merge new entries made in an older version. Clear History leaves legacy snapshots and `*.damaged-*` archives intact. Remove sensitive archives manually when no longer needed. Keep the `history.sqlite3.migrated` marker to prevent stale imports if both databases are lost.

History and favorites are stored locally in `~/Library/Application Support/Paste++/`. Paste++ skips clipboard items explicitly marked as confidential.

### License

[MIT](LICENSE)
