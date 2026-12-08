# 02 · 发布设计：GitHub Release 与自动更新

> 范围：代码上传 GitHub 后，如何打 tag 自动构建并发布 Release，以及服务端 / App 如何检查并更新。
> 实现：`.github/workflows/release.yml`（发布）、`.github/workflows/ci.yml`（main 分支检查）、`server/installer/lfb-server.iss`（安装包）。只做 Android，不涉及 iOS。

## 1. 仓库结构

现有 monorepo（`server/` + `app/` + `docs/`）可直接支持 Release，**无需调整目录**，仅补充：

| 文件 | 作用 |
| ---- | ---- |
| `.github/workflows/release.yml` | push tag `v*` 触发构建与发布 |
| `.github/workflows/ci.yml` | push / PR 到 main：服务端 gofmt、go vet、go test（windows-latest）；App dart format、flutter analyze、flutter test（ubuntu-latest） |
| `.gitignore`（根目录） | 忽略 Go 的 `dist/`、Flutter 的 `build/` `.dart_tool/` `.flutter-plugins*`、运行数据 `data/`、签名文件 `*.jks` `key.properties` |
| 版本来源 | **以 git tag 为准**，不另设 `VERSION` 文件（避免两处不一致）；本地开发版本默认 `dev` |

## 2. 版本策略

服务端与 App **共用同一版本号、同一 tag**（如 `v1.2.0`），遵循语义化版本。

| 项 | 约定 |
| ---- | ---- |
| 理由 | 接口协议同步演进，一个号即可对应一套兼容的服务端 + App，简单 |
| 格式 | `vMAJOR.MINOR.PATCH`；预发布用 `v1.2.0-beta.1`（Release 标记为 prerelease） |
| MAJOR | 接口不兼容变更（需同时升级两端） |
| MINOR / PATCH | 向后兼容的功能 / 修复 |
| Go 注入 | `go build -ldflags "-s -w -H windowsgui -X main.version=1.2.0"` |
| Flutter 注入 | `flutter build apk --build-name=1.2.0 --build-number=${{ github.run_number }}`（覆盖 `pubspec.yaml` 中 version） |

> 注：Android 的 `versionCode` 必须单调递增，用 `run_number` 可保证；分 abi 构建时 Flutter 会自动给不同 abi 加偏移。

## 3. CI 流程

```
push tag v* ──┬─> job server (windows, Go 编译 + Inno Setup 打安装包) ──┐
              └─> job app    (ubuntu, Flutter APK)                     ──┴─> job release (汇总产物 → checksums → 发布)
```

| Job | 内容 | 产物 |
| ---- | ---- | ---- |
| server | windows-latest：`setup-go`（`go-version-file: server/go.mod`）→ `go test ./...` → `go build -trimpath -ldflags "-s -w -H windowsgui -X main.version=<版本>"` → `iscc /DAppVersion=<版本> installer\lfb-server.iss`（Inno Setup 6 为 runner 预装，`iscc` 在 PATH 中；在 pwsh 中执行，避免 Git Bash 把 `/D` 当路径转换） | `lfb-server-setup-<版本>.exe`（安装包） |
| app | ubuntu-latest：Java 17（temurin）+ `subosito/flutter-action`（stable，固定 3.50.1）→ 从 Secrets 写入 keystore 与 `key.properties` → `flutter build apk --release --split-per-abi --target-platform android-arm,android-arm64 --build-name=<版本> --build-number=<run_number>` → 把 `app-<abi>-release.apk` 改名 | `lfb-app-arm64-v8a.apk`、`lfb-app-armeabi-v7a.apk`（x86_64 不发布） |
| release | 下载两个 artifact → `sha256sum lfb-server-setup-*.exe lfb-app-*.apk > checksums.txt` → `softprops/action-gh-release` 上传，`generate_release_notes: true`；tag 含 `-`（如 `v0.1.0-beta.1`）时 `prerelease: true` | GitHub Release 页面 |

