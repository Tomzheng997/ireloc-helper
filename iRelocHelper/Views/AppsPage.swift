import SwiftUI
import UIKit

/// 「应用」页：选择指定应用，设置启动时清理定位缓存与锁定缓存。
/// 字号放大、按钮做大，方便视力障碍用户操作；每步先确认防误触。
struct AppsPage: View {
    @ObservedObject var manager: AppLaunchGuard
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.scenePhase) private var scenePhase

    @State private var manualBundleID = ""
    @State private var manualName = ""
    @State private var searchText = ""
    /// 扫描列表默认收起：几百个应用全展开时，下面的日志要划很久才够得到。
    @State private var scannedExpanded = false
    @State private var confirmAction: ConfirmAction?

    private enum ConfirmAction: Identifiable {
        case clearAndLaunch(GuardedApp)
        case lock(GuardedApp)
        case unlock(GuardedApp)
        case restore(GuardedApp)

        var id: String {
            switch self {
            case .clearAndLaunch(let app): return "clear-\(app.bundleID)"
            case .lock(let app): return "lock-\(app.bundleID)"
            case .unlock(let app): return "unlock-\(app.bundleID)"
            case .restore(let app): return "restore-\(app.bundleID)"
            }
        }

        var app: GuardedApp {
            switch self {
            case .clearAndLaunch(let app), .lock(let app),
                 .unlock(let app), .restore(let app):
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
            introCard
            if manager.isBusy {
                HStack(spacing: 14) {
                    ProgressView()
                    Text(manager.busyLabel)
                        .font(.title3)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(20)
                .background(cardBackground)
                .clipShape(RoundedRectangle(cornerRadius: 28, style: .continuous))
            }
            if let message = manager.statusMessage {
                Text(message)
                    .font(.title3)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(20)
                    .background(cardBackground)
                    .clipShape(RoundedRectangle(cornerRadius: 28, style: .continuous))
                    .accessibilityLabel("结果：\(message)")
            }
            if let pendingID = manager.pendingAutoLockBundleID {
                pendingBanner(bundleID: pendingID)
            }
            guardedSection
            if !manager.previewLines.isEmpty {
                previewSection
            }
            addSection
            logSection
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
        .onAppear { manager.checkPendingAutoLock() }
        .onChange(of: scenePhase) { phase in
            if phase == .active { manager.checkPendingAutoLock() }
        }
    }

    /// 待自动锁定横幅：后台自动锁进行中时显示；没给「始终」定位
    /// 权限时如实提示后台锁不了、切回才会锁，并给设置入口。
    private func pendingBanner(bundleID: String) -> some View {
        let name = manager.guarded.first { $0.bundleID == bundleID }?.displayName
            ?? bundleID
        return VStack(alignment: .leading, spacing: 12) {
            Text("正在等 \(name) 获取最新定位")
                .font(.system(size: 22, weight: .bold))
                .foregroundColor(primary)
            if manager.canLockInBackground {
                Text("它写好最新定位缓存后，本 App 会在后台自动锁定，你不用切回来、不用重启。")
                    .font(.title3)
            } else {
                Text("本 App 的定位权限还不是「始终」，后台会被系统挂起，暂时只能等你切回本 App 时自动锁定。去设置里把定位改成「始终」，以后就不用切回了。")
                    .font(.title3)
                smallButton(title: "去设置改定位权限", icon: "gearshape.fill") {
                    if let url = URL(string: UIApplication.openSettingsURLString) {
                        UIApplication.shared.open(url)
                    }
                }
            }
            HStack(spacing: 12) {
                smallButton(title: "现在就锁定", icon: "lock.fill") {
                    manager.checkPendingAutoLock(force: true)
                }
                smallButton(title: "取消自动锁定", icon: "xmark.circle") {
                    manager.cancelPendingAutoLock()
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(20)
        .background(cardBackground)
        .clipShape(RoundedRectangle(cornerRadius: 28, style: .continuous))
    }

    // MARK: 说明

    private var introCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("指定应用定位缓存")
                .font(.system(size: 26, weight: .bold))
                .foregroundColor(primary)
            Text("选好应用后，点「清理并启动」会先备份并清除它的定位缓存，再打开它，迫使它重新获取最新定位。它写好缓存后，本 App 在后台自动锁定这份最新缓存，你不用切回来、不用重启；以后每次启动都会放回这份锁定缓存。后台自动锁定需要把本 App 的定位权限选成「始终」。")
                .font(.title3)
            Text("清理前请先把目标应用从后台划掉。iOS 不允许后台拦截别的应用启动，所以启动入口用这里的按钮，或快捷指令里的「清理指定应用定位缓存」动作。")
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
                Text("还没有选应用。在下方常用应用里点一个，或扫描已装应用后添加。")
                    .font(.title3)
                    .foregroundColor(secondaryText)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(20)
                    .background(cardBackground)
                    .clipShape(RoundedRectangle(cornerRadius: 28, style: .continuous))
            }
            ForEach(manager.guarded) { app in
                guardedCard(app)
            }
        }
    }

    private func guardedCard(_ app: GuardedApp) -> some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(alignment: .top) {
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
                Spacer()
                Button(role: .destructive) {
                    manager.remove(app)
                } label: {
                    Image(systemName: "trash")
                        .font(.system(size: 20, weight: .semibold))
                        .frame(width: 48, height: 48)
                }
                .accessibilityLabel("移除 \(app.displayName)")
            }

            toggleRow(title: "启动时清理定位缓存",
                      subtitle: "清理并启动时先清缓存再打开",
                      isOn: binding(app, \.clearOnLaunch))
            toggleRow(title: "锁定定位缓存",
                      subtitle: app.lockedAt == nil
                          ? "尚未锁定，先重新获取定位再锁定"
                          : "清理后放回锁定快照",
                      isOn: binding(app, \.lockEnabled))
            toggleRow(title: "获取最新定位后自动锁定",
                      subtitle: "后台自动锁，不用切回本 App",
                      isOn: binding(app, \.autoLockAfterClear))
            toggleRow(title: "连内容含定位的文件一起清",
                      subtitle: "数据库/偏好里存的经纬度城市；登录态文件已排除",
                      isOn: binding(app, \.cleanContentMatched))
            toggleRow(title: "禁止应用改写缓存",
                      subtitle: "只读锁定；登录态/Cookie 不会被锁，仍建议先解锁",
                      isOn: binding(app, \.freezeWrites))

            bigButton(title: "清理并启动", icon: "play.circle.fill",
                      prominent: true) {
                confirmAction = .clearAndLaunch(app)
            }
            HStack(spacing: 12) {
                smallButton(title: "预览将清文件", icon: "list.bullet") {
                    manager.preview(app)
                }
                smallButton(title: "锁定当前缓存", icon: "lock.fill") {
                    confirmAction = .lock(app)
                }
            }
            HStack(spacing: 12) {
                smallButton(title: "解锁", icon: "lock.open.fill") {
                    confirmAction = .unlock(app)
                }
                if app.lastBackupPath != nil {
                    smallButton(title: "还原备份", icon: "arrow.uturn.backward") {
                        confirmAction = .restore(app)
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
        if let date = app.lastClearedAt {
            parts.append("上次清理 \(timeString(date))")
        }
        if let date = app.lockedAt {
            parts.append("已锁定 \(timeString(date))")
        }
        return parts.isEmpty ? "尚未清理或锁定" : parts.joined(separator: " · ")
    }

    private func binding(_ app: GuardedApp,
                         _ keyPath: WritableKeyPath<GuardedApp, Bool>) -> Binding<Bool> {
        Binding(
            get: {
                manager.guarded.first { $0.bundleID == app.bundleID }?[keyPath: keyPath]
                    ?? app[keyPath: keyPath]
            },
            set: { newValue in
                var updated = manager.guarded.first { $0.bundleID == app.bundleID } ?? app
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

    // MARK: 预览列表

    private var previewSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("将清理的文件（\(manager.previewLines.count) 个）")
                .font(.system(size: 22, weight: .bold))
            ForEach(Array(manager.previewLines.prefix(50).enumerated()),
                    id: \.offset) { _, line in
                Text(line)
                    .font(.body.monospaced())
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            if manager.previewLines.count > 50 {
                Text("还有 \(manager.previewLines.count - 50) 个未显示。")
                    .font(.body)
                    .foregroundColor(secondaryText)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(20)
        .background(cardBackground)
        .clipShape(RoundedRectangle(cornerRadius: 28, style: .continuous))
    }

    // MARK: 添加应用

    private var addSection: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("添加指定应用")
                .font(.system(size: 24, weight: .bold))

            VStack(alignment: .leading, spacing: 12) {
                Text("常用应用")
                    .font(.system(size: 21, weight: .semibold))
                    .foregroundColor(primary)
                ForEach(KnownApps.presets, id: \.bundleID) { preset in
                    if !manager.guarded.contains(where: { $0.bundleID == preset.bundleID }) {
                        addRow(name: preset.name, bundleID: preset.bundleID)
                    }
                }
            }
            .padding(20)
            .background(cardBackground)
            .clipShape(RoundedRectangle(cornerRadius: 28, style: .continuous))

            VStack(alignment: .leading, spacing: 14) {
                Text("扫描已装应用")
                    .font(.system(size: 21, weight: .semibold))
                    .foregroundColor(primary)
                Text("首次扫描可能要几分钟。扫描结果会缓存，以后打开页面直接可选。")
                    .font(.body)
                    .foregroundColor(secondaryText)
                bigButton(title: "扫描已装应用", icon: "magnifyingglass",
                          prominent: false) {
                    manager.scanApps()
                }
                if !manager.scannedApps.isEmpty {
                    Button {
                        scannedExpanded.toggle()
                    } label: {
                        HStack(spacing: 10) {
                            Image(systemName: scannedExpanded
                                ? "chevron.down" : "chevron.right")
                            Text(scannedExpanded
                                ? "收起应用列表（\(manager.scannedApps.count) 个）"
                                : "展开应用列表（\(manager.scannedApps.count) 个）")
                                .font(.system(size: 21, weight: .semibold))
                            Spacer()
                        }
                        .frame(maxWidth: .infinity, minHeight: 56)
                        .foregroundColor(primary)
                    }
                    .accessibilityLabel(scannedExpanded ? "收起应用列表" : "展开应用列表")
                }
                if scannedExpanded && !manager.scannedApps.isEmpty {
                    TextField("搜索应用名或 bundle ID", text: $searchText)
                        .font(.title3)
                        .frame(minHeight: 56)
                        .padding(.horizontal, 16)
                        .background(fieldBackground)
                        .clipShape(RoundedRectangle(cornerRadius: 16,
                                                     style: .continuous))
                        .autocorrectionDisabled(true)
                        .textInputAutocapitalization(.never)
                    ForEach(filteredScannedApps.prefix(80)) { app in
                        if !manager.guarded.contains(where: { $0.bundleID == app.bundleID }) {
                            addRow(name: app.displayName, bundleID: app.bundleID)
                        }
                    }
                }
            }
            .padding(20)
            .background(cardBackground)
            .clipShape(RoundedRectangle(cornerRadius: 28, style: .continuous))

            VStack(alignment: .leading, spacing: 14) {
                Text("手动添加")
                    .font(.system(size: 21, weight: .semibold))
                    .foregroundColor(primary)
                TextField("应用名称（可不填）", text: $manualName)
                    .font(.title3)
                    .frame(minHeight: 56)
                    .padding(.horizontal, 16)
                    .background(fieldBackground)
                    .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
                TextField("bundle ID，例如 com.meituan.imeituan", text: $manualBundleID)
                    .font(.title3.monospaced())
                    .frame(minHeight: 56)
                    .padding(.horizontal, 16)
                    .background(fieldBackground)
                    .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
                    .autocorrectionDisabled(true)
                    .textInputAutocapitalization(.never)
                bigButton(title: "添加这个应用", icon: "plus.circle.fill",
                          prominent: false) {
                    manager.add(bundleID: manualBundleID, displayName: manualName)
                    manualBundleID = ""
                    manualName = ""
                }
            }
            .padding(20)
            .background(cardBackground)
            .clipShape(RoundedRectangle(cornerRadius: 28, style: .continuous))
        }
    }

    private var filteredScannedApps: [TargetApp] {
        let query = searchText.trimmingCharacters(in: .whitespaces).lowercased()
        guard !query.isEmpty else { return manager.scannedApps }
        return manager.scannedApps.filter {
            $0.displayName.lowercased().contains(query)
                || $0.bundleID.lowercased().contains(query)
        }
    }

    private func addRow(name: String, bundleID: String) -> some View {
        HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 2) {
                Text(name).font(.system(size: 21, weight: .semibold))
                if name != bundleID {
                    Text(bundleID).font(.body).foregroundColor(secondaryText)
                }
            }
            Spacer()
            Button {
                manager.add(bundleID: bundleID, displayName: name)
            } label: {
                Image(systemName: "plus.circle.fill")
                    .font(.system(size: 30))
                    .foregroundColor(primary)
                    .frame(width: 52, height: 52)
            }
            .accessibilityLabel("添加 \(name)")
        }
        .frame(minHeight: 60)
    }


    // MARK: 日志与自检

    private var logSection: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("日志与自检")
                .font(.system(size: 24, weight: .bold))
            Text("每一步成没成、卡在哪都记在这里。没生效时先点一键自检，再把日志复制发给助手看。")
                .font(.body)
                .foregroundColor(secondaryText)
            bigButton(title: "一键自检", icon: "stethoscope", prominent: true) {
                manager.runSelfCheck()
            }
            HStack(spacing: 12) {
                smallButton(title: "复制日志", icon: "doc.on.doc") {
                    UIPasteboard.general.string = manager.logsText
                }
                smallButton(title: "清空日志", icon: "trash") {
                    manager.clearLogs()
                }
            }
            if manager.logs.isEmpty {
                Text("暂无日志。点一键自检，或做一次预览/清理，这里就会有记录。")
                    .font(.body)
                    .foregroundColor(secondaryText)
            } else {
                ForEach(manager.logs.suffix(80)) { entry in
                    Text(entry.line)
                        .font(.system(size: 15, design: .monospaced))
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .textSelection(.enabled)
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(20)
        .background(cardBackground)
        .clipShape(RoundedRectangle(cornerRadius: 28, style: .continuous))
    }

    // MARK: 确认弹窗

    private var confirmTitle: String {
        guard let action = confirmAction else { return "" }
        switch action {
        case .clearAndLaunch(let app): return "清理并启动 \(app.displayName)？"
        case .lock(let app): return "锁定 \(app.displayName) 当前缓存？"
        case .unlock(let app): return "解锁 \(app.displayName)？"
        case .restore(let app): return "还原 \(app.displayName) 的备份？"
        }
    }

    private var confirmMessage: String {
        guard let action = confirmAction else { return "" }
        switch action {
        case .clearAndLaunch(let app):
            return "清理会先备份再删除 \(app.displayName) 的定位缓存文件，然后打开它重新获取最新定位，写好缓存后本 App 在后台自动锁定，不用切回来。登录态、Cookie、会话文件不会被删也不会被锁。若它正开着，先划掉它再清理效果最好。"
        case .lock(let app):
            return "确认 \(app.displayName) 已重新获取到想要的定位后，现在会把它的定位缓存快照锁定存档，不用重启。"
        case .unlock(let app):
            return "会解除 \(app.displayName) 容器内所有文件的只读/不可变锁定（含登录态文件）并删除锁定快照。掉登录、提示无法连接网络时，先点这个。"
        case .restore(let app):
            return "会把 \(app.displayName) 的定位缓存还原到上次清理前。"
        }
    }

    private var confirmButtonTitle: String {
        guard let action = confirmAction else { return "确认" }
        switch action {
        case .clearAndLaunch: return "清理并启动"
        case .lock: return "锁定缓存"
        case .unlock: return "解锁"
        case .restore: return "还原备份"
        }
    }

    private func perform(_ action: ConfirmAction) {
        switch action {
        case .clearAndLaunch(let app): manager.clearAndLaunch(app)
        case .lock(let app): manager.lockSnapshot(app)
        case .unlock(let app): manager.unlock(app)
        case .restore(let app): manager.restoreBackup(app)
        }
    }

    private func timeString(_ date: Date) -> String {
        let formatter = DateFormatter()
        formatter.dateFormat = "MM-dd HH:mm"
        return formatter.string(from: date)
    }
}
