import Foundation
import UIKit

/// 与 iReloc 的联动层：只负责构造 `ireloc://` URL 并打开。
///
/// 格式依据 iReloc v1.1.0 源码核实（见 research-ireloc-intents.md §2）：
/// - `ireloc://start?lat=&lon=&alt=&name=&gcj02=0|1&refresh=0|1`
/// - `ireloc://favorite?name=&refresh=0|1`
/// - `ireloc://route?name=&speed=&refresh=0|1`
/// - `ireloc://stop?refresh=0|1`
/// - `ireloc://refresh`
///
/// 注意 refresh 的缺省语义不对称：start/favorite/route 缺省拉起
/// 「一键刷新定位服务」浮窗，stop 缺省不拉、只有显式 `refresh=1` 才拉。
/// 本层始终显式写出 refresh，调用方传什么就是什么，不依赖缺省值。
///
/// 打开 URL 会把 iReloc 拉到前台，且无回调、无状态返回；
/// 是否真正锁定由 LocationMonitor 自查 CoreLocation 判定。
enum IRelocLink {

    // MARK: - URL 构造

    /// 指定坐标启动模拟。坐标非法（越界/NaN）返回 nil。
    /// - Parameter refresh: 是否让 iReloc 拉起刷新浮窗，缺省不拉（联动流程里避免打断）。
    static func startURL(_ target: TargetCoordinate, refresh: Bool = false) -> URL? {
        guard target.isValid else { return nil }

        var items: [URLQueryItem] = [
            URLQueryItem(name: "lat", value: format(target.latitude)),
            URLQueryItem(name: "lon", value: format(target.longitude)),
        ]
        if let altitude = target.altitude, altitude.isFinite {
            // 与 iReloc 指定坐标 Intent 的海拔范围一致：-500...50000 米。
            let clamped = min(max(altitude, -500), 50_000)
            items.append(URLQueryItem(name: "alt", value: format(clamped)))
        }
        if let name = trimmed(target.name) {
            items.append(URLQueryItem(name: "name", value: name))
        }
        items.append(URLQueryItem(name: "gcj02", value: target.isGCJ02 ? "1" : "0"))
        items.append(URLQueryItem(name: "refresh", value: refresh ? "1" : "0"))
        return makeURL(host: "start", items: items)
    }

    /// 停止模拟。refresh 缺省 false：不拉恢复刷新浮窗；
    /// 传 true 才显式写 `refresh=1` 拉起浮窗。
    static func stopURL(refresh: Bool = false) -> URL? {
        makeURL(host: "stop", items: [
            URLQueryItem(name: "refresh", value: refresh ? "1" : "0"),
        ])
    }

    /// 按名称启动收藏地点（iReloc 先精确、后包含匹配）。名称为空返回 nil。
    static func favoriteURL(name: String, refresh: Bool = false) -> URL? {
        guard let name = trimmed(name) else { return nil }
        return makeURL(host: "favorite", items: [
            URLQueryItem(name: "name", value: name),
            URLQueryItem(name: "refresh", value: refresh ? "1" : "0"),
        ])
    }

    /// 按名称启动收藏路线。名称为空或速度非有限数返回 nil；
    /// 速度按 iReloc 的钳制范围 0.3...35 m/s 处理，不传则用路线自身速度。
    static func routeURL(name: String, speed: Double? = nil, refresh: Bool = false) -> URL? {
        guard let name = trimmed(name) else { return nil }
        var items: [URLQueryItem] = [URLQueryItem(name: "name", value: name)]
        if let speed {
            guard speed.isFinite else { return nil }
            let clamped = min(max(speed, 0.3), 35)
            items.append(URLQueryItem(name: "speed", value: format(clamped)))
        }
        items.append(URLQueryItem(name: "refresh", value: refresh ? "1" : "0"))
        return makeURL(host: "route", items: items)
    }

    /// 拉起 iReloc 的定位刷新浮窗（模拟中刷新模拟坐标，未模拟时恢复真实定位）。
    static func refreshURL() -> URL? {
        makeURL(host: "refresh", items: [])
    }

    // MARK: - 打开

    /// iReloc 是否已安装（依赖 Info.plist 的 LSApplicationQueriesSchemes 含 `ireloc`）。
    @MainActor
    static func canOpen() -> Bool {
        guard let url = URL(string: "ireloc://refresh") else { return false }
        return UIApplication.shared.canOpenURL(url)
    }

    /// 启动指定坐标模拟。同步外观：返回 URL 是否构造成功并已发出打开请求，
    /// 不代表 iReloc 已启动成功、更不代表系统已采纳坐标（无回调可查）。
    @MainActor
    @discardableResult
    static func start(_ target: TargetCoordinate, refresh: Bool = false) -> Bool {
        open(startURL(target, refresh: refresh))
    }

    /// 停止模拟。无参调用不拉刷新浮窗。
    @MainActor
    @discardableResult
    static func stop(refresh: Bool = false) -> Bool {
        open(stopURL(refresh: refresh))
    }

    /// 按名称启动收藏地点。
    @MainActor
    @discardableResult
    static func startFavorite(name: String, refresh: Bool = false) -> Bool {
        open(favoriteURL(name: name, refresh: refresh))
    }

    /// 按名称启动收藏路线。
    @MainActor
    @discardableResult
    static func startRoute(name: String, speed: Double? = nil, refresh: Bool = false) -> Bool {
        open(routeURL(name: name, speed: speed, refresh: refresh))
    }

    @MainActor
    private static func open(_ url: URL?) -> Bool {
        guard let url else { return false }
        UIApplication.shared.open(url, options: [:], completionHandler: nil)
        return true
    }

    // MARK: - 内部工具

    private static func makeURL(host: String, items: [URLQueryItem]) -> URL? {
        var components = URLComponents()
        components.scheme = "ireloc"
        components.host = host
        // URLQueryItem 负责百分号编码（含中文名称、空格、& 等），不要手工拼字符串。
        components.queryItems = items.isEmpty ? nil : items
        return components.url
    }

    private static func trimmed(_ name: String?) -> String? {
        guard let name else { return nil }
        let value = name.trimmingCharacters(in: .whitespacesAndNewlines)
        return value.isEmpty ? nil : value
    }

    /// 固定小数位输出，避免科学计数法与本地化小数点；7 位小数约 1 厘米精度。
    private static func format(_ value: Double) -> String {
        String(format: "%.7f", value)
    }
}
