# 08 · 手机文件夹后台同步到电脑（单向）

> 范围：手机 App 把手机上的文件夹（如 `DCIM/Camera`、`Download`）单向、后台上传到电脑上某个片库，可选在确认电脑上已有正确副本后删除手机文件以腾出空间。
> 依赖：鉴权与断线重连见 [01-connection.md](01-connection.md)；虚拟路径、路径安全三层、权限顺序、错误格式、`/api/upload` 见 [03-file-api.md](03-file-api.md)（§2、§3、§4.9、§7）；加密片库见 [04-vault.md](04-vault.md)；超时见 [05-playback.md](05-playback.md) §3.3；临时文件 + 校验 + 重名规则沿用 [06-organizer.md](06-organizer.md) §7 与 `server/internal/organize/copy.go`。
> 不含：实现代码；双向同步；电脑 → 手机方向的同步。

## 1. 目标与边界

| 项 | 设计 |
| ---- | ---- |
| 方向 | **单向**：手机 → 电脑。任何一端的删除都不传播到另一端 |
| 目标 | 电脑上的某个片库（管理页已开启“从手机上传” `perms.upload`）；加密片库（04）不能作为目标 |
| 落地位置 | `<片库根>/<设备目录>/<手机文件夹名>/<保持原相对路径>`，例：`照片备份/小米 14/Camera/2026/IMG_0001.jpg`。`<设备目录>` 由**服务端强制**加在前面，客户端只传 `<手机文件夹名>/<相对路径>`，写不到前缀之外（5.2） |
| 来源 | 手机上任意文件夹内的全部文件（含子目录），跳过规则见 9.2 |
| 手机文件处理 | 每个同步任务单独选：**保留**（默认）/ **确认后删除**（宽限期 0–N 天，默认 7 天）。由保留改为确认后删除时，只对之后上传的文件生效（9.4） |
| 实时性 | App 在前台时监听变化、近实时上传；后台由 WorkManager 周期任务（≥ 15 分钟）触发；默认仅 Wi-Fi 且电脑可达时运行（任务内可关闭“仅 Wi-Fi”，但电脑在局域网内，移动数据下通常不可达） |
| 手动 | “立即同步”；“刷新索引”：重新全量扫描手机并与服务端清单对账（9.8） |
| 平台 | 只做 Android；手机文件访问用“全部文件访问权限”（`MANAGE_EXTERNAL_STORAGE`），App 为自装 APK，不上架商店 |

## 2. 术语

| 术语 | 含义 |
| ---- | ---- |
| 片库 / share | 管理页中的共享文件夹，接口中以 `shareId` 标识（03 §1） |
| 加密片库 / vault | 04 中开启了密码锁的片库 |
| 同步任务 / task | 手机上的一条配置：手机文件夹 → 某台电脑的某个片库，含处理方式、宽限天数 |
| 落地文件 | 服务端 commit 成功后片库中的最终文件 |
| 回执 / receipt | commit 成功后服务端返回的 `{itemId, path, size, sha256, mtime}`，`path` 为落地文件的**片库内**相对路径（含设备目录前缀） |
| 设备目录 | 片库根下属于某台手机的一级目录，服务端在该设备首次同步到该片库时生成并记入 `sync_dirs`（5.2） |
| 同步记录 | 服务端表 `sync_items` 的一行，对应一个回执 |
| 删除前确认 / verify | 手机删除某文件前，服务端在磁盘上重新全量读取落地文件、计算 sha256 并比对（第 4 节 R3） |
| 熔断 | 发现异常时停止某任务（或全部任务）的删除，只继续上传，需用户手动恢复（9.6） |

## 3. 总体流程

```mermaid
sequenceDiagram
    participant A as App(手机)
    participant S as 服务端
    participant D as 片库磁盘
    A->>A: 扫描文件夹, 稳定后计算 sha256, 入队
    A->>S: POST /api/sync/init {share, path(文件夹名/相对路径), size, sha256, mtime}
    alt 已有同内容记录(秒传)
        S-->>A: {exists: true, receipt}
    else 新文件
        S->>D: 写 sync_uploads 会话, 建 .lfb-upload-<随机>
        S-->>A: {uploadId, offset}
        loop 分块
            A->>S: PUT /api/sync/upload/{id}?offset=n (原始字节)
            S->>D: 追加写入
        end
        A->>S: POST /api/sync/upload/{id}/commit
        S->>D: fsync → 全量 sha256 → 大小 → 不覆盖原子改名 → 写 sync_items
        S-->>A: receipt
    end
    A->>A: 状态 uploaded; 保留模式到此结束
    Note over A,S: 仅“确认后删除”模式
    A->>S: POST /api/sync/verify {items}
    S->>D: 重新全量读取落地文件算 sha256
    S-->>A: ok / mismatch / missing ...
    A->>A: 宽限期满 → 本地复核 → 再次 verify → File.delete → 写删除日志
```

## 4. 核心原则：文件很重要，宁可不删，绝不误删

以下每条都是**硬规则**，必须有对应自动测试（第 11 节编号对应）。实现与本节冲突时以本节为准。

| # | 规则 | 可测试的判定 |
| ---- | ---- | ---- |
| R1 | **单向、不传播删除**：电脑上删除/移走落地文件不删除手机文件；手机上删除文件不删除电脑文件；同步接口**没有任何删除或覆盖能力** | 服务端同步路由中不存在删除/覆盖已有文件的代码路径；手机删除文件后服务端记录与文件不变 |
| R2 | **commit 成功条件**（全部满足才返回回执，任一步失败返回错误、不落地）：① 临时文件 `.lfb-upload-<随机>` 已写完；② `fsync`；③ 重新**全量**读取临时文件计算 sha256，与客户端声明一致；④ 大小与声明一致；⑤ 不覆盖地原子改名到最终名（重名加 ` (1)`…；同名且同 sha256 视为已存在，不再落地第二份）；⑥ 写入 `sync_items` 成功。③④ 不一致 → 删除临时文件与会话；②③⑤ 的临时 I/O 错误（读失败、共享冲突、客户端断开）→ 保留已收全的临时文件与会话，App 稍后重试 commit | 每一步注入失败，均无回执、无落地文件、无 `sync_items` 行；内容不一致时无临时文件残留；临时 I/O 失败时会话保留、故障消除后重试 commit 成功 |
| R3 | **删除前确认（每文件、每次删除前都做，不可跳过、不可缓存）**：手机调用 `/api/sync/verify`；服务端按 `sync_items` 找到落地文件，在磁盘上**重新全量读取**计算 sha256，与记录的 sha256、手机本地 sha256 三者一致且大小一致才返回 `ok`；文件被移走 / 改名 / 修改 / 片库离线 / 无记录 → 非 `ok`，手机不删并提示。请求中的 `sha256` / `size` 用的是 R4 **当场重算**的本地值；响应不回传哈希，`ok` 即表示电脑磁盘上的内容与之一致 | 服务端不得用缓存或 mtime 短路；App 唯一的删除函数（`sync_delete.dart` 的 `deleteSyncedFile`）在函数内部当场调用 verify（单条请求、结果 `itemId` 须与请求一致），不接受调用方传入的结果，也不缓存 |
| R4 | **删除前本地复核**：删除当刻本地文件的 size、mtime 与计算 sha256 时一致，**并对本地文件重新全量计算 sha256，必须等于上传时的 sha256**（防同大小、同 mtime 但内容被改）；重算后再比一次 size、mtime；verify 之后再比一次。size / mtime 不一致 → 不删，回到 `observing`（重新观察、重算哈希后作为新内容重新上传）；size / mtime 一致但哈希不同 → 不删、该任务熔断、回到 `observing` 且该文件永不删除（`no_delete`） | 在 verify 前 / 后修改本地文件 → 不删除、状态 `observing`；同大小同 mtime 改内容 → 不删除、熔断、不发 verify |
| R5 | **稳定性门槛**：文件最后修改超过 N 秒（默认 60 秒）且两次扫描（间隔 ≥ N 秒）大小、mtime 都不变才入队（防正在录制 / 下载） | 正在增长的文件不入队 |
| R6 | **服务端只新增不覆盖**：已存在的文件永不被替换、截断或改名 | 同名不同内容 → 落地为 `name (1).ext`，原文件字节不变 |
| R7 | **宽限期**：确认后等待宽限期满；删除当刻**仍要再做一次** R3 与 R4 | 宽限期内电脑文件被删 → 到期时 verify 失败 → 不删 |
| R8 | **只往“保留”方向退**：任何异常（网络、超时、5xx、解析失败、状态未知、App 被杀）都不得使文件进入删除；状态机中只有 `waiting_delete → deleted` 一条删除边，且只在 R3、R4 当场通过时走 | 状态机属性测试：随机注入错误，`deleted` 只出现在 R3+R4 都通过的路径上 |
| R9 | **熔断**：出现哈希不一致、verify 失败率异常、磁盘空间不足、对账数量对不上等 → 该任务（或全局）停止删除，只上传，发通知，需用户手动恢复（9.6） | 触发条件各一个用例，触发后不再有删除调用 |
| R10 | **空间预检**：服务端接收前（init、每次 PUT）检查片库所在卷剩余空间，需预留余量，不足返回 `507 INSUFFICIENT_STORAGE` | 剩余空间不足时 init 失败、不建临时文件 |
| R11 | **删除日志**：每次删除前先写本地删除日志（原路径、片库、落地路径、大小、sha256、时间），写日志失败则不删 | 日志写入失败 → 不删除 |
| R12 | **电脑侧删除仍走回收站**：落地文件就是片库内的普通文件，经 `/api/delete` 删除时照常移入回收站（03 §4.10） | 沿用 03 现有测试 |
| R13 | **删除失败不补救**：手机删除用 Dart `File(path).delete()`（单个文件 `unlink`，不递归，从不删除目录，空目录也保留）；抛错或删除后文件仍在 → 只记录（状态 `kept`，原因“删除失败”，`no_delete`，日志 `failed`），不重试删除，也不做重命名、移动、截断等任何其他操作 | 模拟删除抛错 / 删除后文件仍在 → 文件原样、状态 `kept`，之后不再尝试 |
| R14 | **删除只在一处**：全 App 只有 `lib/services/sync_delete.dart` 的 `deleteSyncedFile` 中有一次删除调用；其他同步相关 Dart / Kotlin 文件禁止删除、改名、截断、写文件；取回（9.9）的写文件集中在 `sync_restore.dart`，只写自己以独占方式新建的文件 | `test/sync_test.dart` 静态检查 |
| R15 | **删除模式的文件夹不嵌套**：新建任务或把任务改为“确认后删除”时，只要与任一已有任务（不论片库、电脑）有一方是删除模式，且两者手机文件夹相同或互为祖先 / 子孙（规范化绝对路径**按路径段**比较、不区分大小写，`/DCIM` 与 `/DCIM2` 不算），就不允许，并提示与哪个任务冲突；两方都是保留时允许。删除前兜底：还有其他任务的文件夹覆盖该文件 → 不删，转 `kept`（原因说明冲突） | `test/sync_review_c_test.dart` 第 1 条：路径段比较、冲突判定、删除前兜底 |
| R16 | **Android 10 及以下不删 SD 卡上的文件**：API ≤ 29 且文件夹不在主存储（`Environment.getExternalStorageDirectory()`）下时，“确认后删除”置灰并说明“系统不允许删除 SD 卡上的文件”；删除前兜底同样拒绝（转 `kept`，原因说明）；取不到系统信息（原生 `storageInfo` 失败）→ 不删、原地等待 | 第 11 条：判定函数、删除前兜底、选择器置灰 |
| R17 | **按内容记住保护**：取回的、用户“重新上传”的、保留模式时期上传（含改为保留时已上传）的、删除失败的内容按 sha256 记入 `sync_protect`（v5，全局）；回执命中受保护内容时 `del_eligible = 0`，删除前检查也拒绝受保护内容——改名、移动、进回收站再还原后重新秒传得到的新记录同样不删 | 第 2 条：保留期上传 / 重新上传 / 取回后改名或移动均不删；v4 → v5 升级保护已有记录 |

## 5. 片库与权限

### 5.1 目标片库的条件

| 条件 | 不满足时 |
| ---- | ---- |
| 片库存在且对本设备可见（`devices` 为空或含本设备） | `404 NOT_FOUND`，App 该任务暂停（“电脑上的片库不可用”） |
| 不是加密片库（`vault == nil`） | `404 NOT_FOUND`（与不存在一致，**即使带 `X-Vault` 也一样**：锁定时完全隐藏与后台同步冲突，04 §1） |
| 片库路径在线 | `503 SHARE_OFFLINE`，暂停并稍后自动重试 |
| `perms.upload` 开启 | `403 FORBIDDEN`，暂停（“电脑已关闭上传权限”） |

- 片库被移除、断开、upload 关闭、设为加密片库、对本设备不可见 → 同步**暂停**，手机文件一律不删（R8）；条件恢复后自动继续（`404` 需用户在任务里重新选片库或点“重试”）。
- App 新建任务时，片库列表取 `/api/shares` 中 `perms.upload == true && status == ok` 的条目（`/api/shares` 本就不返回加密片库）。

### 5.2 落地路径

落地路径 = `<设备目录>/<客户端路径>`，**前缀由服务端强制**：客户端只传 `<手机文件夹名>/<相对路径>`，服务端拼上本设备在该片库的设备目录，客户端无法写到设备目录之外（也写不进其他手机的设备目录）。

