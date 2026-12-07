# 07 · 注意事项（已知限制、待验证项、后续实现须知）

> 开发过程中发现、需要长期记住的事项。新增功能前先看对应小节；事项解决后在此划掉或删除。

## 1. 尚未验证的测试

| 事项 | 原因 | 如何补测 |
| ---- | ---- | ---- |
| 符号链接测试 `TestSymlinks`（P1 验收要求） | 开发机无创建符号链接权限 | 开启 Windows“开发者模式”或用管理员终端运行 `go test ./internal/fsx/...` |
| 并发数据竞争检测 `go test -race` | 需要 cgo，本机 `CGO_ENABLED=0` 且未装 gcc | 安装 gcc（如 MSYS2 mingw-w64），`CGO_ENABLED=1 go test -race ./...` |
| 8.3 短文件名真实卷测试 | 开发机卷未生成 8.3 短名 | 在开启短名的卷（`fsutil 8dot3name query`）上运行 `TestOpenRejectsShortNames`；当前由第 3 层逻辑测试覆盖 |
| 检查更新与 APK 缓存（02 §5） | 目前只用伪造的 GitHub 服务验证 | 首个真实 Release 发布后，用正式版本号构建服务端实测管理页横幅、安装包下载、`update.mirror` 与 `/api/app/latest`、`/api/app/apk/{abi}` |
| Windows 安装包（02 §6） | 本机只验证了编译（ISCC 6.7）与 exe 图标；安装需 UAC 提权，未实际安装 | 在 Windows 上实测：覆盖升级 / 卸载时关闭运行中的 `lfb-server.exe`（本机只以非提权的测试安装包验证过事件优雅退出与 taskkill 兜底；需验证提权安装程序能打开普通用户进程创建的 `Local\LanFileBrowserShutdown`，日志 `logs\server.log` 有“正在退出…”即走了优雅路径）、`/VERYSILENT` 覆盖安装后自动重新启动、防火墙规则增删、开机自启、开始菜单“打开管理页”、安装完成后启动并打开管理页、卸载时删除 / 保留数据、首次运行自动打开浏览器 |
| release.yml / ci.yml | 只经 actionlint 检查（本机无 shellcheck，未检查 run 脚本），尚未在 GitHub Actions 上实际运行 | 推送后看 CI 首次运行；首个 tag（可先打 `v0.1.0-beta.1` 预发布）核对产物命名、签名与 checksums |
| 真机 / 真电视效果 | 设计稿、图标只在桌面浏览器中验证 | Flutter 端完成后在 Android 手机、电视盒子上实测 |
| 手机开着 VPN 时绕过（01 §7.1） | 只编译通过 + Dart 单元测试，未上真机 | 真机验证：Clash Meta for Android 开 / 关 allowBypass（“允许应用绕过”）、规则 / 全局模式下能否连上电脑并播放；`bindProcessToNetwork` 对 libmpv 原生 socket 是否生效；不允许绕过时是否显示 VPN 提示且不崩溃；Wi-Fi 断开 / 切换后能否自动重新绑定 |
| 局域网自动发现（01 §2.2） | 只用本机回环 / 本机广播测试，未在真实路由器与手机上验证 | 真机验证：普通家用路由器下 App 广播能否收到回复；路由器开 AP 隔离 / 访客网络 / 屏蔽广播时的表现（预期为空列表，应提示改用扫码）；电脑网络为“公用”时安装包添加的 UDP 8687 规则（所有网络类型、限定程序）是否放行、未装安装包直接运行 exe 时防火墙弹窗只勾“专用”的情况；多网卡（VPN、Hyper-V、WSL）时 255.255.255.255 广播从哪块网卡发出、回复能否到达 |
| App 局域网自动发现（01 §2.2） | 只有 Dart 单元测试（UDP 收发经接口 mock），未上真机 | 真机验证：各机型不持有 / 持有 MulticastLock 时能否收到单播回复；子网定向广播地址是否正确；路由器 AP 隔离 / 访客网络下列表为空并能改用扫码；开 VPN（已 bindProcessToNetwork）时广播是否走 Wi-Fi；电脑换 IP 后启动与播放断线能否自动找到并更新地址 |
| 保存连接与多地址重连（01 §6） | 只有单元 / widget 测试 | 真机验证：电脑关机 / 断 Wi-Fi / 开 VPN 时启动停在“正在连接”并自动重试、恢复后自动进首页；电脑端删除本机后提示“已将本机移除”；电脑换 IP 后“修改地址”免配对；覆盖安装新版本后凭据仍在 |
| 手机删除（`/api/delete`，03 §4.10） | 自动测试用假回收站；真实回收站只在开发机 C 盘临时目录验证（`LFB_TEST_RECYCLE=1 go test -run TestShellRecycler ./internal/organize/`，会在回收站留下测试文件，CI 中跳过）；占用检测测试始终运行 | 真机验证：普通硬盘删除文件 / 文件夹后在回收站可还原；U 盘 / 网络盘返回 `NO_RECYCLE_BIN` 且文件仍在；超过回收站容量的大文件夹不被永久删除；正在电视上播放的文件、被其他播放器打开的文件返回 `IN_USE` |
| App 删除与接着看移除、播放器手势（03 §4.8 / §4.10、05 §4.5） | 只有单元 / widget 测试与 debug APK 编译，未上真机 | 真机验证：全面屏手势导航下从左右边缘滑动是否仍触发系统返回而不触发播放器手势（24dp 是否够，部分机型返回区更宽）、横屏时同上；亮度起点在“自动亮度”开启或系统亮度上限非 255（如 1023 / 4095）的机型上是否跳变、离开播放器后是否恢复系统亮度；音量在各机型是否确实不弹系统音量条、勿扰模式下是否无异常；长按文件 → 删除 → 确认 → 列表刷新、`IN_USE` / `NO_RECYCLE_BIN` 提示文案；首页“接着看”长按移除、清空及失败回滚 |
| App 看图渐进加载与预取（05 §9） | 只有单元 / widget 测试（假图片提供者、假磁盘缓存）与 debug APK 编译，未上真机 | 真机验证：打开图片时缩略图底图 → 预览图淡入是否无闪烁、放大后原图替换是否跳动；快速连续翻页时是否卡顿、旧请求是否及时取消（服务端日志看 `/api/thumb` 请求数）；连续看 100+ 张后的内存占用（Flutter 内存图片缓存默认 100 MB，预览图 2560 档单张解码约 20 MB）；缩略图网格快速滚动时可见格子是否优先加载；重启 App 后缩略图 / 预览图是否直接从磁盘缓存出图 |
| 同步不覆盖改名（08 §7.1） | `RenameNoReplace`（`NtSetInformationFile` + `ReplaceIfExists=FALSE`）只在开发机 NTFS 临时目录测试 | 在 FAT32 / exFAT U 盘、网络盘（SMB）片库上实测：目标已存在时返回已存在而不覆盖；无冲突时改名成功；同步上传整体流程（init → PUT → commit → verify） |
| App 前台同步 P2（08 §12） | 只有单元测试（假同步服务端、临时目录、ffi SQLite）与 debug APK 编译，未上真机、未连真实服务端 | 真机验证：Android 11+“所有文件访问权限”跳转与回到 App 后的判定、Android 10 及以下运行时权限弹窗；文件夹选择器能否列出内部存储与 SD 卡、`Android/data` 不出现；相机目录数千张照片首次扫描与哈希耗时 / 发热、UI 是否卡顿；大视频上传中途关 Wi-Fi、离开页面、切后台后再“立即同步”能否续传且电脑上无重复；`.pending-*` 录像中的文件不上传；电脑关闭上传权限 / 硬盘满时任务暂停与提示；低速链路（限速 Wi-Fi / 远距离）上 8 MiB 块的 PUT 空闲超时（60 秒无进展才断，请求体 64 KiB 分段受背压）在真实 `IOClient` 上生效、超时后 `abortTrigger` 确实断开连接；大文件 init / commit 在 10 分钟超时内完成 |
| App 后台同步 P3（08 §9.7） | 只有 Dart 单元测试（假宿主 / 假服务端 / ffi SQLite：租约、仅 Wi-Fi、播放暂停、安全退出、模拟停止后续传）与 debug APK 编译；原生 `SyncWorker` / 后台 FlutterEngine / 前台服务 / 通知、`LfbApplication` 绑定 Wi-Fi 均未上真机 | 真机验证：① 周期任务是否约每 15 分钟运行（同步页“上次后台同步”时间）、锁屏放置数小时 / Doze / 应用待机分组下的实际间隔；② 后台引擎能否读到服务器列表与 secure storage 中的 token（含锁屏时）、与前台同进程时 sqflite 共用连接无“database is locked”、前台打开同步页时后台运行的租约互斥提示；③ Android 12+ 后台 `setForeground` 被拒时是否降级且 10 分钟内停下、Android 14 dataSync 类型声明、Android 15 dataSync 6 小时上限到期时是否安全停止不崩溃（可 `adb shell cmd activity` 缩短超时或累计运行）；④ 通知权限：Android 13+ 首次弹框、拒绝后“开启通知”跳设置、无权限时前台服务仍运行；通知上“停止”只停本次、下个周期照常；⑤ 国产 ROM（小米 / 华为 / OPPO / vivo 各一台）：电池优化“不限制”确认框、自启动关闭时 WorkManager 是否长期不执行、划掉最近任务后是否还能后台运行；⑥ 开机、覆盖安装升级后周期任务是否恢复；⑦ 后台时开着 VPN（`bindProcessToNetwork` 移到 Application 后）能否连上电脑、WifiLock 在 API 34+ 后台是否有效；⑧ 播放视频时后台上传是否停下、退出播放后是否续传；⑨ 前台每 60 秒扫描大目录（> 10000 张）的耗电 / 发热 |
| App 后台调度与原生第 D 批（08 §9.1、§9.7） | Dart 侧有单元 / widget 测试（`test/sync_review_d_test.dart`：生命周期播放标志与心跳过期、定时触发轮转、停止后不再上报进度、运行中暂停 / 仅 Wi-Fi、无网络快速结束、未升级时播放等待上限、不可见时 attach 不触发、promote 超时、权限引导按版本）；Kotlin 侧（`SyncWorker` 的 stopping / 撤通知 / promote 一定回复、MulticastLock 按持有者记账、`MainActivity.onDestroy` 复位、权限跳转兜底、`NOT_REQUIRED` 调度）只经 debug APK 编译，本机无 Kotlin 单元测试环境 | 真机验证：① 播放视频时按 Home → 后台下个周期照常上传（同步页“上次后台同步”结果不是“播放时间较长”），回到播放页再按返回后同样；播放中从最近任务划掉 App 后重开，后台不再被残留标志挡住；② 已升级为前台服务时点通知“本次停止”或 `adb shell cmd jobscheduler`/系统停止 Worker → “正在同步”通知随即消失、不再出现无法划掉的残留；③ 连接无外网的局域网 Wi-Fi（路由器断开 WAN / 门户未认证）时后台周期任务仍执行（`adb shell dumpsys jobscheduler` 看 `lfb_sync` 无网络约束、同步页有后台结果）；完全断网时结果为“没有网络连接”；④ MulticastLock：前台自动发现与后台 Worker 交错（一方先结束）后 `adb shell dumpsys wifi \| grep -i multicast` 只在仍有持有者时显示 `lfb:discovery`，Activity 销毁且 Worker 结束后不再持有；⑤ 权限引导：Android 10 及以下首次“去开启”弹存储权限框，选“拒绝且不再询问”后再点打开应用详情页，引导文字为“存储”权限；Android 11+ 跳“所有文件访问”页，个别 ROM 没有该页时退到列表页 / 应用详情页，全部失败时显示“手动开启”提示；⑥ Android 12+ 后台 `setForeground` 被拒或 Worker 在 promote 途中被取消时，后台引擎正常结束（租约释放、`bg_result` 写入），无卡住 |
| App 删除模式 P4（08 §9.4–9.6、§9.9） | 只有 Dart 单元 / 属性测试（假服务端、临时目录、ffi SQLite）与 debug APK 编译；符号链接用例在 Windows 开发机因无权限跳过（CI 的 Linux runner 上会运行）；原生 `scanMedia` / `notifySyncAlert` 未上真机 | 真机验证（先用开发者自己的手机、宽限 7 天跑满两周再推广）：① Android 10 / 11 / 13 / 14 / 15 上 `/storage/emulated/0` 与 SD 卡中 `File.delete()` 是否成功（全部文件访问权限下 FUSE 删除、SD 卡是否只读）、删除后相册 / 图库是否刷新（`MediaScannerConnection.scanFile` 对已删除路径的效果，各厂商图库缓存）；② “从电脑取回”：大视频流式下载、原名已存在时另存 ` (1)`、取回后相册能看到、取回的文件不再被上传或删除；③ 宽限期 0 天与 1 天全流程；宽限期内在电脑上移走 / 修改 / 删除文件 → 手机不删且提示；④ 熔断通知在 Android 13+ 有 / 无通知权限时的表现，点通知打开 App；⑤ 后台 Worker 中执行删除（锁屏、Doze）与前台同时运行时的租约互斥；⑥ 删除过程中杀进程后再打开：日志 `pending` 补记、文件状态正确；⑦ 修改手机时间（倒退 > 1 小时）触发全局熔断；⑧ 回收站类文件管理器 / 相册“最近删除”对 `File.delete()` 的文件是否可见（预期不可见，靠“从电脑取回”）；⑨ 第 C 批：Android 10 及以下选 SD 卡文件夹时“确认后删除”置灰、原生 `storageInfo`（API 级别 + 主存储根）在前台与后台引擎都返回正确；嵌套文件夹提示；移除正在后台同步的任务时提示稍后再试；取回大文件时断网 / 电脑休眠 60 秒后能结束并清理临时文件 |
| 重装 App 识别同一台手机（01 §3.4） | 只有 Go 单元 / api 测试与 Dart 单元测试（MethodChannel mock）、debug APK 编译，原生 `androidId` 未上真机 | 真机验证：① 同一签名的包卸载重装后 `ANDROID_ID` 不变、重新配对后管理页仍只有原设备一条（名称为新上报的名称）、同步任务重建后落在原设备目录且秒传、观看进度仍在；② 调试包 ↔ 正式包切换（签名不同，需先卸载）后 `ANDROID_ID` 变化、按新设备处理（设备目录 `<手机名> (1)`）；③ 恢复出厂 / 工作资料 / 第二用户下为新设备；④ Android 7 及以下（如有测试机）重装前后是否变化；⑤ 管理页删除设备后重装再配对得到新设备 |
| HEIC 缩略图 / 预览图（03 §4.5） | 开发机装有“HEIF 图像扩展”，但没有真实 HEIC 样张；`hasThumb` 只判断 WIC HEIF 解码器是否存在，未判断 HEVC 视频扩展 | 用手机拍的 HEIC 实测：装 / 不装“HEVC 视频扩展”时 `/api/thumb` 160–2560 各档是否出图、方向是否正确；缺 HEVC 时 404 → App 占位封面是否可接受，必要时改为启动时试解一张内置样张再决定 `hasThumb` |
| 系统缩略图缓存命中率与效果（03 §4.5） | 只用生成的 4000×3000 测试图在开发机验证（缓存冷 320 档平均约 96 ms，系统缓存已热约 83 ms，原 Go 解码约 545 ms） | 真实照片库实测：资源管理器浏览过与未浏览过的目录首屏耗时；系统缩略图与 Go 输出颜色 / 清晰度是否一致（带 ICC 配置文件、CMYK JPEG）；透明 PNG 铺白底是否正确；网络盘 / 移动硬盘上 Shell 是否慢或卡住（超时 10 秒回落） |
| App 加密片库与 App 内更新（手机端 P2） | 只有单元 / widget 测试，未构建 APK、未上真机 | 真机验证：FLAG_SECURE（最近任务空白、截屏被拒）、切后台 / 锁屏 / 空闲 10 分钟上锁并停止播放、系统键盘数字 / 字母切换、“安装未知应用”授权引导、FileProvider 调起安装器、强制更新不可关闭 |
| App 直连 GitHub 更新（02 §5.2） | 只有单元 / widget 测试（mock HTTP：通道选择、续传、校验、限流）与 debug APK 编译，未上真机、未连真实 GitHub | 真机验证：国内网络（开 / 关 VPN、Wi-Fi 绑定生效时）能否访问 api.github.com 与下载资产（`browser_download_url` 302 到 objects.githubusercontent.com）、失败时提示与“在浏览器中打开下载页”能否打开系统浏览器并下载；大文件中途断开（曾在约 30MB 处断开）后 Range 续传是否成功、进度是否连续；取消后缓存目录无残留；校验通过后调起安装器 |

