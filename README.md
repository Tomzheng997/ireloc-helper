# iReloc 辅助 App（双 App 一键联动）

与 iReloc 配合的辅助 App：实时定位仪表盘、锁定/回弹判定、经
`ireloc://` URL Scheme 与快捷指令联动、目标 App 定位缓存清理
（删前备份可还原）。

## 结构
- `project.yml` — XcodeGen 工程定义（iOS 16+，bundle `com.zailang.irelochelper`）
- `iRelocHelper/Models/` — 共享类型（目标坐标、定位读数、锁定状态）
- `iRelocHelper/Location/` — CoreLocation 监测与锁定/回弹判定
- `iRelocHelper/Link/` — iReloc URL Scheme 构造与打开
- `iRelocHelper/Intents/` — 快捷指令动作（等待锁定/启动/停止）
- `iRelocHelper/Cache/` — 沙盒访问（worse_query 已接入、hotd0g 兜底占位）
  与缓存清理/备份还原
- `iRelocHelper/Cache/Escape/` — worse_query + pathleak 上游源码原样内嵌
  （forcequitOS/worse_query，GPL-3.0-or-later，许可见
  `LICENSE-worse_query-GPL-3.0.txt`；2026-12-29 经用户确认复制，哈希与上游一致）
- `Config/iRelocHelper-Bridging-Header.h` — 暴露 worse_query/pathleak 给 Swift
- `iRelocHelper/Views/` — 大字号仪表盘界面
- `Config/` — Info.plist 与 entitlements（只声明 1 个 App Group，不声明 Siri）

## 构建
本机（Linux）无 Xcode，不能编译。需在 macOS 上：
1. `brew install xcodegen && xcodegen generate`（在本目录）
2. Xcode 打开生成的工程，签名用个人团队（免费 Apple ID 即可，
   AltStore 重签名时会自动创建 App Group）
3. 归档未签名 IPA 后经 AltStore 装到 iPhone

注意免费签名每设备 3 个自签 App：AltStore + iReloc + 本 App 正好占满，
7 天过期需 AltStore 刷新。

## 已知边界
- 改不了「外设产生」来源标记（locationd 盖章）
- 自动开关不了系统定位服务总开关，远距离模拟后可能需手动关开一次
- 清缓存前目标 App 须先关闭（非越狱无法强杀其他 App）
- worse_query 已接入：27.3 beta 1 实测只能到 AppGroup / 系统区，
  对 Data/Application 会被内核拒发扩展（错误码 -6）
- hotd0g 兜底已接入 `Cache/Escape/Hotd0gShim.m`（PhotosFileProvider
  路径穿越路线 `hd_photos_grant`），worse_query 打不开目标容器时自动改走；
  0.3.12 修掉了 grant 不返回 handle 导致兜底恒失败的问题
- 容器定位优先用 containermanager 的 `container_query_set_identifiers`
  按 bundle ID 精确查路径；csstore 解析只做兜底，并在消费扩展后读
  xattr 核对容器归属，防映射错位清错 App
- 本工程以 GPL-3.0-or-later 管理

研究依据见上级目录 `research-exploit.md`、`research-ireloc-intents.md`。

## 0.3.13 安全性收紧（掉登录/断网事故修复）

0.3.12 在美团上实测清理 280 个文件后，目标 App 掉登录、地图页报
"无法连接到网络"。原因与修复：

- 关键词 `map` 之前是子串匹配，命中了美团日志框架的 `logan.mmap2`
  等大量无关文件。现在弱关键词（map/geo/city/place/poi/nearby/
  district/region）必须**整词**命中，强关键词（location/latitude/
  longitude/gcj02/amap 等）才允许子串。
- 新增受保护路径与受保护内容关键词：cookie / session / token / auth /
  login / account / keychain / logan / crash / 统计 SDK 等一律不删、
  不锁；内容里含会话标识的文件即使名字像定位缓存也整份跳过。
- 搜索范围移除 `Library/HTTPStorages` 与 `Library/WebKit`（Cookie 与
  网站数据所在目录）。
- 放回锁定快照时跳过受保护条目，避免旧快照覆盖当前登录态。
- 「解锁」现在会扫描整个容器解除所有只读/不可变标志，覆盖旧版本
  误锁的登录态文件（急救入口）。

## 0.3.14 隐私模式 + 清除全部数据（强重置，与普通定位清理分开）

底部新增「隐私」页。对已选应用可打开隐私模式后做强重置，
让它尽量像刚装上一样重新开始，用于隐私保护：

- 清理范围：目标 App 容器内 `Library/Caches`、
  `Library/Preferences`、`Library/Application Support`、
  `Library/WebKit`、`Library/HTTPStorages`、`tmp` 的全部普通
  文件；可选连 `Documents` 一起清（默认关，会删本地文档/下载）。
- 明确会退出登录、清 Cookie/会话——这与普通定位清理相反。
  普通清理 0.3.13 的登录态护栏（protectedPathFragments 等）
  未改动，隐私重置是用户明确打开开关、二次确认后才执行的
  独立路径（`Cache/PrivacyReset.swift`）。