| 段 | 来源 | 规则 |
| ---- | ---- | ---- |
| `<设备目录>` | **服务端生成**：该设备首次同步到该片库时（首个 `init`），取配对时的设备名做 Windows 文件名合法化，记入 `sync_dirs(device_id, share_id)` 固定下来；**之后设备改名不影响已有目录** | 合法化：`: < > " \| ? * \ /` 与控制字符替换为 `_`；去掉结尾的点与空格、开头的点；仍不合 03 §2.2（如 `CON`）时前面加 `_`；为空或命中“始终隐藏”名单时用 `手机`。同一片库内与其他设备的目录重名（大小写不敏感）时加 ` (1)`、` (2)`…；与片库中已有的非同步文件夹同名不特殊处理（只新增不覆盖，R6） |
| `<手机文件夹名>` | App 取所选手机文件夹的最后一段，可在任务里修改 | App 按左栏同样规则合法化后再发送 |
| 相对路径 | 文件相对所选文件夹的路径 | **不替换**：服务端拒绝后该文件留在手机上（`kept`，原因“电脑不支持的文件名”），永不删除 |

服务端对客户端路径的校验（任一不满足即拒绝，不创建任何文件或目录）：

| 情况 | 响应 |
| ---- | ---- |
| 空、以 `/` 或 `\` 开头、含空段，或任一段（按 `/` 与 `\` 分）为 `.`、`..`；非法 UTF-8；总长 > 4096 字节；少于 2 段（必须是“文件夹名/文件”） | `400 BAD_PATH`（穿越、绝对路径、逃出前缀的尝试都在此） |
| 任一段（按 `/` 分）含 `\`，或不过 `fsx.ValidRel`（`: < > " \| ? *`、控制字符、设备名、尾点 / 尾空格、> 255 字符），或以 `.` 开头，或命中“始终隐藏”名单（03 §2.4，含 `.lfb-upload-*`） | `400 BAD_NAME`（Windows 不支持或落地后不可见的文件名；App 把文件留在手机上不删，提示“电脑不支持的文件名”） |
| 期望落地路径（设备目录 + 客户端路径）加上最长编号余量 ` (9999)`（7 字节，7.1 重名最多试到 9999）后：文件名段 UTF-16 长度 > 255，或其他任一段 UTF-16 长度 > 255（表情等补充平面字符占 2），或总长 > 4096 字节（init 第 1 步，`syncup.checkTarget`） | `400 BAD_NAME`（同上）。**选定：拒绝，不截断主文件名**——否则 init 成功、commit 选名或落地复查时才失败（`500`、无限重传）。因此文件名最多 248 个 BMP 字符，即使目标处没有重名 |

写入时（建目录、建临时文件、改名）路径上任一已存在的段是符号链接 / 目录联接 → `404 NOT_FOUND`：同步只写真实目录，不跟随任何链接（比读取的 03 §2.3 更严）。

设备目录、同步记录、上传会话都按设备 ID 区分。**重装 App**：配对时上报的硬件指纹（01 §3.4）认出同一台手机后沿用原设备 ID，init 仍落在原设备目录、秒传与未过期会话可复用、manifest 可见原记录；指纹变了（恢复出厂、换签名、Android 7 及以下等）或设备已在管理页删除时按新设备处理，得到新的设备目录（如 `<手机名> (1)`）并全部重传。

## 6. 服务端接口

通用：

- 鉴权**仅** `Authorization: Bearer <token>`；同步接口**不加入** `?t=` 白名单（03、01 §3.3）。
- 每个请求的检查顺序沿用 03 §3：token 无效 `401` → 片库不存在 / 不可见 / 是加密片库 `404` → 离线 `503` → 路径校验（5.2）`400 BAD_PATH` / `400 BAD_NAME` → 无 `upload` 权限 `403`。带 `uploadId` 的接口先按会话找到片库，再按同样顺序检查。
- 会话（`uploadId`）、记录（`itemId`）都绑定设备：其他设备的 `uploadId` 一律 `404`，与不存在相同；其他设备的 `itemId` 在 verify 中为 `unknown`、manifest 中不出现（与不存在相同）。
- 请求、响应均为 JSON（PUT 的请求体除外）；`mtime` 为 Unix 毫秒；`sha256` 为小写十六进制 64 字符，格式不符 `400 BAD_PATH`。

### 6.1 POST /api/sync/init

请求：

```json
{"share":"k3f9q2ma","path":"Camera/2026/IMG_0001.jpg","src":"/storage/emulated/0/DCIM/Camera/2026/IMG_0001.jpg","size":5436242,"sha256":"…","mtime":1732252800123}
```

| 字段 | 说明 |
| ---- | ---- |
| `path` | 客户端路径 `<手机文件夹名>/<相对路径>`（5.2）；服务端拼上设备目录得到期望落地路径（如 `小米 14/Camera/2026/IMG_0001.jpg`），实际可能因重名变为 `… (1).jpg` |
| `src` | 手机上的源路径，仅用于记录与对账（manifest），服务端不解析（≤ 4096 字节） |
| `size` | ≥ 0；0 字节文件 init 后直接 commit |
| `mtime` | 越界时钳到 1980-01-02 至 2107-12-30（UTC）：FAT 不接受此范围外的时间，过大的值在 NTFS 上换算 `UnixNano` 溢出 |

处理顺序：

1. 检查（见通用）；取本设备在该片库的设备目录（`sync_dirs`），没有则按 5.2 生成并记录；期望落地路径加编号余量后超长 → `400 BAD_NAME`（5.2）。
2. **清理被弃会话**：本设备、同片库、同期望路径、**同 `src`** 但 `size` 或 `sha256` 不同的会话（含已过期的）——同一个手机文件已变成新内容，App 必然已丢弃旧 `uploadId`——先删临时文件、删掉或已不在才删行；正在 PUT / commit 的跳过。`src` 不同的不动（两个同名手机文件夹会映射到同一期望路径，可能都在上传）。
3. **秒传**：本设备在该片库存在 `sync_items` 记录，其 `sha256`、`size` 与请求一致，且落地文件存在、大小一致、mtime 与记录一致（廉价检查，不读内容）→ 返回 `200 {"exists":true,"receipt":{…}}`。不新增记录（源路径不同也复用同一落地文件，回执中 `path` 为该记录的落地路径）。
4. 本设备有同 `path`、同 `size`、同 `sha256`、未过期的会话 → 复用，返回其 `uploadId` 与当前偏移（App 重装 / 本地状态丢失后可续传）。先于第 5 步，避免客户端超时重试时反复全量读盘。
5. 期望路径上已有同名文件且大小一致 → 全量计算其 sha256（客户端断开即中止，不建会话），一致 → 补写 `sync_items`（同一落地路径、同一 sha256 已有记录时复用并更新其 mtime，不产生重复行，7.5 迁移 503），返回 `exists`（电脑上原本就有同内容同名文件）。
6. 空间预检（7.4），不足 `507 INSUFFICIENT_STORAGE`。
7. 会话数检查：本设备未过期会话 ≥ 4 → `429 TOO_MANY_UPLOADS`。
8. 先写 `sync_uploads` 行（含临时文件名），再在目标目录（`root.MkdirAll` 逐级创建）下 `root.OpenFile(.lfb-upload-<随机>, O_CREATE|O_EXCL)` 建空文件；建文件期间占住该会话（同 PUT / commit 的进行中标记），过期清理与并发 init 不会把这一行当作“临时文件已不在”删掉。返回 `200 {"exists":false,"uploadId":"<随机 128 位 base64url>","offset":0}`。

### 6.2 PUT /api/sync/upload/{id}?offset=n

请求体为原始字节（`Content-Type: application/octet-stream`），必须带 `Content-Length`，长度 ≥ 1 且 `offset + 长度 ≤ size`。

| 情况 | 响应 |
| ---- | ---- |
| `offset` 与服务端当前已收字节不等 | `409 OFFSET_MISMATCH`，`{"error":{…},"offset":<当前已收>}`，不写入 |
| 同一会话已有进行中的 PUT | `409 OFFSET_MISMATCH`（同上，App 稍后 HEAD 后续传） |
| 无 `Content-Length` / 长度 0 / `offset` 非法或为负 / 超出声明大小 | `400 BAD_PATH`，不写入 |
| 空间不足（7.4） | `507 INSUFFICIENT_STORAGE` |
| 写入中断（客户端断开、读超时） | 已写入部分保留（作为下次续传起点），不返回成功（连接仍在时为 `409 OFFSET_MISMATCH` 附当前已收字节） |
| 成功 | `200 {"offset":<新的已收字节>}` |

- 未读完请求体就返回错误（上表的 `409` / `400` / `507`，以及会话或片库的 `404` / `403` / `503`）时，服务端先读掉请求体剩余部分再写响应，App（先写完整块再读响应）能收到 JSON 错误码；剩余部分 > 32 MiB 时不排空，连接照常被关闭（net/http 只代为丢弃 256 KiB）。App 每块不应超过 32 MiB。

- 每读 1 MiB 前用 `http.ResponseController.SetReadDeadline(now+30s)` 续期（“无进展 30 秒即断”）；服务器全局 `ReadTimeout` 30 s 不变（05 §3.3、07 §3）。
- 已收字节 = 临时文件当前实际大小（每次 PUT 结束时同步写回 `sync_uploads.received`，并刷新 `updated_at`）。断电后临时文件尾部可能是脏数据，由 commit 的全量 sha256 兜底（R2③）。
- 单次 PUT 不限块大小，App 建议每次 8–32 MiB，便于中断后的重传量小。

### 6.3 HEAD / GET /api/sync/upload/{id}

查询续传位置。`GET` 返回 `200 {"offset":n,"size":…,"expiresAt":"RFC3339"}`；`HEAD` 返回 `200` 与响应头 `Upload-Offset: n`。会话不存在或已过期 → `404 NOT_FOUND`（App 重新 init）。

### 6.4 POST /api/sync/upload/{id}/commit

无请求体。执行 R2 的 ①–⑥（实现见 7.1）。

| 情况 | 响应 | 临时文件 / 会话 |
| ---- | ---- | ---- |
| 成功 | `200 {"receipt":{"itemId":123,"path":"小米 14/Camera/2026/IMG_0001 (1).jpg","size":…,"sha256":"…","mtime":…},"duplicate":false}` | 删除会话 |
| 目标处已有同名同内容文件 | `200`，`duplicate: true`，回执指向已有文件（同一落地路径、同一 sha256 已有记录时复用该 `itemId`） | 删除临时文件与会话；临时文件删不掉（被占用）时保留会话行，交给过期清理 |
| 已收字节 < size | `409 OFFSET_MISMATCH` + `offset` | 保留，可续传 |
| 同一会话已有进行中的 PUT / commit | `409 OFFSET_MISMATCH` + `offset` | 保留 |
| 大小或 sha256 与声明不一致 | `422 CHECKSUM_MISMATCH` | **删除临时文件与会话**（先删文件，删掉才删行），App 从头 init |
| 上传期间目标路径某段被换成链接 / 联接 | `404 NOT_FOUND` | 删除临时文件与会话 |
| 落地前的临时 I/O 错误（fsync / 读取失败、共享冲突、改名重试后仍被占用、客户端断开） / 离线 | `500 INTERNAL` / `503 SHARE_OFFLINE` | **保留**已收全的临时文件与会话：App 稍后（退避后）先 `GET` 确认 `offset = size`，再重试 commit；24 小时无活动则过期清理 |
| 落地后复查 / 写 `sync_items` 失败 | `500 INTERNAL` | 删除会话，落地文件保留（7.1）；App 重新 init 命中第 5 步补记录 |

- 设置手机 mtime（`Chtimes`）失败不致命（FAT 拒绝的时间等）：照常落地，回执 `mtime` 为落地后实际读到的值。

同一会话重复 commit（上次响应丢失）：会话已删除 → `404`；App 改为重新 init，会命中 6.1 第 3 步秒传得到回执。

### 6.4a DELETE /api/sync/upload/{id}

取消上传会话：App 放弃该文件时（本地文件被改写 / 删除、任务被移除、改为从头上传）调用，释放会话名额（7.3）与空间预检中的占用（7.4）。无请求体。

| 情况 | 响应 |
| ---- | ---- |
| 成功：删除临时文件，删掉或已不在才删会话行 | `204` |
| 会话不存在 / 已过期 / 属于其他设备 | `204`（幂等；与成功相同，不泄露他设备的会话） |
| 片库不可见 / 是加密片库、离线、无 `upload` 权限 | `404` / `503` / `403`（同通用检查顺序） |
| 同一会话正在 PUT / commit | `409 OFFSET_MISMATCH` + `offset`，稍后重试 |
| 临时文件删不掉（被占用等） | `500 INTERNAL`，会话行保留，交给过期清理；App 可不重试 |

### 6.5 POST /api/sync/verify

删除前确认（R3）。请求：

```json
{"share":"k3f9q2ma","items":[{"itemId":123,"size":5436242,"sha256":"…"}]}
```

