import AppIntents
import Foundation

/// 辅助 App 暴露给快捷指令的动作（iOS 16+）。
///
/// 推荐编排（快捷指令当总指挥）：
/// 清缓存动作 → iReloc「指定坐标定位」或本文件的 OpenIRelocIntent
/// → WaitForLockIntent 等锁定 → 打开目标 App。
///
/// 注意：App Intents 元数据（Metadata.appintents）必须由完整 Xcode 的
/// appintentsmetadataprocessor 在构建时生成，命令行 swiftc 编不过这一关。

// MARK: - 等待锁定

/// 等待虚拟定位锁定：坐标误差 <25m 且带「外设产生」标记才算锁定
/// （判定逻辑在 LocationMonitor 内）。超时返回 false，不抛错，
/// 方便快捷指令用「如果」分支提示用户手动开关一次定位服务。
struct WaitForLockIntent: AppIntent {
    static var title: LocalizedStringResource = "等待虚拟定位锁定"
    static var description: IntentDescription = IntentDescription(
        "轮询系统定位，直到坐标锁定到目标位置（误差小于 25 米且为外设产生），或超时返回未锁定。后台等待需要「始终」定位权限。"
    )
    // 不拉前台：串联流程里前台刚切到 iReloc，等待动作在后台完成即可。
    static var openAppWhenRun: Bool = false

    @Parameter(title: "超时（秒）", default: 15)
    var timeoutSeconds: Double

    @Parameter(title: "目标纬度")
    var latitude: Double?

    @Parameter(title: "目标经度")
    var longitude: Double?

    static var parameterSummary: some ParameterSummary {
        Summary("等待虚拟定位锁定，最多 \(\.$timeoutSeconds) 秒")
    }

    func perform() async throws -> some IntentResult & ReturnsValue<Bool> & ProvidesDialog {
        let target: TargetCoordinate?
        switch (latitude, longitude) {
        case let (.some(lat), .some(lon)):
            let coordinate = TargetCoordinate(latitude: lat, longitude: lon)
            guard coordinate.isValid else {
                return .result(value: false, dialog: "目标坐标无效，未开始等待。")
            }
            target = coordinate
        case (.none, .none):
            // 不给坐标：只等外设定位出现，不校验具体位置。
            target = nil
        default:
            return .result(value: false, dialog: "目标纬度和经度需要同时填写，或同时留空。")
        }

        let timeout = timeoutSeconds.isFinite
            ? min(max(timeoutSeconds, 0), 300)
            : 15

        let monitor = LocationMonitor()
        monitor.setTarget(target)
        monitor.start()
        let locked = await monitor.waitForLock(timeout: timeout)
        monitor.stop()

        let dialog: IntentDialog = locked
            ? "虚拟定位已锁定。"
            : "超时未锁定。可手动关开一次系统定位服务（远距离等 15 秒以上）后重试。"
        return .result(value: locked, dialog: dialog)
    }
}

// MARK: - 启动 iReloc

/// 经 `ireloc://start` URL Scheme 启动指定坐标模拟。
/// 返回 true 只代表打开请求已发出；iReloc 无状态回调，
/// 是否锁定请在后面接 WaitForLockIntent 判定。
struct OpenIRelocIntent: AppIntent {
    static var title: LocalizedStringResource = "启动虚拟定位"
    static var description: IntentDescription = IntentDescription(
        "打开 iReloc 并以指定坐标启动虚拟定位。坐标可为 WGS-84 或 GCJ-02（高德/腾讯）。"
    )
    // 打开 ireloc:// 需要本 App 在前台发出请求，随后前台切到 iReloc。
    static var openAppWhenRun: Bool = true

    @Parameter(title: "纬度")
    var latitude: Double

    @Parameter(title: "经度")
    var longitude: Double

    @Parameter(title: "地点名称")
    var name: String?

    @Parameter(title: "输入为 GCJ-02（高德/腾讯坐标）", default: false)
    var isGCJ02: Bool

    @Parameter(title: "显示刷新浮窗", default: false)
    var refresh: Bool

    static var parameterSummary: some ParameterSummary {
        Summary("启动虚拟定位到纬度 \(\.$latitude)、经度 \(\.$longitude)")
    }

    func perform() async throws -> some IntentResult & ReturnsValue<Bool> & ProvidesDialog {
        let target = TargetCoordinate(
            latitude: latitude,
            longitude: longitude,
            name: name,
            isGCJ02: isGCJ02
        )
        guard target.isValid else {
            return .result(value: false, dialog: "坐标无效，未启动虚拟定位。")
        }
        let dispatched = await IRelocLink.start(target, refresh: refresh)
        let dialog: IntentDialog = dispatched
            ? "已打开 iReloc 启动虚拟定位，请用「等待虚拟定位锁定」确认生效。"
            : "无法打开 iReloc，请确认已安装。"
        return .result(value: dispatched, dialog: dialog)
    }
}

// MARK: - 关闭 iReloc

/// 经 `ireloc://stop` 关闭虚拟定位，恢复真实 GPS。
struct StopIRelocIntent: AppIntent {
    static var title: LocalizedStringResource = "关闭虚拟定位"
    static var description: IntentDescription = IntentDescription(
        "打开 iReloc 并关闭虚拟定位，恢复真实 GPS。"
    )
    static var openAppWhenRun: Bool = true

    @Parameter(title: "显示恢复刷新浮窗", default: false)
    var refresh: Bool

    static var parameterSummary: some ParameterSummary {
        Summary("关闭虚拟定位")
    }

    func perform() async throws -> some IntentResult & ReturnsValue<Bool> & ProvidesDialog {
        let dispatched = await IRelocLink.stop(refresh: refresh)
        let dialog: IntentDialog = dispatched
            ? "已打开 iReloc 关闭虚拟定位。"
            : "无法打开 iReloc，请确认已安装。"
        return .result(value: dispatched, dialog: dialog)
    }
}

// MARK: - Siri / 快捷指令短语

struct IRelocHelperShortcuts: AppShortcutsProvider {
    static var appShortcuts: [AppShortcut] {
        // OpenIRelocIntent 有必填坐标参数，不注册 Siri 短语，
        // 在快捷指令编辑器里添加动作并填坐标即可。
        AppShortcut(
            intent: WaitForLockIntent(),
            phrases: [
                "用 \(.applicationName) 等待虚拟定位锁定",
                "让 \(.applicationName) 检查定位锁定",
            ],
            shortTitle: "等待锁定",
            systemImageName: "location.fill"
        )
        AppShortcut(
            intent: StopIRelocIntent(),
            phrases: [
                "用 \(.applicationName) 关闭虚拟定位",
                "让 \(.applicationName) 恢复真实定位",
            ],
            shortTitle: "关闭虚拟定位",
            systemImageName: "location.slash.fill"
        )
    }
}
