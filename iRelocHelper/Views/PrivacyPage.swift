import SwiftUI
import UIKit

/// 「隐私」页：对已选应用做强隐私重置，让它尽量像刚装上一样
/// 重新开始。字号放大、按钮做大，方便视力障碍用户操作；
/// 强清前二次确认，明确会掉登录。
///
/// 如实标注上限（不宣称等于新手机、不做假开关）：
/// - 能清：目标 App 容器内的缓存、偏好、应用支持文件、
///   WebKit/HTTPStorages（Cookie/会话）、tmp，可选 Documents。
///   先全部备份再删，可还原。
/// - 清除全部数据：容器内全部普通文件全清（只留容器元数据
///   和空目录），接近刚安装；但系统权限（TCC）、钥匙串、
///   IDFV、DeviceCheck 不在容器里，清不掉，与安卓清除存储
///   不完全一致，权限弹窗可能不会重新出现。
/// - 清不掉：IDFV（需删同厂商全部 App 才会换）、钥匙串、
///   DeviceCheck / App Attest、机型与系统版本，以及账号、
///   IP、Wi-Fi 等旁证。这些只能靠清单里的人工步骤配合。
struct PrivacyPage: View {
    @ObservedObject var manager: AppLaunchGuard
    @Environment(\.colorScheme) private var colorScheme

    @State private var confirmAction: ConfirmAction?

    private enum ConfirmAction: Identifiable {
        case reset(GuardedApp)
        case restore(GuardedApp)
        case clearAll(GuardedApp)
        case restoreClearAll(GuardedApp)

        var id: String {
            switch self {
            case .reset(let app): return "privacy-reset-\(app.bundleID)"
            case .restore(let app): return "privacy-restore-\(app.bundleID)"
            case .clearAll(let app): return "clear-all-\(app.bundleID)"
            case .restoreClearAll(let app):
                return "clear-all-restore-\(app.bundleID)"
            }
        }

        var app: GuardedApp {
            switch self {
            case .reset(let app), .restore(let app),
                 .clearAll(let app), .restoreClearAll(let app):
                return app
            }
        }
    }

    private var primary: Color {
        colorScheme == .dark
            ? Color(red: 0.72, green: 0.78, blue: 1.0)
            : Color(red: 0.27, green: 0.35, blue: 0.85)
    }
    private var cardBackground: Color { Color(.secondarySystemBackground) }
    private var fieldBackground: Color { Color(.tertiarySystemBackground) }
    private var secondaryText: Color { Color(.secondaryLabel) }

    var body: some View {
        VStack(spacing: 20) {
            explainCard
            if manager.isBusy {
                HStack(spacing: 14) {
                    ProgressView()
                    Text(manager.busyLabel).font(.title3)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(20)
                .background(cardBackground)
                .clipShape(RoundedRectangle(cornerRadius: 28,
                                            style: .continuous))
            }
            if let message = manager.statusMessage {
                Text(message)
                    .font(.title3)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(20)
                    .background(cardBackground)
                    .clipShape(RoundedRectangle(cornerRadius: 28,
                                                style: .continuous))
                    .accessibilityLabel("结果：\(message)")
            }
            guardedSection
            if !manager.privacyPreviewLines.isEmpty {
                previewSection(title: "隐私重置预览",
                               lines: manager.privacyPreviewLines)
            }
            if !manager.clearAllPreviewLines.isEmpty {
                previewSection(title: "清除全部数据预览",
                               lines: manager.clearAllPreviewLines)
            }
            checklistCard
        }
        .confirmationDialog(
            confirmTitle,
            isPresented: Binding(
                get: { confirmAction != nil },
                set: { if !$0 { confirmAction = nil } }
            ),
            titleVisibility: .visible
        ) {
            Button(confirmButtonTitle, role: .destructive) {
                if let action = confirmAction { perform(action) }
                confirmAction = nil
            }
            Button("取消", role: .cancel) { confirmAction = nil }
        } message: {
            Text(confirmMessage)
        }
    }

    // MARK: 说明卡（能清什么 / 清不掉什么）

    private var explainCard: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("隐私模式")
                .font(.system(size: 26, weight: .bold))
                .foregroundColor(primary)
            Text("对选中的应用做强重置：清掉它的缓存、偏好设置、应用支持文件、WebKit 与 HTTPStorages（Cookie/会话）和 tmp，让它尽量像刚装上一样重新开始。会退出登录、清 Cookie。先全部备份再删，备份不够空间或任一文件备份失败就一个都不删，之后可还原。")
                .font(.title3)
            Text("重置前请先把目标应用从后台划掉，否则它退出时可能把内存里的旧数据写回。")
                .font(.title3)
                .foregroundColor(secondaryText)
            Text("另外还有更强的一档「清除全部数据」：像安卓清除存储那样，把容器内全部文件清掉（文档、下载、数据库、设置全清），恢复到接近刚安装。同样先全部备份再删，可还原。")
                .font(.title3)
            Divider()
            Text("清不掉的（如实说明）")
                .font(.system(size: 21, weight: .bold))
            Text("这不等于换了一台新手机。IDFV 清不掉，要删掉同一厂商的全部应用再重装才会换；钥匙串、DeviceCheck / App Attest、机型和系统版本是系统层标识，文件层面改不了；登录账号、IP、Wi-Fi 等旁证也不在这里管。认真做设备指纹的应用仍可能认出是同一台设备。清除全部数据也一样：定位/相册等系统权限（TCC）不在容器里，清完权限还在，权限弹窗可能不会重新出现，这一点和安卓不一样。")
                .font(.title3)
                .foregroundColor(secondaryText)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(20)
        .background(cardBackground)
        .clipShape(RoundedRectangle(cornerRadius: 28, style: .continuous))
    }