- `items` 1–100 条；多条时 `size` 合计 ≤ 2 GiB（单条不限），否则 `400 BAD_PATH`（`size` 为负、`sha256` 格式不符同样）。App 按此分批。
- `items` 逐条检查 `size`：为负，或大于 `MaxInt64 − 已累计`（防溢出绕过合计上限）→ `400 BAD_PATH`。
- 对每条：查本设备、本片库的 `sync_items`（无记录 → `unknown`）→ 请求的 `size` / `sha256` 与记录不同 → `mismatch`（不读文件）→ 经 `fsx` 三层校验打开落地文件（不受 `showHidden` 影响）→ `Stat` 大小 → **全量读取**计算 sha256 → 与记录、请求三方比较。
- 打开失败时（`fsx` 把共享冲突、拒绝访问等也折叠为 `NOT_FOUND`）在 `os.Root` 内逐段 `Lstat` 区分：某段不存在、是符号链接 / 目录联接（含链接逃逸）或始终隐藏 → `missing`；各段都在（被其他程序独占、无权限等）→ `error`。
- 客户端断开 / 超时（请求 context 取消）：排队等待与读取中都会中止，该条为 `error`（不是 `mismatch` / `missing`）。
- 服务端**不得**缓存 verify 结果，**不得**用 mtime/大小相同跳过读取。

响应 `200`：

```json
{"items":[{"itemId":123,"status":"ok","verifiedAt":"2026-12-07T10:00:00+08:00"}]}
```

| `status` | 含义 | App 处理 |
| ---- | ---- | ---- |
| `ok` | 落地文件存在，大小、sha256 与记录及请求一致 | 允许进入下一步 |
| `mismatch` | 文件存在但大小或内容不同（被修改），或请求 sha256 与记录不同 | 不删，`kept`，**触发熔断**（9.6） |
| `missing` | 落地文件不存在（被删除 / 移走 / 改名） | 不删，`kept`，提示“电脑上的文件已被移走或删除”；**不自动重传**（否则用户在电脑上删不掉），列表中给“重新上传” |
| `unknown` | 本设备无此记录 | 不删，`kept`，计入对账异常 |
| `offline` | 处理中片库离线 | 不删，状态不变，稍后重试 |
| `error` | 读取出错（含落地文件被其他程序占用、无权限、请求中断） | 不删，状态不变，稍后重试 |

请求级错误（`404`/`403`/`503` 等）时整批不删。

### 6.6 GET /api/sync/manifest

参数：`share`、`src`（可选，源路径前缀，按任务过滤）、`after`（游标，上一页最后的 `itemId`，默认 0）、`limit`（默认 500，最大 1000；< 1 或非数字 `400 BAD_PATH`）。

返回本设备在该片库的同步记录，按 `itemId` 升序：`{"items":[{"itemId","src","path","size","sha256","mtime","createdAt"}],"next":<itemId 或 null>}`（`createdAt` 为 RFC 3339；`src` 前缀按字节、区分大小写匹配）。不读文件内容、不检查文件是否仍在（是否仍在以 verify 为准）。用于刷新索引与对账（9.8）。

### 6.7 错误码（新增，已同步到 03 §7）

| code | HTTP | 场景 |
| ---- | ---- | ---- |
| `BAD_NAME` | 400 | 客户端路径中有 Windows 不支持或落地后不可见的文件名（5.2）；服务端不自动替换，App 把文件留在手机上不删并提示 |
| `OFFSET_MISMATCH` | 409 | 上传偏移与服务端已收字节不一致 / 同一会话并发写 / commit 时未收全；响应附 `offset` |
| `CHECKSUM_MISMATCH` | 422 | commit 时大小或 sha256 与声明不一致 |
| `TOO_MANY_UPLOADS` | 429 | 本设备未过期上传会话超过上限 |
| `INSUFFICIENT_STORAGE` | 507 | 片库所在盘剩余空间不足（含预留余量） |

`message` 只供展示，不含真实路径（如“电脑硬盘空间不足”“文件校验不一致”）。

## 7. 服务端实现要点

### 7.1 commit 流程

```mermaid
flowchart TD
    A[commit] --> B{已收 = size?}
    B -- 否 --> E1[409 OFFSET_MISMATCH 保留会话]
    B -- 是 --> C[打开临时文件 Sync 关闭]
    C --> D[重新全量读取算 sha256, Stat 大小]
    C -- I/O 错误 --> E4[保留临时文件+会话, 500, 可重试 commit]
    D -- I/O 错误 / 客户端断开 --> E4
    D -- 不一致 --> E2[删临时文件+会话, 422]
    D -- 一致 --> F[Chtimes 设为手机 mtime, 失败不致命]
    F --> F2[目标路径各段不是链接/联接]
    F2 --> G[进程内锁: 按序号选候选名]
    G -- 同名同内容 --> H[删临时文件, 回执指向已有文件 duplicate]
    G -- 候选名不存在 --> I[RenameNoReplace 不覆盖改名 → 落地]
    I -- 目标已被抢先创建 --> G
    I -- 占用重试约 1 秒仍失败 --> E4
    I --> J[OpenFinal 复查落地文件在片库内]
    J --> K[事务: 写 sync_items + 删 sync_uploads]
    K -- 失败 --> E3[保留落地文件, 返回 500, 不给回执]
    K -- 成功 --> R[返回回执]
```

| 要点 | 说明 |
| ---- | ---- |
| 哈希 | 全量 sha256（不用 06 的快速指纹）；读取用 1 MiB 块；全局串行（容量 1 的信号量 `hashSem`，init 第 5 步、commit、verify 共用）。排队与读取都感知请求 context：客户端断开 / 超时后在一个块内放弃，不再占住队列拖慢其他设备。**未**降为 06 的后台 IO 优先级（`backgroundIO` 未导出，本期不做） |
| 重名 | 复用整理的序号规则（` (1)`、` (2)`…，`organize.Numbered` 为 `numbered` 的导出包装，不改其行为），最多试到 ` (9999)`（init 时已按此余量校验长度，5.2）；选名逻辑在 `syncup.land`，同名比较用**全量 sha256**（同名同大小才读，经 `fsx.OpenFinal` 打开候选文件）；比较中客户端断开则中止（不会因此落地为下一个序号） |
| 不覆盖（最终方案） | Go 的 `Rename`（含 `Root.Rename`，Go 1.25/1.26 源码 `internal/syscall/windows.Renameat` 用 `FILE_RENAME_REPLACE_IF_EXISTS`）在 Windows 上**目标存在时会覆盖**，不能用于落地。`Root.Link`（硬链接，目标存在即失败）在 FAT / exFAT 上不可用，也未采用。实现：`syncup.RenameNoReplace` —— 经 `os.Root` 打开目标目录句柄，`NtCreateFile` 以该句柄为 `RootDirectory` 打开临时文件（`DELETE`、`FILE_OPEN_REPARSE_POINT`），再 `NtSetInformationFile(FileRenameInformation, ReplaceIfExists = FALSE, RootDirectory = 目录句柄)`：由文件系统原子判定目标是否存在（含仅大小写不同），存在则返回 `ERROR_ALREADY_EXISTS`，绝不覆盖；不依赖硬链接，FAT / exFAT 同样适用；名称均为单段且不出目录句柄。外部程序在选名后抢先创建同名文件时，改名失败并换下一个候选名。另有进程内锁（`landMu`，同步内部全局一把，与整理不共用：整理用自己的 `copyMu`，`/api/upload` 未实现）串行选名 + 改名，避免同进程两个会话选中同名后互相改到 ` (2)` 之外的冲突。“拒绝访问”、`ERROR_SHARING_VIOLATION`（杀软 / 网盘 / 索引以不共享删除方式打开临时文件）、`ERROR_LOCK_VIOLATION` 时重试约 1 秒（50 ms × 20，同 `config.Save`），仍失败则 commit `500` 并保留会话（6.4）。测试：`TestRenameNoReplaceRetriesSharingViolation`、`TestRenameNoReplace`、`TestCommitDoesNotOverwriteFileCreatedDuringCommit`、`TestConcurrentCommitSameName`（`internal/syncup`）、`TestSyncNameConflicts`（`internal/api`） |
| 落地后复查 | `fsx.OpenFinal` 打开落地文件，最终路径在片库内、是普通文件且大小一致，否则视为失败（不给回执，不删除已落地文件——它已是片库里的普通文件） |
| 记录的 mtime | 落地后实际读到的 mtime（NTFS 上等于手机 mtime；FAT 精度 2 秒；`Chtimes` 失败时为落地时间），供秒传的廉价检查比较 |
| 落地前失败 | 只有内容不一致（`422`）与目标路径变成链接（`404`）丢弃临时文件与会话；其余（fsync / 读取 / 改名的 I/O 错误、客户端断开）保留已收全的临时文件与会话，避免整文件重传 |
| sync_items 写失败 | 落地文件保留（不删除任何片库文件，R6），返回 `500`；App 重试 init 时命中 6.1 第 5 步，补写记录 |
| 目录 fsync | Windows 不支持对目录 fsync；改名的持久性依赖 NTFS 日志，已知限制（第 14 节） |

### 7.2 会话持久化与清理

| 项 | 设计 |
| ---- | ---- |
| 持久化 | `sync_uploads` 记录会话（7.5），服务端重启后可续传 |
| 先记后建 | 先写会话行再建临时文件，保证不会出现“无记录的临时文件”；建文件期间会话标记为进行中，且创建后 1 分钟内（`createGrace`）清理与查询不因“临时文件不在”删行 |
| 先删文件后删行 | 所有删会话的路径（过期清理、commit 内容不一致 / duplicate、init 清理被弃会话、取消接口 6.4a）都先删临时文件，删掉或已不在才删行；删不掉（被占用）则保留行，交给下次过期清理重试 |
| 被弃会话 | init 时清理同一手机文件（同 `src`、同期望路径）内容已变的旧会话（6.1 第 2 步）；其他放弃场景由 App 调用取消接口（6.4a），否则 24 小时后过期 |
| 过期 | 24 小时无 PUT / HEAD / GET 活动 → 删除临时文件与会话行；后台每小时检查一次，启动时检查一次 |
| 启动清理 | 与每小时检查相同（`syncup.Service.Cleanup`）：按 `sync_uploads` 逐条检查，已过期的删临时文件与行；临时文件不存在的删行；**未过期且临时文件仍在的（可续传）一律不动**；正在 PUT / commit / 建文件的跳过；占住会话后**重读** `updated_at` 再判断是否过期（快照之后可能被续期）。片库已不在配置中时不打开任何目录，直接删行。**不扫描整个片库**——同步自身先记后建、先删文件后删行，不会产生孤儿临时文件 |
| 与 03 §4.9 的关系 | 两者共用前缀 `.lfb-upload-`。03 §4.9 已改为：普通上传的启动清理只删**不在 `sync_uploads.tmp_path` 中**的孤儿 `.lfb-upload-*`，在表中的归同步的过期清理管 |
| 片库变化 | 片库已从配置中删除：清理时立即删行（不知道路径，不删文件）；片库离线：过期的只删行，未过期的保留；路径变更：新路径下临时文件不在 → 删行（旧路径上的临时文件不处理） |

### 7.3 并发

| 项 | 上限 |
| ---- | ---- |
| 每设备未过期会话 | 4（超出 `429 TOO_MANY_UPLOADS`） |
| 每会话进行中的 PUT | 1 |
| init（第 5 步）、commit 与 verify 的全量读取 | 全局串行队列（1 个），与播放争抢磁盘时排在后面；verify 请求在队列中等待不算超时，但客户端断开 / 超时后立即退出队列或停止读取 |

### 7.4 空间预检

- 剩余空间用 `GetDiskFreeSpaceExW` 取片库所在卷（对共享根真实路径）。预留余量固定，不提供配置。
- 需满足：`剩余 − 未完成会话的剩余字节 − 本次剩余字节 ≥ 预留余量`；预留余量 = max(2 GiB, 卷容量 × 2%)。实现保守地把**全部**未过期会话（不区分卷）的剩余字节都算进去；取不到卷容量时不拦截（随后的写入自会报错）。
- init 与每次 PUT 开始时检查；commit 不检查（数据已写入）。

### 7.5 数据（SQLite，号段 500–599）

`server/internal/store/migrations_sync.go`（500–503）；号段 500–599 已写入 CLAUDE.md“数据存储”与 `store/migrations.go` 注释。

迁移 500 `sync_uploads`：

| 字段 | 说明 |
| ---- | ---- |
| `id` | 随机 128 位 base64url，主键 |
| `device_id` / `share_id` | 所属设备 / 片库 |
| `path` | 期望落地路径（片库内相对，含设备目录，`/` 分隔） |
| `tmp_path` | 临时文件片库内相对路径 |
| `src` | 手机源路径 |
| `size` / `sha256` / `mtime` | 客户端声明 |
| `received` | 已收字节 |
| `created_at` / `updated_at` | Unix 毫秒；`updated_at` 用于 24 小时过期 |

迁移 501 `sync_items`：

| 字段 | 说明 |
| ---- | ---- |
| `id` | 自增主键（即 `itemId`） |
| `device_id` / `share_id` | 设备 / 片库 |
| `src` | 手机源路径（首次上传者） |
| `path` / `path_key` | 落地相对路径 / Go 侧 `strings.ToLower`（同 03 `path_key`） |
| `size` / `sha256` / `mtime` | 落地文件的大小、sha256、落地后读到的 mtime（7.1） |
| `created_at` | Unix 毫秒 |

索引：`(device_id, share_id, sha256)`（秒传）、`(device_id, share_id, id)`（manifest 分页）。迁移 503 `sync_items_unique`：唯一索引 `(device_id, share_id, path_key, sha256)`——同一落地文件、同一内容只有一条记录，写记录用 `INSERT … ON CONFLICT DO UPDATE SET mtime = excluded.mtime RETURNING id` 复用已有行（重叠的 init、mtime 被改后的补记录、commit duplicate 不再写出重复行）；迁移时已有的重复行只保留最小 `id`（被删 `itemId` 的 verify 为 `unknown`，App 按 6.5 不删，安全方向）。记录不随落地文件被删而清理（同 06“不重复整理”的做法）；落地文件是否还在以 verify 为准。设备被吊销后记录保留，无害。