## 2. 已接受的安全风险

| 风险 | 说明 | 缓解 |
| ---- | ---- | ---- |
| 局域网明文 HTTP | 同网段可抓包获取 token 与文件内容 | 见 01 §4，后续可选证书固定 |
| PIN 可被持续刷新 | 攻击者每 5 分钟累计输错 30 次可让 6 位 PIN 不断更换 | 扫码配对（128 位一次性码）不受影响 |
| 按 IP 锁定可被绕过 | IPv6 隐私地址轮换可换 IP 继续尝试 | 全局 30 次上限兜底 |
| “下载”权限无法杜绝另存 | 能播放即字节已到手机 | 见 03 §3 |
| 加密片库不是文件加密 | 不防能操作电脑的人、抓包、已下载文件 | 见 04 开头 |
| 硬件指纹可被冒用（01 §3.4） | 知道某手机 ANDROID_ID（按签名区分，需 root / adb 才能读到本 App 的值）且拿到 PIN 的人，配对时可接管该手机的设备记录（同步记录、进度、可见共享），原手机 token 失效 | 配对仍需 PIN / 一次性码；指纹绑定 serverId 且只存哈希，不出现在接口、管理页、日志中；原手机被踢下线后可在管理页删除设备 |

## 3. 后续实现须知

| 场景 | 须知 |
| ---- | ---- |
| 上传接口（P3） | 服务端 `ReadTimeout` 为 30 秒，会截断大文件上传；上传处理函数中需用 `http.ResponseController.SetReadDeadline` 按块延长读期限 |
| 手机文件夹同步（08） | 设计见 [08-sync.md](08-sync.md)。服务端 P1 接口已实现（`internal/syncup`、`internal/api/sync_handlers.go`，迁移 500–503）；App P2（前台手动、仅保留模式）与 P3（后台调度：原生 WorkManager `SyncWorker` + 后台 FlutterEngine、前台近实时定时扫描、租约互斥 `sync_leases`）已实现（`app/lib/services/sync_*.dart`）；App P4（确认后删除：`sync_delete.dart` 唯一删除函数、`sync_restore.dart` 取回、`sync.db` v3）已实现；管理页“同步来源 / 空间”（08 第 10 节）未做。P3 须知：同步执行前必须取任务租约（`LeaseHolder`），后台引擎打开 `sync.db` 用 `background: true` 且永不 close（原生连接与前台共用），同步代码不得跨引擎使用事务；`MainActivity` 不再绑定 Wi-Fi（已移到 `LfbApplication`），不依赖 Activity 的平台方法放 `PlatformCommon`（后台引擎也注册）。删除模式须知：手机文件的删除调用只允许出现在 `sync_delete.dart` 的 `deleteSyncedFile` 中一次，其他同步相关 Dart / Kotlin 文件禁止删除 / 改名 / 截断 / 写文件，取回只写自己独占新建的文件（`test/sync_test.dart` 静态检查，08 R14）；只有 `del_eligible = 1` 的文件可删（P2 / P3 的 `kept` 记录默认 0）；删除阶段必须持租约；服务端 verify 响应不回传哈希，App 用请求中的本地重算哈希 + `ok` 判定一致，若将来改 verify 响应须同步 08 §6.5 与 App。App 同步引擎第 B 批须知（08 §9.2、§9.4、§9.7、§9.8）：对账按 itemId 必须拉不带 `src` 的 manifest，且对账命中的 pending 不得直接记为已传（manifest 不检查落地文件）；422 用 `sync_files.checksum_fails`（`sync.db` v4）单独计数；只有 init 的 404 暂停任务；丢弃 `upload_id` 时调用 `SyncEngine.cancelSession`（失败忽略）；前台控制器一次 `start` 只跑一轮，等待稳定 / 退避的文件靠 `SyncForeground` 60 秒定时触发；用户停止与系统停止（`stopAll`）分开；每次执行独立租约持有者。第 4 节“宁可不删，绝不误删”各条为硬规则，新增改动须先写测试；落地一律用 `syncup.RenameNoReplace`，**不得用 `os.Rename` / `root.Rename`**（Windows 上会覆盖已存在目标）；将来实现 `/api/upload` 的启动清理时只能删不在 `sync_uploads.tmp_path` 中的 `.lfb-upload-*`（03 §4.9）。App 删除保护第 C 批须知（08 R15–R17、§9.3–9.9）：`sync.db` v5；凡写 `del_eligible` 的地方必须在同一条 UPDATE 里用子查询判断此刻的任务模式、`no_delete` 与 `sync_protect`（回执只经 `SyncDb.landReceipt`），不得用运行开始时的快照；取回、重新上传、保留期上传、改为保留、移除任务、删除失败都要写内容保护；删除前检查新增“覆盖与存储位置”（其他任务覆盖该文件、Android 10 及以下 SD 卡）与内容保护，按当前宽限天数复核到期；删除阶段对暂时无法确认的文件记退避（`del_retry_at`）后继续，网络不可达才结束；恢复全局熔断须重置 `clock_high`；取回、移除任务都须持任务租约，移除任务逐条 DELETE（不用事务）。 |
| ~~缩略图接口（P2）~~ | ~~`/api/thumb` 加入 `?t=` 白名单~~：已在 `auth.Service.DeviceFromRequest` 中加入（P2 地基） |
| `?t=` 与 HEAD | Go 的 GET 路由同时匹配 HEAD，`?t=` 在这两个接口的 HEAD 请求上也有效 |
| 请求日志 | 目前没有请求日志中间件；加日志时必须对 `?t=`、`?v=`（加密片库会话）脱敏，且不记录加密片库内的文件名（04） |
| 管理接口安全 | 本机接口有 Host 校验防 DNS 重绑定；修改类请求还需防 CSRF（自定义请求头 + JSON + Origin 校验），新增管理接口必须沿用 |
| 配置并发 | 配置会被管理页修改、被文件接口并发读取，新增读取配置的代码必须使用线程安全的快照方式 |
| 链接解析 | 符号链接 / 目录联接最多跟随 8 跳，只跟随目标仍在同一共享内的链接 |
| 测试用假鉴权 | `TokenMap` 接受任意路由的 `?t=`，仅用于测试，正式运行用 `auth.Service` |
| 设备存储 | 目前为 `devices.json`；P2 引入 SQLite（`data.db`）后可迁移 |
| 配对锁定解除 | 同 IP 锁 5 分钟自动解除；也可在管理页刷新配对码立即解除 |
| 配置保存重试 | Windows 上替换 config.json 时 rename 偶发“拒绝访问”（杀毒/索引占用），`Save` 会重试约 1 秒；其他原子写文件（如 devices.json）遇到同类问题可复用 |
| 管理页：片库大小/文件数 | 未实现（大目录统计开销大），后续需后台异步统计并缓存 |
| 管理页：文件夹选择器 | 不列隐藏文件夹（如 AppData），这类路径需手动粘贴 |
| 管理页：修改片库 | 路径未变时不检查路径是否存在，以便硬盘未连接时仍可改名、改权限 |
| 管理页：可见手机 | `devices` 为空表示全部可见，因此不允许取消勾选最后一台手机，需改选“全部手机” |
| ~~缩略图缓存上限~~ | ~~缓存目录暂无 1 GB 上限与按访问时间淘汰~~：已实现（写入超限时同步淘汰，按缓存文件 mtime 记录的最近访问时间，03 §4.5） |
| 服务端一键更新（02 §5.1 后期） | 本期只做提示 + 手动下载；安装包脚本已完成，静默安装（下载 setup.exe → 校验 sha256 → `/VERYSILENT /SUPPRESSMSGBOXES` 启动 → 退出）可以开始做；注意安装包 `[Run]` 的“启动并打开管理页”带 `skipifsilent`，静默升级后需由安装包或更新逻辑另行重启服务端 |
| 托盘图标（02 §6） | 未做：`-H windowsgui` 构建后没有窗口也没有托盘，只能通过开始菜单“打开管理页”、任务管理器结束进程；托盘（打开管理网页 / 显示二维码 / 退出）需后续实现 |
| 整理：占用超过 24 小时提示（06 §4.2） | 未做“文件已稳定超过 24 小时仍被占用 → 状态列表显示‘被其他程序占用（可能在做种）’及处理建议”；目前只有试运行统一显示“被其他程序占用（可能在下载或做种）” |
| 整理：管理页入口（06 §10） | “设置”页的整理全局默认值界面、新建片库时“作为自动整理库”选项均未做；接口已有（`GET/PUT /api/admin/organize/defaults`、`PUT /api/admin/shares/{id}/organize`） |
| APK 缓存状态 | 只在内存中，服务端重启后需再成功检查一次更新才会重新提供 `/api/app/apk/{abi}`（02 §5.2） |
| ~~release.yml 的 APK 命名~~ | ~~Flutter 默认产物需改名为 `lfb-app-<abi>.apk`~~：release.yml 已改名（02 §3） |
| App：FLAG_SECURE 范围 | 实现为“片库解锁期间整个窗口防截屏”（含解锁后首页、普通共享），比 04 §8 的“处于片库内”更严，避免首页片库名出现在最近任务缩略图 |
| App：片库内容不落盘 | 本地缓存（缩略图磁盘缓存、最近播放等）写入前须用 `LfbClient.isVaultShare(shareId)` 判断并跳过；服务端图片统一经 `serverImageProvider`（片库不带磁盘缓存，有测试）；上锁时已清空 Flutter 图片内存缓存 |
| App：minServerVersion | `lib/services/app_update.dart` 常量，App 开始依赖新增服务端接口时提升；已提升到 `0.1.0-beta.5`（App 依赖 `/api/sync/*` 与配对返回 `deviceId`），发版若不用 `v0.1.0-beta.5` 这个 tag，须同步改成实际版本 |
| 删除：正在播放判定 | 按“共享路径 + 请求路径”拼出的文件路径比较（大小写不敏感）；经不同链接 / 联接访问同一文件时比较不到，只能靠回收站前的占用检测（进行中的视频流句柄不共享删除，会被识别为 `IN_USE`）；仅有进度上报、无进行中流的“暂停超过 60 秒”不算正在播放 |
| 继续观看移除记录 | 表 `continue_hidden` 不清理（每设备每目录一行，量小）；设备被吊销后残留无害 |
| ~~照片缩略图方向~~ | ~~未处理 EXIF 旋转~~：缩略图 / 预览图已按 EXIF Orientation 转正（JPEG；PNG / WebP 内的 EXIF 方向仍忽略） |
| 系统缩略图 COM 调用 | `IShellItemImageFactory::GetImage` 的 `SIZE` 按值打包进一个寄存器传递，只适用于 64 位（amd64 / arm64）；单次超时 10 秒后回落 Go 解码，卡住未返回的调用累计 4 个即停用系统缩略图（直到重启），避免线程堆积 |