`<版本>` 为 tag 去掉前缀 `v`。资产名必须与 `server/internal/update` 的识别规则一致：安装包 `lfb-server-setup-*.exe`、APK `lfb-app-<abi>.apk`、`checksums.txt`（`<sha256>  <文件名>`）。

第三方 action 均固定主版本：`actions/checkout@v7`、`actions/setup-go@v7`、`actions/setup-java@v6`、`subosito/flutter-action@v2`、`actions/upload-artifact@v7`、`actions/download-artifact@v8`、`softprops/action-gh-release@v3`（2026-11 时的最新主版本）。workflow 顶层权限 `contents: read`，只有 release job 为 `contents: write`。

APK 签名：

| Secret | 说明 |
| ---- | ---- |
| `ANDROID_KEYSTORE_BASE64` | `release.jks` 的 base64，CI 中解码回 `app/android/release.jks` |
| `ANDROID_KEYSTORE_PASSWORD` / `ANDROID_KEY_ALIAS` / `ANDROID_KEY_PASSWORD` | CI 中写入 `app/android/key.properties`（`storeFile=release.jks`，相对 `app/android/`），由 `app/android/app/build.gradle.kts` 读取；任一 Secret 为空时 job 失败 |

- `key.properties` 不存在时 release 构建回退到 debug 签名（便于本地开发）；本地要出正式签名的 APK，在 `app/android/key.properties` 中把 `storeFile` 写成 keystore 的绝对路径。
- keystore 为 PKCS12、RSA 4096、别名 `lfb`、有效期 30 年，存放在仓库之外（位置与备份见 07-notes §4）。

> keystore 务必离线备份：丢失后无法以同签名覆盖安装，用户只能卸载重装。

## 4. 发版操作

| 步骤 | 命令 / 动作 |
| ---- | ---- |
| 1 | 确认 main 分支已合并、测试通过 |
| 2 | `git tag -a v1.2.0 -m v1.2.0 && git push origin v1.2.0`（推送 tag 只需 contents 权限；推送 `.github/workflows/` 的改动才需要 workflow 权限） |
| 3 | 等待 Actions 完成，检查 Release 页面产物与 checksums |
| 4 | 如需修正：删除 Release 与 tag 后重打（仅限未被用户拉取前） |

## 5. 自动更新

### 5.1 服务端（Windows）

| 项 | 设计 |
| ---- | ---- |
| 检查时机 | 启动时 + 每 24h |
| 检查地址 | 当前为正式版：`GET https://api.github.com/repos/<owner>/<repo>/releases/latest`（GitHub 不返回预发布）；当前为预发布版（semver 带 `-` 后缀，如 `0.1.0-beta.1`）：`GET …/releases?per_page=20`，忽略草稿，在预发布与正式版中取 semver 最大者。所选 Release 的 `tag_name` 与本地 `main.version` 按 semver 比较（`0.1.0-beta.10 > 0.1.0-beta.9`，`0.1.0 > 0.1.0-beta.9`） |
| 更新通道 | 由服务端自身版本决定：正式版只看正式版；预发布版同时看预发布与正式版。管理页横幅、APK 缓存、`/api/app/latest`、`/api/app/apk/{abi}`、`update.mirror` 均基于选出的这一个 Release |
| 提示位置 | 本机管理网页 `http://localhost:8686/` 顶部横幅：新版本号、changelog（折叠）、“下载安装包”（新标签页打开）、“稍后提醒”（同一版本隐藏 1 天）；“当前版本”旁有“检查更新” |
| 接口（仅本机） | `GET /api/admin/update` → `{current, latest, hasUpdate, notes, installerUrl, releaseUrl, checkedAt, failed, disabled}`（`disabled`：`dev` 开发版 / `config` 已关闭）；`POST /api/admin/update/check` 立即检查（CSRF 同其他修改类接口） |
| 资产识别 | 安装包 `lfb-server-setup-*.exe`；APK `lfb-app-<abi>.apk`；`checksums.txt`（sha256sum 格式） |
| 第一期 | **仅提示 + 手动下载**（用户下载新安装包覆盖安装，配置与数据保留） |
| 后期：一键更新 | 下载 `setup.exe` → 校验 `checksums.txt` 中的 sha256 → 以 `/VERYSILENT /SUPPRESSMSGBOXES` 启动安装包 → 主进程退出 → Inno Setup 覆盖文件并在结束时重启服务端。有安装包后无需自写 updater |
| 开发版 | `version == "dev"` 时不检查 |