迁移 502 `sync_dirs`（设备目录，5.2）：

| 字段 | 说明 |
| ---- | ---- |
| `device_id` / `share_id` | 主键；每设备每片库一个设备目录 |
| `dir` / `dir_key` | 设备目录名 / `strings.ToLower`；`UNIQUE(share_id, dir_key)` 保证同一片库内不同设备不重名 |
| `created_at` | Unix 毫秒 |

### 7.6 日志

- 记录设备、shareId、uploadId / itemId、状态码、字节数；可记录片库内相对路径（同 03 §4.10），不记录真实绝对路径到 `message`。
- 加密片库不会出现在同步中（5.1），无需额外规则。

## 8. 与现有接口的关系

| 现有 | 关系 |
| ---- | ---- |
| `/api/upload`（03 §4.9，未实现） | 同步不复用它（不支持续传与哈希）；两者共用临时文件前缀 `.lfb-upload-` 与重名规则，`/api/upload` 实现时落地也须用 `syncup.RenameNoReplace`（不能用 `root.Rename`） |
| `/api/delete` | 落地文件可被手机（有 `modify` 权限时）或管理页删除，照常进回收站（R12）；删除后对应记录 verify 返回 `missing` |
| `/api/list`、`/api/file` | 落地文件就是片库内普通文件，照常浏览播放；临时文件始终隐藏（03 §2.4 已含 `.lfb-upload-*`） |
| 自动整理（06） | 同步目标片库若同时是整理库的**源**，文件会被整理移走 → verify `missing` → 手机不删。管理页对这种配置给出提示 |

## 9. App 端

### 9.1 权限与入口

| 项 | 设计 |
| ---- | ---- |
| 入口 | 设置 → “同步到电脑”：任务列表、新建任务、每个任务的状态与计数（待传 / 已传 / 等待删除 / 已删除 / 保留 / 失败） |
| 全部文件访问 | Android 11+：`Settings.ACTION_MANAGE_APP_ALL_FILES_ACCESS_PERMISSION` 跳转系统设置手动开启，回到 App 用 `Environment.isExternalStorageManager()` 判定；Android 10 及以下：`READ/WRITE_EXTERNAL_STORAGE`（`requestLegacyExternalStorage`）。未授予时功能不可用，显示说明与“去开启”按钮；引导文字按系统版本区分（`allFilesAccessGuide`：11+ 为“允许访问所有文件”，10 及以下为“存储”权限）。“去开启”（原生 `requestAllFilesAccess` 返回是否打开了权限框 / 设置页）：11+ 依次试本 App 的所有文件访问页 → 列表页 → 应用详情页；10 及以下请求过且 `shouldShowRequestPermissionRationale` 为 false（选过“不再询问”，系统静默拒绝）→ 打开应用详情页；全部打不开时提示到系统设置手动开启 |
| 可选文件夹 | `/storage/emulated/0` 下及 SD 卡（`/storage/XXXX-XXXX`）；`Android/data`、`Android/obb` 即使有全部文件访问也不可读，不可选。P2 实现：App 内简单选择器（`dart:io` 列目录，根目录由原生 `storageRoots` 给出：外部存储根 + `getExternalFilesDirs` 推出的 SD 卡根），不显示以 `.` 开头的文件夹，存储根本身不可选 |
| 通知 | Android 13+ 申请 `POST_NOTIFICATIONS`；拒绝时同步照常，但前台服务通知与熔断通知不可见，任务页顶部提示 |
| 新建任务 | 选电脑（已保存的电脑）→ 选片库（5.1）→ 选手机文件夹 → `<文件夹名>`（可改；设备目录由电脑决定，5.2）→ 处理方式（保留 / 确认后删除 + 宽限天数，可选 0、1、3、7、14、30 天，默认 7）→ 网络（仅 Wi-Fi，默认开）。选“确认后删除”时二次确认（新建任务与任务详情相同，`confirmDeleteMode`）：说明只对之后上传的文件生效、确认电脑上已完整保存后过 N 天（0 = 立即）删除；每个文件删除前当场重算手机文件校验值、电脑从硬盘重读校验；电脑连不上 / 文件在电脑上被移走或改动 / 手机文件被改动都不删；只删文件不删文件夹；可在“删除记录”里从电脑取回。与已有任务文件夹重叠且任一方为删除模式时不允许创建（R15）；Android 10 及以下所选文件夹在 SD 卡上时“确认后删除”置灰（R16） |

### 9.2 扫描与入队

| 项 | 设计 |
| ---- | ---- |
| 遍历 | 递归遍历任务文件夹，只取 `size`、`mtime`（`File.lastModified()`）；不跟随符号链接 |
| 跳过：隐藏 | 任一路径段以 `.` 开头（含 Android 的 `.pending-*`、`.trashed-*`、`.thumbnails`、`.nomedia`）；文件夹内有 `.nomedia` **不**影响同步 |
| 跳过：临时 | 扩展名 `.tmp .part .crdownload .download .downloading .partial .!qB .td .aria2`（大小写不敏感）；存在同名 `<文件名>.aria2` 的文件 |
| 跳过：其他 | 空目录（只同步文件）；无读权限的文件 |
| 稳定性（R5） | `|now − mtime| ≥ 60 s`，且本次与上次扫描（间隔 ≥ 60 s）的 size、mtime 都相同；观察值存 `sync_files.seen_size / seen_mtime / seen_at`（`seen_at` 为当前观察值首次出现的时间，观察值变化时重置）。尚未通过门槛的文件状态为 `observing`（9.4）。因此新文件最早在第二次扫描（≥ 60 秒后）才入队。mtime 在未来（手机时间不准、从别处拷来）的文件用绝对差，实际以两次观察的间隔为准，入队时 `last_error` 提示“文件时间在未来”（任务详情可见）；否则 `now − mtime` 恒为负、永不入队 |
| 读取失败 | 算 sha256 失败（被占用、无权限）记 `last_error` 并计入 `errors`；连续 3 次（`SyncScanner.maxHashFailures`）→ `error`（“读取手机文件失败（已连续 3 次）”），30 分钟后（或用户“重试”）回到 `observing` 重新观察，期间观察值不变时扫描不动它 |
| 文件名 | 由列目录结果按目录前缀截取（`childName`），**不做反斜杠替换**：Android 上 `x\b.jpg` 是合法的单段名，替换会与真实的 `b.jpg` 主键冲突。含反斜杠的名字服务端拒收（`BAD_NAME`，或按 `\` 分段出现 `..` 时 `BAD_PATH`），App 都记 `kept`（“电脑不支持的文件名”）。单个条目写库失败（`DatabaseException`）只记到该文件（`last_error`），扫描继续 |
| 增量哈希 | 已有记录且 size、mtime 都未变 → 不重算 sha256；任一变化 → 重新观察、稳定后重算（已定：`package:crypto` 流式计算，放在 `Isolate.run` 中避免卡 UI） |
| 文件变化 | 已上传的文件 size/mtime 变化 → 视为新内容，回到 `pending` 重新上传（服务端会落地为 ` (1)` 新文件，旧文件不动）；正处于删除流程的，按 R4 退回 |
| 上传顺序 | 按 `(mtime 升序, 路径)` 取下一个 `pending`：**最旧的先传**；新出现 / 新修改的文件 mtime 最大，自然排在末尾。正在上传的文件不被打断。顺序只影响上传先后，**不影响任何删除判定** |
| 并发 | 每任务同时 1 个文件上传；全部任务合计最多 2 个 |

### 9.3 本地数据（SQLite，`sqflite`）

`sync_tasks`：

| 字段 | 说明 |
| ---- | ---- |
| `id` | 自增 |
| `server_id` | 电脑的 serverId（01 §6）；连接到的电脑 id 不符时任务暂停 |
| `share_id` / `share_name` | 目标片库 / 显示名缓存 |
| `folder` | 手机文件夹绝对路径 |
| `folder_name` | `<文件夹名>`（5.2），上传时作为客户端路径第一段；设备目录不在手机端保存（回执 `path` 已含） |
| `mode` / `grace_days` | `keep` / `delete`；宽限天数（默认 7） |
| `wifi_only` | 默认 1 |
| `paused` / `pause_reason` | 用户暂停或 5.1 的暂停原因 |
| `breaker` / `breaker_reason` / `breaker_at` | 熔断状态（9.6）；熔断只停删除不停上传 |
| `last_scan_at` / `last_sync_at` | 时间 |

`sync_files`：

| 字段 | 说明 |
| ---- | ---- |
| `task_id` / `rel` | 所属任务 / 相对任务文件夹的路径，唯一键 `(task_id, rel)` |
| `size` / `mtime` / `sha256` | 计算哈希时的值（R4 复核依据） |
| `seen_size` / `seen_mtime` / `seen_at` | 稳定性观察（R5） |
| `state` | 见 9.4 |
| `upload_id` / `upload_offset` | 进行中的会话（列名不用 `offset`：SQL 关键字） |
| `item_id` / `remote_path` / `remote_sha256` | 回执 |
| `verified_at` / `delete_after` | 首次 verify `ok` 时间 / 宽限到期时间 |
| `del_eligible` | 回执写入时（`uploading → uploaded`，或对账恢复为 `uploaded`）数据库中的任务为删除模式且该文件未标记 `no_delete` → 1。**只有它为 1 的文件才可能被删**；默认 0，所以 P2 / P3 已上传的 `kept` 记录、v2 升级上来的记录一律不可删 |
| `no_delete` | 永不删除：用户“重新上传”的 `kept` 文件、取回的文件、删除前重算哈希不一致、删除失败。本地文件 size / mtime 变化（新内容，扫描回到 `observing`）时清零；同一内容的保护另记在 `sync_protect`（R17），改名 / 移动后仍有效 |
| `errors` / `last_error` / `next_retry_at` | 错误次数、原因、退避重试时间（`observing` 时 `errors` 为连续读取失败次数） |
| `checksum_fails` | v4：本内容 commit 得到 `422 CHECKSUM_MISMATCH` 的次数，与网络错误等的 `errors` 分开；第 2 次熔断（9.6）；落地成功、本地文件变化时清零，用户“重试”不清零 |
| `del_retries` / `del_retry_at` | v5：删除流程中暂时无法确认（`offline` / `error` / 请求失败 / 网络错误 / 读取失败）的连续次数与退避到期时间（1 分钟起翻倍，上限 6 小时，`SyncDb.maxDeleteBackoff`）；到期前删除阶段跳过该文件，不挡住其他文件；进入等待删除、回执写入、本地文件变化时清零 |
| `reason` | 进入 `kept` 的原因（可读文字） |

`delete_log`：`id`、`task_id`、`src`（原绝对路径）、`share_id`、`share_name`（v3）、`server_id`、`remote_path`、`size`、`sha256`、`deleted_at`、`result`。删除前先插入 `result = pending`，删除后改为 `ok` / `failed`；写日志后条件变化（如刚被改为保留）未删 → `cancelled`（界面不显示）；上次在删除与改写结果之间被杀 → 下次删除阶段开始时按原路径是否还在补记 `ok` / `cancelled`。只增不删，不自动清理；移除任务时保留。

`sync_verify`（v3）：`task_id`、`status`、`at`，每任务只留最近 50 条，用于熔断失败率（9.6）。

`sync_protect`（v5，R17）：`sha256`（主键）、`why`（`restore` / `requeue` / `keep` / `delete_failed` / `upgrade`，只用于排查）。全局（不分任务）、只增不删：写入后该内容在任何任务、任何路径下都不会被删除（副作用：删除模式文件夹里与受保护内容逐字节相同的副本也不会被删，属安全方向）。写入点：取回（落位前先写）、用户“重新上传” `kept` 文件、回执写入时任务不是删除模式或该记录判为保留（`SyncDb.landReceipt`）、改为保留 / 移除任务时已上传的记录（`uploaded` / `waiting_delete` / `kept`）、删除失败；v4 → v5 升级时把已有 `kept` 或 `no_delete` 记录的内容写入。

库文件为 App 数据库目录下的 `sync.db`（`lib/services/sync_db.dart`，schema 版本 5：v1 为 P2 的三张表，P2 已建 `delete_log` 表但不使用；v2（P3）增加租约表 `sync_leases` 与键值表 `sync_meta`（最近一次后台运行；P4 起另存全局熔断 `breaker_global` / `breaker_global_at` 与手机时间高水位 `clock_high`）；v3（P4）给 `sync_files` 加 `del_eligible` / `no_delete`（默认 0）、给 `delete_log` 加 `share_name`、新建 `sync_verify`；v4 给 `sync_files` 加 `checksum_fails`（默认 0），均由 `onUpgrade` 补建；v5（第 C 批）新建 `sync_protect`、给 `sync_files` 加 `del_retries` / `del_retry_at`，并把已有保留 / 永不删除记录的内容写入保护）。移除任务（`SyncController.removeTask`）：先停止本控制器的运行（最多等 10 秒）并取该任务的租约（后台等仍在运行 → 不移除，提示稍后再试），再逐条执行（不使用事务）：改为保留（保护已上传内容）→ 删 `sync_files` → 删 `sync_verify` → 最后删 `sync_tasks`；删除日志保留；不碰任何文件。

### 9.4 状态机

```mermaid
stateDiagram-v2
    [*] --> observing: 扫描发现
    observing --> pending: 稳定 + 已算 sha256
    observing --> error: 读取(算 sha256)连续失败 3 次
    pending --> uploading: 轮到该文件, init
    uploading --> uploaded: commit 回执 / init 秒传
    uploading --> pending: 网络错误、409、500/503、会话 404(重新 init 后仍 404)(退避后重试)
    uploading --> kept: 400 BAD_NAME / 名字含反斜杠的 BAD_PATH(电脑不支持的文件名)
    uploading --> error: 422 / 其他 400 / 连续失败 ≥ 5 次
    error --> pending: 退避到期或用户“重试”
    error --> observing: 未算出 sha256 的(读取失败)退避到期或用户“重试”
    uploaded --> kept: 保留模式 / 不可删(终态)
    uploaded --> waiting_delete: 删除模式, 首次 verify ok, 记 delete_after = verified_at + 宽限
    uploaded --> kept: 首次 verify 非 ok / 模式改为保留
    uploaded --> observing: 本地 size/mtime 已变化
    waiting_delete --> deleted: 到期, 未熔断, R4(含重算 sha256) + R3 当场通过, 写日志, 删除成功且文件已不在
    waiting_delete --> kept: verify 非 ok / 删除失败 / 模式改为保留 / 路径不安全 / 文件夹重叠 / SD 卡(API≤29)
    waiting_delete --> observing: R4 本地文件已变化(重算哈希不一致另熔断 + no_delete)
    waiting_delete --> waiting_delete: 网络不通 / offline / error / 熔断中 / 未到期(不删, 等待)
    deleted --> observing: 原路径又出现文件(按新文件)
    kept --> pending: 本地文件变化 / 用户“重新上传”