## 4. 构建与环境

| 事项 | 说明 |
| ---- | ---- |
| Go 版本 | 最低 1.25（`os.Root` 的 Rename / Readlink）；开发机为 1.26 |
| `golang.org/x/sys` | 固定 v0.46.0，更高版本要求 Go 1.26；升级前同步调整 `go.mod` 的 go 版本 |
| 仅 Windows 可编译 | 服务端依赖 `golang.org/x/sys/windows`，CI 必须使用 Windows runner（02 已按此设计） |
| 无零拷贝 | 桌面版 Windows 上 Go 不走 TransmitFile，属预期行为（05 §3） |
| git 仓库 | 公开仓库 https://github.com/tongxin-77/lan-file-browser（Apache-2.0）；本机 ssh 推送需先把 github.com 主机密钥加入 known_hosts（`ssh -T git@github.com` 核对指纹），或 `gh auth refresh -s workflow` 后用 HTTPS 推送。**当前 gh token 缺 workflow 权限**：经 gh 凭据走 HTTPS 推送含 `.github/workflows/` 改动的提交会被拒绝，需先 `gh auth refresh -h github.com -s workflow`（浏览器授权）或改用 ssh；只推 tag 不受影响 |
| Android 发布 keystore | 开发机 `%USERPROFILE%\.lfb-signing\release.jks`（PKCS12，RSA 4096，别名 `lfb`，30 年），密码在同目录 `signing.txt`，只在本机，不进仓库；已设置仓库 Secrets `ANDROID_KEYSTORE_BASE64` / `ANDROID_KEYSTORE_PASSWORD` / `ANDROID_KEY_ALIAS` / `ANDROID_KEY_PASSWORD`。**必须把 `release.jks` 与 `signing.txt` 离线备份**（如加密 U 盘 + 密码管理器）：丢失后已安装的 App 无法覆盖升级 |
| CI 中的 Flutter 版本 | release.yml / ci.yml 固定 Flutter 3.50.1（与开发机一致），本地升级 Flutter 时同步修改两个 workflow |
| CI 的 Gradle 镜像 | `app/android` 的 Gradle 仓库优先阿里云镜像、官方仓库兜底，GitHub runner 上也可用；若 CI 下载慢可改为仅在本机启用镜像 |

## 5. 播放相关待实测（见 05）

- media_kit 打包的 libmpv 是否使用 libcurl：决定断线重连参数用 `stream-lavf-o` 还是 `curl-max-retries`，目前两组都设置。
- Android WifiLock 是否需要 `WAKE_LOCK` 权限。
- 播放状态面板使用的 mpv 属性名。
- 4K 高码率片源下 150MB 缓存只够约 15 秒，“预读 30–60 秒”只对 1080p 成立。

## 6. 设计稿相关

- 手机 a4 的字母键盘按键宽度小于 48dp 触控下限，实现时改用系统键盘。
- 图标 2 已渲染为 Android 自适应图标（前景 / 背景 / 单色 PNG 图层，`mipmap-anydpi-v26`）与旧版 `ic_launcher.png`、Windows `lfb.ico`，均未在真机启动器 / 桌面上验证；未转 VectorDrawable。
- 设计稿示例数据“第 12 集看到 70%”与“还剩 6 分钟”不一致，实现时以真实进度计算为准。