### 5.2 App（Android）

App 直接从 GitHub 检查与下载更新，不经电脑端（电脑端的 `/api/app/latest`、`/api/app/apk/{abi}` 与 APK 缓存仍保留，但 App 不再调用；服务端更新检查只用于电脑端自身更新与管理页横幅）。

| 项 | 设计 |
| ---- | ---- |
| 检查时机 | 连接电脑成功后 + 每 24h（`UpdateChecker`，整个进程一个每小时的定时器判断是否满 24h）；未连接电脑时停在连接中页（每次连接失败）或连接电脑页也自动检查（同样 24h 节流，只查 GitHub，不检查电脑端版本与 `minAppVersion`），之后连上电脑时换成该电脑重新检查一次（含电脑端兼容；“稍后”过的版本不再弹）；设置面板“检查更新”立即检查 |
| 检查地址 | 与 5.1 相同的通道规则，按 App 自身版本（`PackageInfo.version`）决定：正式版 `GET https://api.github.com/repos/tongxin-77/lan-file-browser/releases/latest`（404 = 尚无正式版，视为无更新）；预发布版（带 `-`）`GET …/releases?per_page=20`，忽略草稿，在预发布与正式版中取 semver 最大者。`tag_name` 用 `semver.dart` 与当前版本比较 |
| 请求 | 头 `Accept: application/vnd.github+json`、`User-Agent: lfb-app`，超时 15s；403 / 429 提示“GitHub 请求过于频繁，请稍后再试”；连不上 / 超时提示“无法访问 GitHub（可能需要代理）” |
| abi 选择 | `device_info_plus` 读取 `supportedAbis`，优先 `arm64-v8a`，否则按设备偏好顺序；资产名 `lfb-app-<abi>.apk`。没有匹配的 APK 时更新框只提示并给“在浏览器中打开下载页” |
| 校验 | 下载前取同一 Release 的 `checksums.txt`（sha256sum 格式）中该 APK 的 sha256，缺失则报错不下载；下载完校验，不符删除并提示重试 |
| 下载 | 从资产 `browser_download_url` 下载到应用缓存目录 `apk/`（每次下载前清空），显示已下 / 总大小与百分比，可取消。连接中途断开、超时（空闲 30s）或提前结束时自动重试，用 `Range: bytes=<已下>-` 续传（206 追加；服务端回 200 则从头下）；连续 5 次无进展才失败，失败 / 取消删除半截文件。HTTP 错误状态不重试 |
| 安装 | 校验通过后调用系统安装器：`REQUEST_INSTALL_PACKAGES` 权限，`FileProvider` 暴露缓存目录 `apk/`；首次需用户授予“安装未知应用” |
| 浏览器兜底 | 检查失败（设置面板）、下载失败、无匹配 APK 时提供“在浏览器中打开下载页”：经 MethodChannel `openUrl` 用系统浏览器打开该版本 Release 页面（`html_url`；检查失败时为 Release 列表页） |
| 提示方式 | 普通新版本：可关闭的对话框（“稍后”后本次运行不再自动提示该版本）；低于 `minAppVersion`：强提示（不可跳过；GitHub 不可达时仍弹出，只能去浏览器下载） |
| 手动检查 | 首页右上角“设置”面板显示当前 App 版本，“检查更新”：有新版弹更新框；已是最新、失败原因在面板内显示，失败时另给浏览器按钮。连不上电脑不影响检查（`/api/ping` 只用于 `minAppVersion` 与电脑端版本兼容）。未连接电脑时连接中页（“正在连接…”）与连接电脑页右上角也有同一“设置”入口（App 版本、检查更新、浏览器兜底；不显示“同步到电脑”），只查 GitHub |