```

| 转换 | 条件 |
| ---- | ---- |
| → `observing` | 扫描新发现的文件，或已有记录的文件 size/mtime 变化（清空哈希、会话与回执，作为新内容重新上传） |
| → `pending` | 文件通过跳过规则与稳定性门槛，sha256 已算 |
| `pending → uploading` | 任务未暂停、网络条件满足、电脑可达且 serverId 一致 |
| `uploading → uploaded` | 收到 commit 回执或 init `exists`，回执 `size`、`sha256` 与本地记录一致（不一致 → `error` 并熔断） |
| `uploaded → kept` | 保留模式（回执写入时直接记 `kept`，不经过 `uploaded`）；删除模式：首次 verify 非 `ok`，或不满足可删条件（`del_eligible = 0` / `no_delete`） |
| `uploaded → waiting_delete` | 删除模式且首次 verify `ok`（`verified` 不单独持久化，P4 实现直接写 `waiting_delete`）；`delete_after = verified_at + grace_days`（宽限 0 天则立即到期，同一次运行中接着做删除前确认） |
| `waiting_delete → deleted` | 唯一的删除边，只在 `deleteSyncedFile` 中：9.5 全部检查当场通过 ∧ 删除日志写入成功 ∧ 删除调用成功且删除后路径已不存在（之后 `MediaScannerConnection.scanFile` 通知相册） |
| → `kept` | 任何不确定或异常；`kept` 永不自动进入删除流程 |
| `kept → pending` | 本地文件 size/mtime 变化，或用户在列表中“重新上传”（不会自动重回删除） |

- 原则（R8）：除 `waiting_delete → deleted` 外，所有边都不删除文件；异常只能把文件推向 `kept` / `observing` / `pending` / 原地等待。
- P2 实现（仅保留模式，`lib/services/sync_engine.dart`）：回执写入后保留模式直接记为 `kept`（`reason` 为空 = 正常已传；非空 = 异常保留，如“电脑不支持的文件名”“电脑上没有对应的同步记录”），P4 起其 `del_eligible = 0`，由保留改为删除时不会纳入删除。
- P4 实现（`lib/services/sync_delete.dart`）：删除阶段在上传之后执行，**必须持有该任务的租约**（`SyncEngine.run(lease:)`，前台 `SyncController` 与后台 `BackgroundSync` 都传入自己的租约；不传则不删）；先对 `uploaded` 做首次 verify，再对到期的 `waiting_delete` 逐个调用 `deleteSyncedFile`，文件之间检查停止信号 / 租约丢失，可安全停止；某文件得到“暂时无法确认”（`offline`、`error`、其他错误响应、结果无法识别、本地读取失败）→ 给它记退避（`del_retry_at`）后**继续处理后面的文件**；电脑连不上（网络错误、超时）→ 记退避并结束本次删除阶段；`401` → 全局熔断并结束。回执写入（`SyncDb.landReceipt`）在**同一条 UPDATE** 中用子查询按此刻数据库判断是否可删：任务为删除模式 ∧ 该记录 `no_delete = 0` ∧ 内容不在 `sync_protect`（不使用运行开始时读到的任务或记录快照）；判为保留的内容写入保护。首次确认写 `delete_after` 时用子查询取此刻的 `grace_days`（`SyncDb.markVerified`）。全部写 `del_eligible` 的地方：回执写入（唯一可能写 1 的地方）、改为保留、扫描 / 删除复核回到 `observing`、取回标记（都写 0）。扫描保留 `deleted` 记录（不当作“已从手机消失”删掉）。
- 错误处理（`SyncEngine._upload` / `_apiError`）：

| 情况 | 处理 |
| ---- | ---- |
| 网络错误（init / HEAD / commit） | `pending`（保留 `upload_id` 以便续传）+ 退避 2、4、8… 秒（≤ 5 分钟）并调用 `LfbClient.reconnect`，重连失败则本次停止；计入 `errors`，连续 5 次 → `error`（30 分钟后自动回到 `pending`） |
| PUT 连接错误 | 先 `HEAD` 取服务端偏移续传（服务端提前拒绝后断开也属此类），按 409 计次、不计入 `errors`、不重连；同一文件 409 / 连接错误合计超过 3 次，或 `HEAD` 也是网络错误 → 按上一行；`HEAD` 404 → 按会话 404 |
| `409 OFFSET_MISMATCH` | 按响应 `offset` 续传；连续 3 次以上 → 退避重试 |
| commit `500` / `503` / 网络错误 | **保留 `upload_id`**（服务端保留已收全的临时文件，6.4）；退避后先 `HEAD` 确认 `offset = size` 再 commit，不重新 PUT；`503` 另本次停止 |
| `422 CHECKSUM_MISMATCH` | `error`、清会话（服务端已删）；`checksum_fails` + 1，同一内容第 2 次 → 熔断（9.6） |
| 其他 `400` | `error`、清会话 |
| `400 BAD_NAME`（含 248+ 字符等超长名）、名字含 `\` 时的 `400 BAD_PATH` | `kept`（“电脑不支持的文件名”） |
| 会话 `404`（HEAD / PUT / commit） | 清会话重新 init 一次（命中秒传或会话复用）；重新 init 后会话接口仍 `404` → 文件回 `pending` 退避重试（计入 `errors`），**不暂停任务** |
| init `404` / `403` / `507` | 任务暂停（需用户点“继续”） |
| `503` / `429` | 本次停止，文件 `pending` |
| `401` | 全部停止 |
| 5xx / 无法识别的响应 | 退避重试 |

- 取消会话（6.4a，`SyncEngine.cancelSession`，失败忽略）：扫描发现本地文件被删除或 size/mtime 变化而丢弃会话（`ScanStats.dropped`）、上传前复核发现文件已变 / 已不在、读取手机文件失败、用户“重试 / 重新上传”（`SyncController.requeue`）、移除任务（`SyncController.removeTask`，先取会话再删记录）。服务端 init 也会清理同 src 的旧会话，其余 24 小时过期。
- 超时（`LfbClient`）：init / commit / verify 都可能全量读盘算 sha256，统一 10 分钟（`syncHashTimeout`）；PUT 为**空闲超时** 60 秒——请求体按 64 KiB 分段按需发送（受连接背压），每发出一段或收到响应都重新计时，超时以 `abortTrigger` 中止请求；块大小 8 MiB（服务端只排空 ≤ 32 MiB 的请求体，6.2）。
- 回执 `mtime` 可能不等于手机 mtime（服务端钳位、FAT 精度、设时间失败）：App 不解析也不比较回执 `mtime`，本地增量判断只用扫描时记录的 size / mtime。
- App 被杀、重启：`uploading` 先 `GET /api/sync/upload/{id}` 续传；查询失败回到 `pending`（重新 init，有秒传与会话复用兜底）。
- 模式切换（`SyncDb.setMode`）：删除 → 保留：先改任务模式，把已上传记录的内容写入保护（R17），再把所有 `uploaded` / `waiting_delete` 改 `kept`（`reason` 为空）并清除全部 `del_eligible`；删除函数在写日志前后都会重读任务模式，改为保留后不会再删。保留 → 删除：只对此后上传的文件生效，之前已是 `kept` 的文件不纳入删除（已定；改名 / 移动后重新秒传也不纳入，R17）；与其他任务文件夹重叠（R15）或 Android 10 及以下的 SD 卡（R16）时不允许改为删除。删除模式下改宽限天数：等待中的文件按 `verified_at + 新天数` 重算到期时间。
- `deleted` 的文件若之后在原路径又出现同名文件 → 按新文件处理。

### 9.5 删除流程（每个文件）

全部在 `SyncDeleter.deleteSyncedFile(taskId, rel, lease)` 中按顺序执行，函数入口自行检查、不依赖调用方；任一步不通过都不删：

1. **租约**：`lease` 属于该任务，且在数据库中续期成功（已被接管即停止）。
2. **任务**：重读任务 —— 删除模式、未暂停、任务未熔断、全局未熔断、当前连接的电脑 `serverId` 与任务一致、手机时间未倒退（9.6）。
3. **记录**：重读 `sync_files` —— `waiting_delete`、`del_eligible = 1`、`no_delete = 0`、size / mtime / sha256 / itemId 齐全、回执 sha256 = 本地 sha256、已有首次确认时间、`now ≥ delete_after` 且 `now ≥ verified_at + 任务当前宽限天数`（用户调大宽限立即生效）、内容不在 `sync_protect`（R17）。
3a. **覆盖与存储位置**：没有其他任务（不论片库、电脑）的文件夹按路径段覆盖该文件（R15），且不是 Android 10 及以下非主存储上的文件夹（R16）；不满足 → `kept`（原因说明）；原生 `storageInfo` 取不到 → 不删、原地等待。
4. **权限**：全部文件访问权限仍有效（`hasAllFilesAccess`；未提供时视为无权限）。
5. **路径**：`rel` 无空段 / `.` / `..` / 反斜杠；`<任务文件夹>/<rel>` 不跟随链接判定为普通文件（目录、链接都不删）；`resolveSymbolicLinks` 规范化后必须逐字等于“规范化的任务文件夹 + `/` + rel”（路径上任何一段是链接都不等）。不满足 → `kept`（“手机上的路径不是同步文件夹内的普通文件”）；文件已不在 → 不处理（扫描时清理记录）。
6. **本地复核（R4）**：size、mtime 一致 → 全量重算 sha256 = 上传时 sha256 → 再比一次 size、mtime。
7. **当场 verify（R3）**：单条请求（本地重算的 sha256 与 size），结果须为该 `itemId` 的 `ok`；否则按 6.5 表处理（并计入熔断失败率）。
8. **复核**：verify 可能很久 —— 再次续期租约、重读任务与记录（含 sha256 / size / mtime / itemId 未变、内容保护）、覆盖与存储位置、权限、路径、本地 size / mtime。
9. **写删除日志**（`result = pending`，R11），失败不删；写完再重读一次任务、记录、内容保护与覆盖（期间被改为保留 / 熔断 → 日志记 `cancelled`，不删）。
10. **删除**：只删这一个普通文件（`File.delete()`，不递归）；删除后不跟随链接确认路径已不存在。成功 → 日志 `ok`、`deleted`、通知媒体库；失败（抛错或文件仍在）→ 日志 `failed`、`kept`（“删除失败”，`no_delete`），不做其他任何文件操作（R13）。

已知窗口：第 8、9 步的复核与真正删除之间仍有极短的时间差（同一进程内连续调用，毫秒级），无法做到原子；其间被外部替换的文件会被删除。

### 9.6 熔断

| 触发 | 范围 | P4 实现 |
| ---- | ---- | ---- |
| verify（首次或删除前）返回 `mismatch`；回执 sha256 / size 与本地不一致；同一文件 `422 CHECKSUM_MISMATCH` 第 2 次 | 该任务 | 已实现（422 用单独的 `checksum_fails` 计数，不与网络错误等共用 `errors`） |
| 删除前重算本地 sha256 与上传时不一致（size、mtime 未变） | 该任务 | 已实现（R4） |
| 最近 50 次 verify 中 `mismatch` / `missing` / `unknown` 超过 5 次（`offline`、`error`、请求失败不计） | 该任务 | 已实现（`sync_verify`，阈值 `SyncDeleter.maxVerifyFailures = 5`） |
| `507 INSUFFICIENT_STORAGE` | 该任务（上传也暂停，删除仍需手动恢复） | 已实现（上传仍按 P2 暂停，需点“继续”） |
| 对账（9.8）：本地 `uploaded` / `waiting_delete` 的文件在 manifest 中找不到，或 manifest 中 sha256 / size 不同 | 该任务 | 已实现（这些文件改 `kept`） |
| verify 返回 `401`（token 被吊销） | 全局 | 已实现 |
| 手机时间相比记录的最高时间（`sync_meta.clock_high`）倒退超过 1 小时 | 全局 | 已实现（`SyncDeleter.clockBackLimit`） |
| 连接的电脑 serverId 与任务不符 | — | 不熔断：同步与删除都直接不做（`run` 开头与删除函数第 2 步都拒绝）；`reconnect` 校验 serverId，地址上换了电脑视为连不上 |

熔断后：停止删除（`waiting_delete` 原地等待；首次 verify 照常进行，便于发现更多异常），上传照常；发通知“已暂停删除手机文件”+“<文件夹>：<原因>”（原生渠道 `lfb_sync_alert`，默认重要性；未授予通知权限时只在界面显示）；同步页任务卡醒目显示“已暂停删除：<原因>”，全局熔断在页面顶部；任务详情“恢复删除”前展示等待删除的文件列表（最多 20 个）。熔断只记最早的原因，不会自动解除；恢复后到期文件仍逐个走 9.5 全部检查。用户确认恢复全局熔断（`SyncDb.resumeGlobalBreaker(now)`）时把 `clock_high` 重置为当前时间，否则时间倒退引起的熔断会在下一次删除阶段立即再次触发、永远无法解除。

### 9.7 调度

| 场景 | 设计 |
| ---- | ---- |
| 前台 | App 可见且已连接电脑（`openHome`）时：`SyncForeground`（`lib/services/sync_foreground.dart`）每 60 秒对该电脑的全部未暂停任务触发一次同步（扫描只取 size / mtime，有就绪文件才上传），回到前台、播放结束时立即触发一次；触发按任务 id 轮转（`SyncController.autoStartAll`：从上次自动启动的任务之后开始，满 2 个即止），第 3 个及以后的任务也能轮到；`attach` 时按 `WidgetsBinding.lifecycleState` 初始化可见性（启动页自动重试可能在 App 不可见时连上，`AppLifecycleListener` 不会补发 `onHide`），不可见时不触发，等 `onShow`；同步页与它共用同一个 `SyncController`。**P3 实现改为定时轻量扫描，未用 `FileObserver`**，理由：R5 稳定性门槛（最后修改满 60 秒且两次扫描间隔 ≥ 60 秒）使新文件最早约 1–2 分钟后才能上传，FileObserver 只能把“首次发现”提前不到 1 分钟；而它不递归（每个子目录单独注册、inotify 数量有上限）、要原生 + 跨引擎通道，部分 ROM / FUSE 下事件不可靠。代价是前台期间每分钟遍历一次任务目录（大目录的耗电 / 发热待真机评估，07 §1） |
| 后台 | WorkManager 周期任务 `lfb_sync`（15 分钟，`ExistingPeriodicWorkPolicy.UPDATE`），**无网络约束**（`NetworkType.NOT_REQUIRED`）：已核对 work-runtime 2.11.2 字节码，`setRequiredNetworkType` 不带 `NetworkRequest`，`SystemJobInfoConverter` 在 API 28+ 转为 `JobInfo.Builder.setRequiredNetworkType`，JobScheduler 的网络约束要求网络已验证（`NET_CAPABILITY_VALIDATED`，能上外网），局域网无外网 / 门户未认证的 Wi-Fi 上 `CONNECTED` / `UNMETERED` 永不满足，前台却正常；改为不设约束后由 Dart 判定：完全没有网络（原生 `networkState.connected`：任何非 VPN 网络，不要求已验证）→ 立即结束并记“没有网络连接，下次再试”，“仅 Wi-Fi”按任务 `wifiOnlyBlock`。有未暂停任务才排（`scheduleFor`），没有则取消。App 启动、增删任务、改“仅 Wi-Fi” / 暂停时重排（`refreshSyncSchedule`）。执行时（`BackgroundSync`，`lib/services/sync_background.dart`）：读 shared_preferences 的服务器列表与 secure storage 的 token（后台引擎中照常可用，插件只依赖 applicationContext），按任务所属电脑分组 → `reconnect`（已知地址 + UDP 发现，校验 serverId）；无 token / 连不上 / 电脑不符 / 401 → 跳过该电脑、记录原因，下次再试（后台不清 token、不改已保存地址）；每个任务再按 `wifi_only` 判断当前网络 |
| 后台引擎 | 原生 `SyncWorker`（`CoroutineWorker`，`android/.../SyncWorker.kt`）每次运行启动一个无界面 `FlutterEngine`，执行 `main.dart` 的 `@pragma('vm:entry-point') syncBackgroundMain`，同步逻辑与前台共用 Dart 实现；Dart 结束时回调 `finished`，Worker 销毁引擎 |
| 长时间上传 | 扫描后有待传文件时 Dart 请求 `promote` → Worker `setForeground(ForegroundInfo(…, FOREGROUND_SERVICE_TYPE_DATA_SYNC))` 升级为前台服务（常驻通知：剩余文件数 / 字节、当前阶段、“本次停止”按钮；它只停本次，不取消周期任务）；传完自动结束。被拒绝（Android 12+ 后台启动限制：`setForeground` 抛 `IllegalStateException` / `ForegroundServiceStartNotAllowedException`）→ 降级：普通 Worker，Dart 在 9 分钟内（WorkManager 约 10 分钟上限）在块之间安全停止，下次周期继续。原生对 `promote` 一定回复：`setForeground` 在挂在 Worker Job 上的协程中执行，Job 已取消时协程体不执行、执行中取消抛 `CancellationException`，因此回复放在 `invokeOnCompletion`（任何结束方式都 post 到主线程回复，取消 / 失败回 false）；Dart 侧另设 10 秒超时（`promoteTimeout`），超时视为未升级 |
| 停止 | Worker 被停止（10 分钟上限、Android 15 超时、用户点“本次停止”）→ 通道 `stop` → Dart 在当前块传完后停止（`uploading` 与服务端会话保留，下次先 HEAD 续传），Worker 最多等 5 秒后销毁引擎；来不及停时状态同样停在 `uploading` / `pending`（只往保留方向）。停止后不再更新常驻通知：原生 `requestStop` 置 `stopping`、`promoted = false` 并忽略之后的 `progress`，Dart `stop()` 立即停掉进度 ticker（查询中途被停止的那次也不上报），Worker `finally` 中 `cancel(4210)` 撤掉可能残留的 ongoing 通知 |
| 运行中暂停 / 仅 Wi-Fi | 前台控制器与后台每个任务运行期间各有一个 `TaskWatch`（`sync_policy.dart`，每 5 秒）：重读任务的 `paused` / `wifi_only`，`wifi_only` 时重新探测网络；用户在 App 里暂停、打开“仅 Wi-Fi”且当前不满足、Wi-Fi 断开 → 在块之间停下（会话保留），后台结果记“<文件夹>：<原因>”。**未采用**“暂停时清该任务租约 owner 让持有者失租”：持有者最长 30 秒后才在心跳时发现，期间别的执行者已可拿到租约，同一任务会被两方同时上传 / 删除，破坏单实例 |
| Android 14 | Manifest 以 `tools:node="merge"` 给 WorkManager 的 `SystemForegroundService` 声明 `foregroundServiceType="dataSync"`，申请 `FOREGROUND_SERVICE` 与 `FOREGROUND_SERVICE_DATA_SYNC` |
| Android 15 | `dataSync` 每 24 小时累计约 6 小时上限：WorkManager 2.10+ 的 `SystemForegroundService.onTimeout` 会以 `STOP_REASON_FOREGROUND_SERVICE_TIMEOUT` 停止 Worker 并结束服务（已核对 2.11.2 字节码），走上面的“停止”路径；开机后只由 WorkManager 恢复周期任务，不在 `BOOT_COMPLETED` 中启动前台服务 |
| 开机 / 升级 | WorkManager 自身在重启、App 升级后恢复周期任务（`RECEIVE_BOOT_COMPLETED` 由 WorkManager 自带声明）；App 每次启动也会按现有任务重排一次 |
| 国产 ROM | 同步页“后台同步”卡片：显示上次后台运行的时间与结果（`sync_meta`：开始 / 结束时间、结果文字；只有开始没有结束 = 正在进行或被系统中途杀掉）；未忽略电池优化时给“不限制电池”（`ACTION_REQUEST_IGNORE_BATTERY_OPTIMIZATIONS`，自装 APK 不受商店政策限制，失败退到电池优化列表）；小米 / 华为 / 荣耀 / OPPO / vivo 的自启动只给文字说明 +“打开应用设置”（各家自启动页 Intent 不稳定，未做跳转） |
| VPN 绕过 | `bindProcessToWifi`（01 §7.1）已从 `MainActivity` 移到 `LfbApplication.onCreate`（进程级，前台与后台 Worker / 前台服务共用，不解绑）；后台运行期间另持 `WifiLock`（`lfb:sync`，与播放用的锁分开） |
| MulticastLock | 自动发现（01 §2.2）用的 MulticastLock 是进程级单例（`PlatformCommon`，不计引用），按持有者记账（UI 为 `MainActivity`，后台为该次 `SyncWorker`）：全部持有者释放后才真正释放；`MainActivity.onDestroy` 与 `SyncWorker` 的 `finally` 释放自己那份，先结束的一方不会释放另一方仍在用的锁 |
| 单实例 | 租约表 `sync_leases(task_id, owner, expires_at)`（`sync.db` v2）：每个执行者（前台控制器 `ui-*`、后台运行 `bg-*`）在运行 / 刷新索引前取该任务的租约，有效期 2 分钟、每 30 秒心跳续期，过期可被接管；续期失败（已被接管）→ 在块之间安全停止。获取 / 续期 / 释放都是单条 `UPDATE`（不用 UPSERT：minSdk 24 的系统 SQLite 为 3.9），获取时同时检查全部执行者合计的有效租约 < 2（9.2 并发上限）。同一进程的两个引擎经 sqflite 共用一个原生连接（`SqflitePlugin` 静态表），后台以 `rollbackActiveTransactionOnOpen: false` 打开且不 close；同步代码不跨引擎使用事务 |
| 播放 | 本 App 播放页活跃时（`playbackActive`；原生 `SyncBridge` 转告后台引擎）暂停上传：前台在块之间停下、播放结束立即再触发；后台在块之间停下并等待（最长 30 分钟；未升级为前台服务时不超过普通时限剩余时间 `plainLimit − 已用`，超过则结束本次），播放结束后续传。播放标志：进入置真、退出置假；App 退到后台（`hidden` / `paused` / `detached`，播放器已暂停）置假、回到前台置回（`playbackFlagOnLifecycle`）；`MainActivity.onDestroy` 复位原生标志；播放页每 1 分钟心跳重新置真，原生返回距上次置真的时间，超过 3 分钟视为未播放（`playbackFresh`），后台引擎启动时及每 1 分钟重读，清掉进程内残留。电视等其他设备播放时不暂停，服务端侧暂停（类似 06 `pauseOnPlay`）留待实测卡顿后再定 |
| 仅 Wi-Fi | `wifi_only` 已生效（前台、后台都遵守）：需有非 VPN 的 Wi-Fi / 有线网络且不按流量计费（`NET_CAPABILITY_NOT_METERED`，手机热点不算，与 `UNMETERED` 一致）；不满足时前台在任务卡片显示原因（“仅 Wi-Fi：当前没有连接 Wi-Fi”等），后台记入结果。新建任务与任务详情可开关 |
| P2 前台手动 | 点“立即同步”→ 扫描 → 上传本轮已就绪的文件后**结束**（不在控制器里循环等待：仍在等待稳定 / 退避的文件由 `SyncForeground` 下一次 60 秒定时触发处理，避免一直写入的文件让任务永不结束、占住并发名额并持续续租约）；App 退到后台（`AppLifecycleListener.onHide`）→ 在块之间安全停止，`uploading` 与会话保留，下次先 HEAD 续传。全部任务合计最多 2 个同时运行，每任务 1 个文件（P3 起还受租约约束） |
| 用户停止 | 任务卡“停止”（以及暂停、移除）为**用户停止**：定时触发（`start(auto: true)`）跳过该任务，直到用户点“立即同步”或 App 回到前台（`SyncForeground._onShow` → `clearUserStops`）；退到后台、播放、授权失效等**系统停止**（`stopAll`）不影响之后的定时触发 |
| 刷新与上传 | 同一任务的上传与刷新索引互斥（`refreshIndex` 在第一个 `await` 之前置 `refreshing`）；每次执行（一次上传运行 / 一次刷新）用独立的租约持有者（`<控制器 owner>-<序号>`），不会重入或误释放对方的租约；`stopAll` / `dispose` 也停止刷新（扫描与 manifest 分页之间检查，停止后不再对账） |

### 9.8 刷新索引与对账

“刷新索引”（任务菜单）：

1. 全量扫描任务文件夹，size/mtime 变化的重新观察、重算哈希；本地已不存在的文件记录：`deleted` 保留，其他状态删除记录（手机文件已不在，无可删）；因此丢弃的上传会话通知服务端取消（6.4a）。
2. 分页拉取 `/api/sync/manifest?share=`，**不带 `src` 过滤**：服务端秒传会复用本设备同片库同 sha256 的任意旧记录（`src` 可能在别的文件夹，6.1 第 3 步），按 `src` 过滤会把这些文件误报为异常（删除模式下还会熔断）。
3. 对账：
   - 本地 `pending` / `error`，manifest 中有同 sha256、同 size 的记录 → **只计数，不改状态**：manifest 不检查落地文件是否还在 / 被改，交给正常 init，由服务端核对落地文件后秒传（文件已被移走则重新上传）。
   - 本地 `uploaded` / `kept`（正常）/ `waiting_delete`，manifest 中无对应 `itemId` 或 sha256 / size 不同 → 改 `kept`（“电脑上没有对应的同步记录”），其中正在删除流程中的熔断（9.6）。
   - 本地记录丢失（重装 App）：扫描作为新文件观察、入队，init 秒传得到回执（删除模式下重新走 verify 与宽限期）。前提是重新配对后仍是原设备 ID（01 §3.4 指纹识别）：此时 manifest 列出原设备的全部记录，秒传复用原落地文件；指纹不同而成了新设备时 manifest 为空、全部重新上传到新设备目录（不误删，只是重复占用电脑空间）。
4. 对账结果显示：一致 x 个、电脑上已有待确认 y 个、异常 z 个。

### 9.9 删除日志与取回

- “删除记录”（`lib/pages/sync_log_page.dart`）：同步页底部为全部任务（含已移除任务，`deleteLogs()` 不带 taskId）的入口，任务详情为该任务的入口；按时间列出 `delete_log`（结果、时间、大小、手机原路径、电脑上的 `<片库>/<落地路径>`）。导出 CSV **未做**（P4 未实现，需要时另加）。
- 单条“从电脑取回”（`lib/services/sync_restore.dart` 的 `restoreFromPc`）：需当前连接的是该电脑；`/api/download?share=&path=<remote_path>` 流式下载到原目录下以独占方式新建的隐藏临时文件 `.lfb-restore-<随机>`（扫描跳过）→ 校验大小与 sha256 与日志一致 → 以独占方式新建原文件名的空占位（原名已存在就依次试 ` (1)`、` (2)`…，**绝不覆盖已有文件**）→ 确认占位仍为空后把临时文件改名到占位上。任何一步失败只清理本函数自己建的临时文件与仍为空的占位。原目录已不存在时重新建目录。成功后若在任务文件夹内，记为 `kept` 且 `no_delete`（不会再上传后被删），并通知媒体库。`403` → “没有从这个片库下载的权限。文件在电脑上的 <片库>/<落地路径>”；`404` → “电脑上已没有这个文件（可能已被移入回收站）”。
- 取回的并发与保护（第 C 批）：原任务还在 → 全程持该任务的租约（同步 / 刷新索引正在进行 → 提示“这个文件夹正在同步，请稍后再试”，不下载），任务已移除 → 不需要租约；**先**把内容写入 `sync_protect`（失败则不取回），再下载、校验、落位；`SyncDb.markRestored` 先 `INSERT OR IGNORE` 再按主键 `UPDATE`（不会主键冲突）；落位成功但标记失败 → 如实提示“已取回…但未能标记为不再删除，请勿开启删除”（内容保护兜底）。`restoreFromPc` 不抛出；任何失败都取消未读完的下载并清理自己建的临时文件，删除记录页的“取回中”状态在 `finally` 中清除。
- 下载（`LfbClient.openDownload`）：正文 60 秒空闲超时（读取方暂停时不计，超时断开连接并以 `NetworkException` 结束）；`401` 先回调 `onUnauthorized`；错误响应正文读取失败、正文读取出错都映射为 `NetworkException`。

### 9.10 依赖与权限

| 项 | 用途 | 备注 |
| ---- | ---- | ---- |
| `androidx.work:work-runtime:2.11.2`（原生，`app/build.gradle.kts`） | 周期后台任务、`setForeground` 升级为 dataSync 前台服务 | **已选型（P3）**：原生 Kotlin `CoroutineWorker` + 后台 `FlutterEngine` + MethodChannel。未用 `workmanager` 插件：其前台服务配置是任务一开始就升级、整段常驻通知，不能“有待传文件才升级”、不能按文件数 / 字节更新通知与自定义“停止”，降级与 Android 15 超时行为不透明。未用 `flutter_foreground_task`：它是独立前台服务，同样受 Android 12+ 后台启动限制，且要另配周期调度，和 WorkManager 两套生命周期难以互斥。WorkManager 2.10+ 已处理 Android 15 `onTimeout`（2.11.2 字节码核对：停止原因 -128）。周期任务不设网络约束（9.7“后台”：2.11.2 的 `NetworkType.CONNECTED` / `UNMETERED` 在 API 28+ 经 JobScheduler 要求已验证网络） |
| 前台服务 | `dataSync` 前台服务与进度通知 | 用 WorkManager 自带的 `SystemForegroundService`（Manifest merge 声明类型），不另写 Service |
| `sqflite` | 本地 `sync_tasks` / `sync_files` / `delete_log` / `sync_leases` / `sync_meta` | 已加为直接依赖 `^2.4.6`（原为 flutter_cache_manager 的传递依赖）；测试用 dev 依赖 `sqflite_common_ffi`。前台与后台引擎在同一进程共用同一原生连接（9.7 单实例），互斥靠租约 |
| 通知 | 进度通知（P3）、熔断通知（P4） | 原生 `NotificationCompat`：进度渠道 `lfb_sync`（低重要性）；熔断渠道 `lfb_sync_alert`（默认重要性，`PlatformCommon.notifySyncAlert`，前台与后台引擎共用）。未引入 `flutter_local_notifications`。删除 / 取回后 `MediaScannerConnection.scanFile`（`PlatformCommon.scanMedia`） |
| `MANAGE_EXTERNAL_STORAGE` | 全部文件访问 | 自装 APK，不受商店政策约束 |
| `READ_EXTERNAL_STORAGE` / `WRITE_EXTERNAL_STORAGE`（`maxSdkVersion="29"`） | Android 10 及以下 | 已声明（P2）；`MANAGE_EXTERNAL_STORAGE` 同。原生方法 `hasAllFilesAccess` / `requestAllFilesAccess` / `storageRoots` 在 `MainActivity` 的 `com.lanfilebrowser/platform` 通道 |
| `POST_NOTIFICATIONS` | Android 13+ 通知 | 运行时申请 |
| `FOREGROUND_SERVICE`、`FOREGROUND_SERVICE_DATA_SYNC` | 前台服务 | Android 14+ 必需后者 |
| `RECEIVE_BOOT_COMPLETED` | 重启后恢复 WorkManager | WorkManager 自带 |
| `REQUEST_IGNORE_BATTERY_OPTIMIZATIONS` | 电池优化引导 | 可选 |
| `WAKE_LOCK` | 前台服务上传期间保持 CPU | WorkManager 自带；WifiLock 见 05 §2.4 |

## 10. 管理页改动

| 位置 | 内容 |
| ---- | ---- |
| 片库设置 → 权限 | “从手机上传”开关说明补充：“开启后手机可把文件夹同步到此片库”；开关关闭时提示“已有的手机同步会暂停” |
| 片库设置 → 同步来源（新区块，仅 `perms.upload` 开启时显示） | 列表：设备目录（`sync_dirs.dir`）与当前设备名、手机文件夹（`path` 第二段）、文件数、总大小、最近同步时间；数据来自 `sync_items` 按设备与 `path` 首两段聚合 |
| 空间 | 片库所在盘剩余空间与预留余量；低于预留余量 + 10 GiB 时黄色提示“空间不多，手机同步可能暂停” |
| 冲突提示 | 该片库同时是加密片库（不能作为目标，手机端已暂停）或某整理库的源（同步文件会被整理移走，手机不会删除）时显示说明 |
| 接口 | `GET /api/admin/shares/{id}/sync`（`localOnly`），只读；本期不提供管理页删除同步记录 |

## 11. 测试清单

### 11.1 服务端（TDD，先写失败测试）

测试：`server/internal/syncup/syncup_test.go`（服务层）与 `server/internal/api/sync_handlers_test.go`（HTTP 层）。

| # | 用例 | 对应 | 测试 |
| ---- | ---- | ---- | ---- |
| S1 | 客户端路径 `../x`、`a/../../b`、`/abs`、`\\?\C:\`、`..\..\x`、单段 → `400 BAD_PATH`；`C:x`、`CON.jpg`、尾点、尾空格、控制字符、`?`、含 `\` 的段、段以 `.` 开头、`.lfb-upload-x`、`desktop.ini` → `400 BAD_NAME`；均无文件创建 | 5.2 | `TestCheckClientPath`、`TestSyncInitBadPaths` |
| S2 | 设备目录或其下文件夹是指向片库外的目录联接 → `404`，外部目录无文件 | 5.2、03 §2.3 | `TestSyncJunctionEscape` |
| S3 | 无 `upload` 权限 → 所有同步接口 `403`（含会话建立后关闭权限） | 5.1 | `TestSyncNoUploadPerm` |
| S4 | 片库不存在 / 对本设备不可见 / 是加密片库（带与不带 `X-Vault`）→ `404`，响应与不存在完全相同；不可见先于路径校验；离线 `503` | 5.1 | `TestSyncShareHidden` |
| S5 | `?t=` 访问任一同步接口 → `401` | 6 | `TestSyncRejectsQueryToken` |
| S6 | 他设备的 `uploadId` → `404`；他设备的 `itemId` → verify `unknown` | 6 | `TestSyncOtherDevice` |
| S7 | PUT `offset` 错位 → `409 OFFSET_MISMATCH` 且附正确 `offset`，文件字节不变；未收全 commit → `409`；续传后 commit 成功；重复 commit `404`、重新 init 秒传 | 6.2、6.4 | `TestSyncOffsets` |
| S8 | PUT 超出声明大小 / 空块 / 负偏移 → `400`，不写入 | 6.2 | `TestSyncOffsets` |
| S9 | 声明 sha256 与内容不符 → `422`，无落地文件、无临时文件、无记录、会话删除 | R2 | `TestSyncChecksumMismatch` |
| S10 | commit 各步注入失败（Sync、读取、改名、写记录）→ 无回执、无记录；Sync / 读取 / 改名失败保留临时文件与会话、故障消除后重试 commit 成功；写记录失败时落地文件保留且再 init 能补记录 | R2、7.1 | `TestCommitFaults` |
| S11 | 目标已有同名不同内容文件 → 落地为 ` (1)`，原文件字节与 mtime 不变；同名同内容 → `duplicate`，不产生第二份；init 时已有同名同内容 → `exists` 并补记录 | R6 | `TestSyncNameConflicts` |
| S12 | 多个会话并发 commit 同名 → 各自得到不同名字，无覆盖；选名后外部程序抢先写入同名文件 → 不覆盖，落地为下一个序号；`RenameNoReplace` 目标已存在（含仅大小写不同）→ `ErrExist`，目标与临时文件都不变 | 7.1 | `TestConcurrentCommitSameName`、`TestCommitDoesNotOverwriteFileCreatedDuringCommit`、`TestRenameNoReplace` |
| S13 | 秒传：同设备同片库同 sha256（路径不同也复用）→ `exists`；他设备不复用；落地文件被删后不再秒传 | 6.1 | `TestSyncInstant` |
| S14 | 剩余空间不足（注入）→ init / PUT `507`，init 不建临时文件 | R10 | `TestSyncInsufficientStorage` |
| S15 | verify：正常 `ok`；落地文件被改一个字节（大小与 mtime 都还原）→ `mismatch`；被删 / 改名 / 移走 → `missing`；无记录 → `unknown`；请求 sha256 与记录不同 → `mismatch` | R3 | `TestSyncVerify` |
| S16 | verify 不使用缓存：同一文件连续两次 verify，中间修改内容 → 第二次 `mismatch` | R3 | `TestSyncVerify` |
| S17 | verify 批量 0 条 / 超过 100 条 / 多条合计超 2 GiB → `400`；单条不限大小 | 6.5 | `TestSyncVerifyLimits` |
| S18 | 会话 24 小时无活动 → 视为不存在并清理临时文件与会话；未过期会话在服务端重启后可续传 | 7.2 | `TestCleanupAndResumeAfterRestart` |
| S19 | 启动清理只删已过期会话的临时文件，不删可续传的；片库已移除只删行 | 7.2 | `TestCleanupAndResumeAfterRestart` |
| S20 | 每设备会话上限 → `429`，他设备不受影响 | 7.3 | `TestSyncTooManyUploads` |
| S21 | manifest 只含本设备、分页正确、`src` 前缀过滤 | 6.6 | `TestSyncManifest` |
| S22 | 错误 `message` 不含真实路径；日志无 token | 7.6 | `TestSyncNoLeaks` |
| S23 | 落地文件 mtime 等于手机 mtime | 7.1 | `TestSyncUploadFlow` |
| S24 | 强制前缀：落地路径 = 设备目录 + 客户端路径；客户端路径含 `..`、绝对路径、试图逃出前缀 → `400`；设备目录首次生成后固定（设备改名不影响），同片库内他设备同名加 ` (1)` | 5.2 | `TestSyncInitBadPaths`、`TestSyncOtherDevice`、`TestDeviceDirFixedAndUnique`、`TestDirName` |
| S25 | 同一手机文件连续改写后 init（旧 `uploadId` 被丢弃）→ 不 `429`，旧会话的临时文件删除、不计入空间预检；不同 `src` 映射到同一路径的会话不受影响 | 6.1、7.2 | `TestSyncInitDropsAbandonedSessions`、`TestConcurrentCommitSameName` |
| S26 | 取消会话 `DELETE`：删临时文件与会话、释放名额；他设备 / 不存在 / 重复取消 → `204` 且不影响他人会话；`?t=` → `401` | 6.4a | `TestSyncCancel` |
| S27 | PUT 提前出错（偏移不一致、会话不存在）时 8 MiB 请求体被排空：原始 TCP 客户端先写完整块再读，收到 `409` + `offset` / `404`，同一连接可继续使用 | 6.2 | `TestSyncPutEarlyErrorDrainsBody` |
| S28 | 内容不一致或 duplicate 时临时文件被占用删不掉 → 会话行保留，过期清理后删除；不留孤儿 | 7.2 | `TestCommitChecksumKeepsRowWhenTmpLocked`、`TestCommitDupKeepsRowWhenTmpLocked` |
| S29 | verify：落地文件被以不共享方式独占打开 → `error`（不是 `missing`）；释放后 `ok`；文件或目录被删 → `missing`；请求 context 已取消 → `error` | 6.5 | `TestVerifyLockedFileIsError`、`TestVerifyCanceledIsError` |
| S30 | `Chtimes` 注入失败 → commit 成功、回执 mtime 为实际值；越界 mtime（`MaxInt64`、负数等）钳到 1980–2107 后 commit 成功 | 6.1、6.4 | `TestCommitChtimesFailureNotFatal`、`TestInitClampsMtime` |
| S31 | 可复用会话先于目标处同名文件的全量哈希；init 的 context 已取消 → 中止、不建会话；mtime 被改后的补记录复用原 `itemId`，`sync_items` 无重复行 | 6.1、7.5 | `TestInitReusesSessionBeforeHashing`、`TestInitHashHonorsContext`、`TestNoDuplicateItems` |
| S32 | 哈希在 context 取消后一个块内返回 | 7.1、7.3 | `TestHashFileHonorsContext` |
| S33 | 临时文件被其他句柄以不共享删除方式占住 300 ms 后释放 → `RenameNoReplace` 重试后成功 | 7.1 | `TestRenameNoReplaceRetriesSharingViolation` |
| S34 | 文件名 252 字符（目标处同名已存在）、UTF-16 超 255 的文件名 / 目录名、加设备目录后总长超 4096 → init 即 `BAD_NAME`；248 字符可以 | 5.2 | `TestInitRejectsNamesTooLongForNumbering` |
| S35 | init 建临时文件期间运行清理、并发查询会话 → 会话不被删、无孤儿；清理取快照后会话被续期 → 不删 | 7.2 | `TestInitSessionSurvivesCleanupDuringCreate`、`TestCleanupRechecksExpiry` |
| S36 | verify 的 `size` 合计溢出（`1` + `MaxInt64`）→ `400` | 6.5 | `TestSyncVerifySizeOverflow` |

### 11.2 App（单元 / widget）

| # | 用例 |
| ---- | ---- |
| A1 | 状态机属性测试：随机注入网络错误、超时、5xx、409、404、App 重启，`File.delete` 只在 `waiting_delete` 且 R3+R4 当场通过时被调用 |
| A2 | 保留模式永不调用删除 |
| A3 | 宽限期：未到期不删；到期时 verify `missing` / `mismatch` → 不删、`kept` |
| A4 | 本地文件在 verify 前 / 后被修改（size 或 mtime 变）→ 不删、回到 `pending` |
| A5 | 熔断各触发条件 → 之后无删除调用；手动恢复后才继续 |
| A6 | 删除日志写入失败 → 不删 |
| A7 | `File.delete()` 返回 false → `kept`，无其他文件操作 |
| A8 | 跳过规则：`.pending-*`、`.trashed-*`、隐藏目录、临时扩展名、`.aria2` 伴随文件 |
| A9 | 稳定性门槛：大小持续变化的文件不入队 |
| A10 | 增量哈希：size+mtime 不变不重算 |
| A11 | 上传顺序为 (mtime 升序, 路径)；正在上传的文件不被新文件打断 |
| A12 | 对账：manifest 缺记录 → 熔断；本地丢失记录 → 恢复为 `uploaded` 且重新计宽限期 |
| A13 | 模式由删除改为保留 → `waiting_delete` 全部 `kept` |
| A14 | serverId 不符 / 401 → 全局熔断 |

第 C 批（删除保护：R15–R17、退避、当前宽限、回执子查询、取回租约与保护、下载失败路径、全局删除记录、移除任务不用事务）在 `test/sync_review_c_test.dart`。

App 测试位置：A2、A8–A12 在 `test/sync_test.dart`；P3 在 `test/sync_p3_test.dart`；A1、A3–A7、A12（删除模式对账）–A14 及删除前检查 1–10、取回在 `test/sync_p4_test.dart`（A14 中 serverId 不符按 9.6 为“不删、不熔断”）；R14 静态检查在 `test/sync_test.dart`。

### 11.3 手工验证（真机 + 真电脑）

- 上传中断网、关 Wi-Fi、切换 Wi-Fi、杀 App 进程、重启手机、重启电脑 / 服务端 → 续传成功，无重复落地，无残留临时文件（24 小时后）。
- 上传中拔掉片库所在移动硬盘 → `503`，任务暂停；插回后继续；删除模式下期间无删除。
- 删除模式全流程：宽限期 0 天与 1 天；宽限期内在电脑上把文件移走 / 修改 / 删除 → 手机不删并提示。
- 电脑盘接近满 → `507`、熔断通知、管理页空间提示。
- 后台：锁屏放置数小时后是否按周期同步；国产 ROM（小米 / 华为 / OPPO / vivo）各一台的电池优化与自启动表现；Android 14 / 15 前台服务通知与 6 小时上限。
- 开着 VPN 时后台同步能否绕过（9.7 绑定位置调整后）。
- 大文件（> 4 GB 视频）、大量小文件（> 10000 张照片）首次同步耗时、耗电与发热；同步期间电视播放是否卡顿。
- 相册在手机文件删除后是否刷新；“从电脑取回”后相册能看到。

## 12. 分期

| 阶段 | 内容 | 验收 |
| ---- | ---- | ---- |
| P1 | 服务端：迁移 500–502、6.1–6.6 接口、7.1–7.6、新错误码、管理页同步来源与空间（第 10 节） | 11.1 全部通过。**进度**：接口、迁移、错误码、清理与 11.1 测试已完成（`internal/syncup`、`internal/api/sync_handlers.go`）；第 10 节管理页（`GET /api/admin/shares/{id}/sync` 与页面区块）未做 |
| P2 | App 前台手动同步，**仅保留模式**：权限引导、任务管理、扫描与跳过规则、哈希、上传与续传、状态机（无删除边）、刷新索引 | 11.2 中 A2、A8–A12。**进度**：已实现（`lib/services/sync_*.dart`、`lib/pages/sync_page.dart`、`sync_add_page.dart`，入口：首页设置 →“同步到电脑”），测试 `test/sync_test.dart`（假服务端 `test/sync_fake_server.dart`）；未上真机（07 §1） |
| P3 | 后台调度：WorkManager、前台服务、`bindProcessToWifi` 迁移、单实例、电池优化引导、前台近实时（定时扫描，未用 FileObserver，见 9.7） | 11.3 后台各项。**进度**：已实现（`lib/services/sync_background.dart`、`sync_foreground.dart`、`sync_lease.dart`、`sync_policy.dart`，原生 `SyncWorker.kt`、`PlatformCommon.kt`、`LfbApplication.kt`），测试 `test/sync_p3_test.dart`（租约并发 / 过期接管 / 释放、仅 Wi-Fi、播放暂停恢复、后台入口安全退出、模拟系统停止后续传）；原生部分只编译通过，未上真机（07 §1） |
| P4 | 删除模式（**最后上线**）：verify、宽限期、熔断、删除日志与取回 | 11.2 全部；11.3 删除各项；先在开发者自己的手机上用宽限期 7 天跑满两周。**进度**：已实现（`lib/services/sync_delete.dart`、`sync_restore.dart`、`lib/pages/sync_log_page.dart`，`sync.db` v3），测试 `test/sync_p4_test.dart`（A1 属性测试、A3–A7、A12–A14、路径 / 链接 / 目录、权限、租约、日志失败、取回不覆盖与校验）与 `test/sync_test.dart` 静态检查（R14）；未上真机（07 §1）；CSV 导出、单独的“立即执行到期删除”按钮未做（“立即同步”会顺带执行到期删除） |

## 13. 需同步更新

| 文档 / 代码 | 内容 |
| ---- | ---- |
| CLAUDE.md | ~~数据存储号段增加“500–599 同步”~~（已改）；文档索引已加 08 |
| `server/internal/store/migrations.go` 注释 | ~~号段表增加 500–599~~（已改） |
| 03-file-api.md | ~~§3 权限表 `upload` 行补“`/api/sync/*`”；§4.9 启动清理改为“只清理不在 `sync_uploads` 中的 `.lfb-upload-*`”并改用不覆盖改名；§7 错误码表加 6.7 的五个~~（已改） |
| 04-vault.md | ~~§7 隐藏范围补一行：同步接口对加密片库一律 `404`~~（已改，并在 §6 注明例外） |
| 01-connection.md | ~~§7.1 绑定 Wi-Fi 的位置改到 Application（9.7）~~（已改，P3） |
| 管理页设计 v5 | 片库设置“同步来源”区块与空间提示 |
| 07-notes.md | “后续实现须知”中的条目已更新为服务端 P1 进度；不覆盖改名在 FAT / exFAT、网络盘上的实测已补进 §1 |

## 14. 已知限制与风险

| 风险 | 说明 / 缓解 |
| ---- | ---- |
| 局域网明文 HTTP | 同网段可抓包看到上传的文件内容（01 §4）；删除依据是服务端磁盘上的 sha256，抓包者无法伪造 `ok` 除非能冒充服务端（同网段 ARP 欺骗 + 已知 token）——已接受，见 07 §2 |
| 服务端被冒充 | 有人冒充电脑回复 verify `ok` 会导致误删；缓解：serverId 校验、熔断（回执与 verify 的一致性），根本解决需 01 §4 的证书固定 |
| 断电与改名持久性 | Windows 不能 fsync 目录；commit 返回后立刻断电，极端情况下落地文件可能丢失。缓解：删除前的 verify 在至少宽限期后进行，会发现文件不在 |
| verify 的磁盘开销 | 删除模式下每个文件至少读两遍（commit、verify ×2）；大视频库在移动硬盘上较慢，全局串行队列避免抢盘 |
| 后台不可靠 | 国产 ROM 可能长期不执行后台任务；Android 15 的 6 小时上限会使首次大批量同步分多天完成。缓解：前台“立即同步”，任务页显示上次后台同步时间 |
| 文件名不兼容 | Android 允许 `:`、`?` 等 Windows 不允许的字符，服务端返回 `BAD_NAME`、不自动替换；这些文件不上传、不删除（`kept`），需用户手动改名 |
| 大小写 | Windows 片库大小写不敏感：手机上仅大小写不同的两个文件，第二个落地为 ` (1)` |
| 手机时间不准 | 宽限期按手机时间计；时间倒退触发熔断，时间前跳会提前删除（但仍有 R3 保底） |
| 落地后被整理移走 | 同步目标也是整理源时文件会被移走，手机永远不会删除（安全方向） |
| 电池与发热 | 首次同步需计算大量 sha256；只在充电时做首次全量的选项可后续加 |
| 重装后成了新设备 | 指纹（01 §3.4）在恢复出厂、换 APK 签名（调试包 ↔ 正式包）、Android 7 及以下、取不到 ANDROID_ID 时会变或不上报，重新配对成为新设备：全部文件重传到新设备目录 `<手机名> (1)`，原目录与记录保留（安全方向，只多占空间）。管理页删除设备后同指纹也按新设备处理 |
| 冒用设备记录 | 知道某手机 ANDROID_ID（需 root / adb，其他 App 读到的值不同）且拿到 PIN 的人可接管该设备记录（看到其 manifest、原手机被踢下线）；配对本身仍需 PIN / 一次性码，已接受（07 §2） |

## 15. 已定事项

原“待确认问题”已全部确定，结论已写回正文：

| # | 事项 | 结论 | 见 |
| ---- | ---- | ---- | ---- |
| 1 | 落地路径前缀 | **服务端强制**设备目录前缀；客户端只传 `<手机文件夹名>/<相对路径>`；设备目录首次同步时由设备名生成并记入 `sync_dirs`，之后改名不影响 | 5.2、6.1、7.5 |
| 2 | Windows 不支持的文件名 | 不自动替换；服务端 `400 BAD_NAME`，App 留在手机上不删并提示 | 5.2、6.7、9.4 |
| 3 | 电脑上落地文件被删 / 移走 | 不自动重传；App 列表给“重新上传” | 6.5、9.4 |
| 4 | 任务从“保留”改为“确认后删除” | 只对之后上传的文件生效 | 1、9.4 |
| 5 | 秒传复用范围 | 按“同设备 + 同片库 + 同 sha256”复用，可接受（手机上改名 / 移动后回执指向旧落地路径） | 6.1 |
| 6 | 服务端预留空间 | max(2 GiB, 卷容量 2%)，固定不可配 | 7.4 |
| 7 | 移动数据 | 默认仅 Wi-Fi，任务内可关闭 | 1、9.1 |
| 8 | 与播放争抢 | 本期只在本 App 自己播放时暂停上传；服务端侧不暂停 | 9.7 |
| 9 | 重装 App 后的设备身份 | 配对时上报硬件指纹 sha256(ANDROID_ID:serverId)，同指纹沿用原设备 ID（旧 token 全部作废），继续用原设备目录与同步记录；删除设备连同指纹删除，不被复活 | 01 §3.4、5.2、9.8 |