    // MARK: 已选应用

    private var guardedSection: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("已选应用")
                .font(.system(size: 24, weight: .bold))
            if manager.guarded.isEmpty {
                Text("还没有选应用。先去底部「应用」页添加指定应用，再回这里打开它的隐私模式。")
                    .font(.title3)
                    .foregroundColor(secondaryText)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(20)
                    .background(cardBackground)
                    .clipShape(RoundedRectangle(cornerRadius: 28,
                                                style: .continuous))
            }
            ForEach(manager.guarded) { app in
                guardedCard(app)
            }
        }
    }

    private func guardedCard(_ app: GuardedApp) -> some View {
        VStack(alignment: .leading, spacing: 14) {
            VStack(alignment: .leading, spacing: 2) {
                Text(app.displayName)
                    .font(.system(size: 26, weight: .bold))
                Text(app.bundleID)
                    .font(.body)
                    .foregroundColor(secondaryText)
                Text(statusLine(app))
                    .font(.body)
                    .foregroundColor(secondaryText)
            }

            toggleRow(title: "隐私模式",
                      subtitle: "打开后才能强重置；与普通定位清理分开",
                      isOn: binding(app, \.privacyModeEnabled))
            toggleRow(title: "连 Documents 一起清",
                      subtitle: "会删本地文档和下载文件，默认关，慎开",
                      isOn: binding(app, \.privacyIncludeDocuments))

            if !app.privacyModeEnabled {
                Text("隐私模式开关没打开，强重置按钮暂时不能用，避免误触。")
                    .font(.body)
                    .foregroundColor(secondaryText)
            }

            bigButton(title: "隐私重置并启动", icon: "hand.raised.fill",
                      prominent: true) {
                confirmAction = .reset(app)
            }
            .disabled(!app.privacyModeEnabled)

            HStack(spacing: 12) {
                smallButton(title: "预览将清内容", icon: "list.bullet") {
                    manager.previewPrivacyReset(app)
                }
                if app.privacyLastBackupPath != nil {
                    smallButton(title: "还原隐私备份",
                                icon: "arrow.uturn.backward") {
                        confirmAction = .restore(app)
                    }
                }
            }

            Divider()
            Text("清除全部数据（更强一档）")
                .font(.system(size: 21, weight: .bold))
                .foregroundColor(.red)
            Text("容器内全部文件全清，恢复到接近刚安装。系统权限、钥匙串、IDFV 清不掉，权限弹窗可能不会重新出现。")
                .font(.body)
                .foregroundColor(secondaryText)
            destructiveButton(title: "清除全部数据并启动",
                              icon: "trash.fill") {
                confirmAction = .clearAll(app)
            }
            HStack(spacing: 12) {
                smallButton(title: "预览全部数据", icon: "list.bullet") {
                    manager.previewClearAllData(app)
                }
                if app.clearAllLastBackupPath != nil {
                    smallButton(title: "还原全部数据备份",
                                icon: "arrow.uturn.backward") {
                        confirmAction = .restoreClearAll(app)
                    }
                }
            }
        }
        .padding(20)
        .background(cardBackground)
        .clipShape(RoundedRectangle(cornerRadius: 28, style: .continuous))
    }

    private func statusLine(_ app: GuardedApp) -> String {
        var parts: [String] = []
        if let date = app.privacyLastResetAt {
            parts.append("上次隐私重置 \(timeString(date))")
        }
        if app.privacyLastBackupPath != nil {
            parts.append("有隐私备份可还原")
        }
        if let date = app.clearAllLastResetAt {
            parts.append("上次清除全部数据 \(timeString(date))")
        }
        if app.clearAllLastBackupPath != nil {
            parts.append("有全部数据备份可还原")
        }
        if app.lockedAt != nil {
            parts.append("有定位锁定快照，重置前会先解锁并删除")
        }
        return parts.isEmpty ? "尚未做过隐私重置" : parts.joined(separator: " · ")
    }

    private func binding(_ app: GuardedApp,
                         _ keyPath: WritableKeyPath<GuardedApp, Bool>)
        -> Binding<Bool> {
        Binding(
            get: {
                manager.guarded.first { $0.bundleID == app.bundleID }?[keyPath: keyPath]
                    ?? app[keyPath: keyPath]
            },
            set: { newValue in
                var updated = manager.guarded
                    .first { $0.bundleID == app.bundleID } ?? app
                updated[keyPath: keyPath] = newValue
                manager.update(updated)
            }
        )
    }

    private func toggleRow(title: String, subtitle: String,
                           isOn: Binding<Bool>) -> some View {
        HStack(spacing: 14) {
            VStack(alignment: .leading, spacing: 2) {
                Text(title).font(.system(size: 21, weight: .semibold))
                Text(subtitle).font(.body).foregroundColor(secondaryText)
            }
            Spacer()
            Toggle("", isOn: isOn)
                .labelsHidden()
                .tint(primary)
                .accessibilityLabel(title)
        }
        .frame(minHeight: 56)
    }

    private func bigButton(title: String, icon: String, prominent: Bool,
                           action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 10) {
                Image(systemName: icon)
                Text(title).font(.system(size: 23, weight: .bold))
            }
            .frame(maxWidth: .infinity, minHeight: 64)
            .foregroundColor(prominent ? .white : primary)
            .background(prominent ? primary : fieldBackground)
            .clipShape(RoundedRectangle(cornerRadius: 18, style: .continuous))
        }
        .disabled(manager.isBusy)
    }

    private func destructiveButton(title: String, icon: String,
                                   action: @escaping () -> Void) -> some View {
        Button(role: .destructive, action: action) {
            HStack(spacing: 10) {
                Image(systemName: icon)
                Text(title).font(.system(size: 23, weight: .bold))
            }
            .frame(maxWidth: .infinity, minHeight: 64)
            .foregroundColor(.white)
            .background(Color.red)
            .clipShape(RoundedRectangle(cornerRadius: 18, style: .continuous))
        }
        .disabled(manager.isBusy)
        .accessibilityLabel(title)
    }

    private func smallButton(title: String, icon: String,
                             action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 8) {
                Image(systemName: icon)
                Text(title).font(.system(size: 19, weight: .semibold))
            }
            .frame(maxWidth: .infinity, minHeight: 56)
            .foregroundColor(primary)
            .background(fieldBackground)
            .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
        }
        .disabled(manager.isBusy)
    }

    // MARK: 预览

    private func previewSection(title: String,
                                lines: [String]) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(title)
                .font(.system(size: 22, weight: .bold))
            ForEach(Array(lines.enumerated()),
                    id: \.offset) { _, line in
                Text(line)
                    .font(.title3)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(20)
        .background(cardBackground)
        .clipShape(RoundedRectangle(cornerRadius: 28, style: .continuous))
    }

    // MARK: 隐私清单（人工步骤，按钮只跳真实入口）

    private var checklistCard: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("隐私清单（要手动配合）")
                .font(.system(size: 24, weight: .bold))
            Text("下面这些本 App 代替不了，按钮只打开系统设置，开关要你自己拨，不做假开关：")
                .font(.title3)
                .foregroundColor(secondaryText)
            checklistItem(
                icon: "hand.raised.slash",
                text: "拒绝跟踪：设置 → 隐私与安全性 → 跟踪，关掉允许应用请求跟踪；目标应用弹窗时选「要求 App 不跟踪」。")
            checklistItem(
                icon: "location.slash",
                text: "定位：设置 → 隐私与安全性 → 定位服务 → 目标应用，选「永不」或关掉「精确位置」。")
            checklistItem(
                icon: "person.crop.circle.badge.xmark",
                text: "通讯录/相册：设置 → 隐私与安全性 → 通讯录、照片，不给目标应用权限，或只给选中的照片。")
            checklistItem(
                icon: "network",
                text: "换 IP：重置前后切换网络或开代理/VPN，避免同一 IP 把新旧环境串起来。")
            checklistItem(
                icon: "envelope",
                text: "隐藏邮箱 + 新账号：注册时用 iCloud「隐藏我的邮箱」，不要用旧账号登录，否则清得再干净也会被账号认出。")
            checklistItem(
                icon: "square.grid.2x2",
                text: "换 IDFV：删掉同一厂商的全部应用再重装，IDFV 才会变；只清单个应用不变。")
            bigButton(title: "打开系统设置", icon: "gearshape.fill",
                      prominent: false) {
                if let url = URL(string: UIApplication.openSettingsURLString) {
                    UIApplication.shared.open(url)
                }
            }
            Text("这个按钮打开的是本 App 的系统设置页；跟踪、定位等总开关在设置首页的「隐私与安全性」里。")
                .font(.body)
                .foregroundColor(secondaryText)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(20)
        .background(cardBackground)
        .clipShape(RoundedRectangle(cornerRadius: 28, style: .continuous))
    }

    private func checklistItem(icon: String, text: String) -> some View {
        HStack(alignment: .top, spacing: 14) {
            Image(systemName: icon)
                .font(.system(size: 20, weight: .semibold))
                .foregroundColor(primary)
                .frame(width: 44, height: 44)
                .background(fieldBackground)
                .clipShape(Circle())
            Text(text)
                .font(.title3)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .frame(minHeight: 56)
    }

    // MARK: 确认弹窗

    private var confirmTitle: String {
        guard let action = confirmAction else { return "" }
        switch action {
        case .reset(let app): return "隐私重置 \(app.displayName)？"
        case .restore(let app): return "还原 \(app.displayName) 的隐私备份？"
        case .clearAll(let app): return "清除 \(app.displayName) 全部数据？"
        case .restoreClearAll(let app):
            return "还原 \(app.displayName) 清除全部数据前的备份？"
        }
    }

    private var confirmMessage: String {
        guard let action = confirmAction else { return "" }
        switch action {
        case .reset(let app):
            var message = "会先全部备份，再强清 \(app.displayName) 的缓存、偏好、应用支持文件、WebKit/HTTPStorages 和 tmp，然后打开它。明确后果：会退出登录、清 Cookie 和会话，打开后要重新登录。"
            if app.privacyIncludeDocuments {
                message += "「连 Documents 一起清」是开的，本地文档和下载也会被删（有备份可还原）。"
            } else {
                message += "Documents 不清，本地文档和下载保留。"
            }
            if app.lockedAt != nil {
                message += "它有定位锁定快照，重置前会先解锁并删除快照，避免旧缓存放回；之后定位锁定要重新做。"
            }
            message += "请先把 \(app.displayName) 从后台划掉。IDFV、钥匙串、DeviceCheck/App Attest、机型清不掉，这不等于换新手机。"
            return message
        case .restore(let app):
            return "会把 \(app.displayName) 隐私重置前备份的文件还原回去，包括当时的登录态和 Cookie，覆盖现在的新环境。请先把 \(app.displayName) 从后台划掉。"
        case .clearAll(let app):
            var message = "会先全部备份，再清除 \(app.displayName) 容器内的全部数据，然后打开它。明确后果：会退出登录，本地文档、下载、数据库、设置全部删除，恢复到接近刚安装的状态（有备份可还原）。"
            if app.lockedAt != nil {
                message += "它有定位锁定快照，清除前会先解锁并删除快照，避免旧缓存放回；之后定位锁定要重新做。"
            }
            message += "请先把 \(app.displayName) 从后台划掉。与安卓的差别：定位/相册等系统权限、钥匙串、IDFV、DeviceCheck 不在容器里，清不掉，权限弹窗可能不会重新出现。"
            return message
        case .restoreClearAll(let app):
            return "会把 \(app.displayName) 清除全部数据前备份的文件还原回去，包括当时的登录态、文档和设置，覆盖现在接近刚安装的状态。请先把 \(app.displayName) 从后台划掉。"
        }
    }

    private var confirmButtonTitle: String {
        guard let action = confirmAction else { return "确认" }
        switch action {
        case .reset: return "强清并启动"
        case .restore: return "还原备份"
        case .clearAll: return "清除全部数据并启动"
        case .restoreClearAll: return "还原全部数据备份"
        }
    }

    private func perform(_ action: ConfirmAction) {
        switch action {
        case .reset(let app): manager.privacyResetAndLaunch(app)
        case .restore(let app): manager.restorePrivacyBackup(app)
        case .clearAll(let app): manager.clearAllDataAndLaunch(app)
        case .restoreClearAll(let app): manager.restoreClearAllBackup(app)
        }
    }

    private func timeString(_ date: Date) -> String {
        let formatter = DateFormatter()
        formatter.dateFormat = "MM-dd HH:mm"
        return formatter.string(from: date)
    }
}