**VPN 与 Wi-Fi 绑定**：App 在 Wi-Fi 下 `bindProcessToNetwork` 绑定 Wi-Fi 以绕过 VPN 连电脑（01 §7.1），访问 GitHub 也因此不走 VPN，国内网络下可能不可达。不为此改动绑定逻辑：失败时提示“可能需要代理”，并用系统浏览器兜底（浏览器是另一个进程，不受本 App 绑定影响）。

### 5.3 版本兼容

`/api/ping` 扩展返回：

```json
{ "id": "…", "name": "电脑名", "version": "1.2.0", "minAppVersion": "1.1.0", "needPair": false }
```

`minAppVersion` 为服务端代码常量 `api.MinAppVersion`（初值 `0.0.0`）：仅当服务端接口发生旧版 App 无法兼容的变更（删除/改名字段、改语义）时提升到第一个兼容的 App 版本；新增字段不提升。

| 情形 | 行为 |
| ---- | ---- |
| App 版本 < `minAppVersion` | App 强提示更新，从 GitHub 下载（5.2） |
| 服务端版本 < App 声明的 `minServerVersion`（App 内常量） | App 提示“请升级电脑端”，给出按 App 通道选出的 Release 页面链接（`html_url`；GitHub 不可达时为 Release 列表页） |
| 同 MAJOR 且满足以上 | 正常使用 |

### 5.4 网络与限流

| 问题 | 方案 |
| ---- | ---- |
| GitHub API 未鉴权限 60 次/小时/IP | 服务端启动时 + 24h 一次；App 直连 GitHub，每台手机连接后（或未连接时停在连接中页 / 连接页）+ 24h 一次，连上电脑时最多再查一次（加手动检查），远低于上限；结果缓存 1h（管理页 / App 请求距上次检查超过 1h 才在后台重新检查，“检查更新”按钮除外）；请求带 `User-Agent: lfb-server`（App 为 `lfb-app`）；App 遇 403 / 429 提示稍后再试 |
| 国内访问 GitHub 慢 / 不通 | `config.json` 的 `update.mirror`：把资产下载地址中的 `https://github.com/` 替换为该前缀（加速代理填 `https://代理/https://github.com/`，自建镜像按 GitHub 路径布局），为空时直连；API 请求不走镜像；下载后必须校验 sha256。`update.enabled`（默认 `true`）为 `false` 时不检查 |
| 检查失败 | 静默忽略，记录日志，不影响主功能 |

## 6. Windows 安装包（Inno Setup）

脚本位置：`server/installer/lfb-server.iss`。

