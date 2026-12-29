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
