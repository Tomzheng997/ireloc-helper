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
- worse_query 已接入：pathleak inode 扫描枚举容器（慢，首次可达数分钟，
  结果缓存），逐个消费扩展读 xattr 得 bundle ID；上游 README 标注支持
  iOS 26.0–26.7.2 / 27.2，27.3 beta 1 是否可用以真机实测为准
- hotd0g 兜底仍为接口占位，未接入
- 本工程以 GPL-3.0-or-later 管理

研究依据见上级目录 `research-exploit.md`、`research-ireloc-intents.md`。