| 项 | 设计 |
| ---- | ---- |
| 权限 | `PrivilegesRequired=admin`（添加防火墙规则需要管理员）；仅 x64 |
| 安装目录 | `C:\Program Files\LanFileBrowser\` |
| 数据目录 | `%APPDATA%\LanFileBrowser\`（配置、`devices.json`、`data.db`、无控制台运行时的日志 `logs\server.log`），缩略图缓存在 `%LOCALAPPDATA%\LanFileBrowser\`；与程序目录分开，覆盖安装不丢数据；卸载时询问是否删除这两个目录（默认“否”，静默卸载保留） |
| 防火墙 | 安装时 `netsh advfirewall firewall add rule`：入站 TCP 8686、UDP 8687（规则名 `LAN File Browser (TCP 8686)` / `(UDP 8687)`，限定程序 `lfb-server.exe`，所有网络类型），先删同名规则再添加；卸载时删除 |
| 开机自启 | 安装页可勾选（默认不勾），写入 `HKCU\Software\Microsoft\Windows\CurrentVersion\Run`，卸载时删除。**不做 Windows 服务**：服务以 SYSTEM 运行，看不到用户映射的网络盘，也无法显示托盘 |
| 开始菜单 | 启动服务端、“打开管理页”（`http://127.0.0.1:8686/` 的 URL 快捷方式）、卸载 |
| 安装完成 | 可选“启动并打开管理页”：以安装者本人（非提升权限）运行 `lfb-server.exe -no-browser`，等 `/api/ping` 就绪（最多约 10 秒）后打开管理页 |
| 运行形态 | 无控制台窗口（`-H windowsgui`）；日志写入数据目录 `logs\server.log`（超过 10MB 启动时轮换为 `.1`）；首次运行（数据目录下尚无 `config.json`）时自动用默认浏览器打开管理页，`-no-browser` 禁用。托盘图标（打开管理网页 / 显示二维码 / 退出）**尚未实现** |
| 图标 | `server/installer/lfb.ico`（图标 2，16–256 多尺寸）：安装包 `SetupIconFile`；exe 通过 `server/cmd/server/rsrc_windows_amd64.syso` 嵌入（`go run github.com/akavel/rsrc@v0.10.2 -arch amd64 -ico installer/lfb.ico -o cmd/server/rsrc_windows_amd64.syso` 生成，更换图标时重新生成） |
| 界面语言 | 简体中文：`server/installer/ChineseSimplified.isl`（Inno Setup 非官方翻译，官方安装包不带，随仓库提供），需 Inno Setup 6.5+ |
| 升级 | `AppId` 固定，同 AppId 覆盖安装。程序无窗口，`CloseApplications`（Restart Manager）关不掉它，改由 `[Code]` 的 `PrepareToInstall` 关闭：若有 `lfb-server.exe` 进程（WMI 按进程名查），先 `OpenEvent`+`SetEvent` 置位命名事件 `Local\LanFileBrowserShutdown`（服务端 `cmd/server/shutdownevent.go` 监听，收到后走与 Ctrl+C 相同的优雅退出），8 秒内未退出再 `taskkill /F /IM lfb-server.exe`，再等最多 10 秒；仍未退出则中止安装并提示到任务管理器结束。安装程序虽提权运行，但与用户同一登录会话，`Local\` 可互通；其他会话 / 用户的进程打不开事件，直接强杀。完成页“启动”选项不变；静默安装（`/SILENT`、`/VERYSILENT`，供一键更新）时若之前在运行，装完自动以原用户 `-no-browser` 重新启动 |
| 卸载 | 开始菜单 + “设置 → 应用”中的卸载项；卸载开始前（`usUninstall`）用与升级相同的方式关闭服务端，失败时提示（非静默）后继续卸载 |

本地编译安装包（在 `server/` 下）：`go build -ldflags "-s -w -H windowsgui -X main.version=0.1.0" -o dist/lfb-server.exe ./cmd/server`，再 `iscc /DAppVersion=0.1.0 installer\lfb-server.iss`，输出 `dist\lfb-server-setup-0.1.0.exe`。

> 安装包未做代码签名，首次运行 SmartScreen 会提示“未知发布者”，需点“仍要运行”；后期可考虑购买代码签名证书。

## 7. 实施分期

| 期 | 内容 |
| ---- | ---- |
| 一期 | `.gitignore`、release.yml、版本注入、APK 签名、checksums；服务端更新提示；`/api/ping` 返回版本 |
| 二期 | App 内检查更新 + 下载安装；`/api/app/latest` 代理；`minAppVersion` 强提示 |
| 三期 | 服务端自动替换 exe（updater）；更新镜像配置 |

## 8. 已确认决策

| # | 问题 | 结论 |
| ---- | ---- | ---- |
| 1 | 仓库公开 / 私有 | **公开**，Release 可匿名下载，自动更新直接走 GitHub API |
| 2 | 服务端分发形式 | **Inno Setup 安装包**（防火墙规则、开机自启、托盘） |
| 3 | 平台 | **只做 Android**，不涉及 iOS 分发 |