- 安全护栏：只删容器内普通文件，跳过符号链接，路径标准化
  校验在容器内，不删容器根和容器元数据文件
  （`.com.apple.mobile_container_manager.metadata.plist` 等）；
  先全部备份到本 App 容器
  `Backups/privacy-<bundleID>-<时间戳>/`（manifest.json 复用
  BackupManifest 格式），全部成功才删，任一备份失败一个都
  不删；备份空间不足如实报错不删；单文件超过 256 MiB 跳过
  并在预览/结果中如实报告跳过数，不宣称清干净。可按
  manifest 还原（含当时登录态）。
- 预览：按目录分组列出将清文件数与总大小，不删。
- 若该应用有定位锁定快照/只读锁定，重置前先解锁并删除
  锁定快照，避免删不掉或旧缓存放回污染新环境。
- 隐私清单卡列出人工步骤（拒绝跟踪/精确定位/通讯录相册、
  换 IP、隐藏邮箱、新账号、删同厂商全部 App 换 IDFV），
  按钮只跳系统设置真实入口，不做假开关。

边界（如实标注，不等于新手机）：IDFV（需删同厂商全部 App
才会换）、钥匙串、DeviceCheck / App Attest、机型与系统版本
等系统接口层标识清不掉；账号、IP、Wi-Fi 等旁证不在范围内。
认真做设备指纹的应用仍可能认出是同一台设备。

### 清除全部数据（0.3.14 同版）

隐私页每应用另有独立的红色「清除全部数据并启动」与
「预览全部数据」：

- 范围：目标 App 数据容器内全部普通文件——`Documents`、
  `Library` 全部子目录（Caches/Preferences/Application
  Support/WebKit/HTTPStorages 等）、`tmp`、容器根下其他
  文件。只保留容器元数据
  （`.com.apple.mobile_container_manager.metadata.plist`
  及同类）和容器目录结构本身（空的 Documents/Library/tmp
  目录保留）。跳过符号链接，路径标准化校验必须在容器内。
- 与隐私重置共用同一套先备份后删机制：备份到
  `Backups/clearall-<bundleID>-<时间戳>/`（manifest.json），
  全部备份成功才删，失败一个都不删；单独的还原入口与字段
  `clearAllLastResetAt` / `clearAllLastBackupPath`（容错解码）。
  单文件超过 256 MiB 跳过并报跳过数，备份空间不足如实
  报错，不静默跳过后宣称清干净。
- 预览按顶层目录（Documents/Library/tmp/容器根目录文件）
  分组报文件数与总大小。
- 清除前同样先解锁只读锁定、删除定位锁定快照，避免旧
  缓存放回污染。二次确认明确会退出登录、删除本地文档/
  下载/数据库/设置，恢复到接近刚安装；先划掉目标 App。
- 与安卓的差别（如实标注）：iOS 的定位/相册等系统权限
  （TCC）、钥匙串、IDFV、DeviceCheck 不在容器里，清全部
  数据也清不掉，权限弹窗可能不会重新出现，不与安卓
  「清除存储」完全一致。

### 三档区别

| 档位 | 范围 | 登录态 |
|---|---|---|
| 定位清理（应用页） | 只删疑似定位缓存，登录态/Cookie 受保护 | 不动 |
| 隐私重置（隐私页） | 缓存/偏好/应用支持/WebKit/HTTPStorages/tmp，Documents 可选 | 清，会掉登录 |
| 清除全部数据（隐私页） | 容器内全部普通文件，只留元数据与空目录，接近刚安装 | 全清，会掉登录 |


## 0.3.19 软件模拟直接开启（照搬 AltLoad DVT 链路）

外设锁定后，辅助 App 内直接开启 DVT 软件定位模拟到同一坐标，
不再依赖快捷指令（快捷指令保留为兜底按钮）。链路：配对文件 →
WireGuard 回环隧道（10.7.0.1）→ RemotePairing pair-verify →
TLS-PSK 隧道 → RSD → DDI 挂载 → DTX LocationSimulation，
每 3 秒重发坐标保活，断开即恢复真实定位。

- `RustCore/` — Rust 核心子集（tunnel/loopback/simulate_location/
  ensure_ddi/FFI），裁自 AltLoad core，依赖 idevice（MIT）。
- `iRelocHelper/DVT/` — Swift 胶水：状态机、DDI 下载、隧道检测、
  配对文件（优先经沙盒逃逸从 AltLoad 容器读取，文件导入兜底）、
  静音音频保活、设置卡片。
- 配对文件只存本机 App 容器，不外传。
- 已知约束：iOS 一次只能开一个 VPN，同步开启前须切到 WireGuard
  的 AltLoad 隧道（与日常代理互斥）；与 AltLoad/SideStore 抢
  51820 应答端口，先绑先得；App 被系统杀掉模拟即断。

Based on AltLoad by mirazbakis – https://github.com/mirazbakis/AltLoad
（AltLoad License v6，个人非商业、自用不分发，许可见
`RustCore/LICENSE-AltLoad.md`；idevice 为 MIT。）
