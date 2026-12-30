import Foundation
import CoreLocation

/// 目标坐标（WGS-84 为内部统一坐标系；GCJ-02 输入在联动层转换/标注）
struct TargetCoordinate: Codable, Equatable {
    var latitude: Double
    var longitude: Double
    var altitude: Double?
    var name: String?
    var isGCJ02: Bool = false

    var clCoordinate: CLLocationCoordinate2D {
        CLLocationCoordinate2D(latitude: latitude, longitude: longitude)
    }
    var isValid: Bool {
        (-90...90).contains(latitude) && (-180...180).contains(longitude)
    }

    /// 归一化为 WGS-84：GCJ-02 输入做逆纠偏，其余原样。
    /// 锁定判定必须用 WGS-84（系统读数坐标系），否则偏差数百米锁不上；
    /// 发给 iReloc 时仍可用原始坐标 + gcj02=1 让它自己纠偏。
    var normalizedToWGS84: TargetCoordinate {
        guard isGCJ02 else { return self }
        let wgs = CoordinateConverter.gcj02ToWgs84(latitude: latitude, longitude: longitude)
        return TargetCoordinate(latitude: wgs.latitude, longitude: wgs.longitude,
                                altitude: altitude, name: name, isGCJ02: false)
    }
}

/// GCJ-02 <-> WGS-84 转换（公开算法，中国境外原样返回）
enum CoordinateConverter {
    private static let a = 6378245.0
    private static let ee = 0.00669342162296594323

    static func gcj02ToWgs84(latitude: Double, longitude: Double)
        -> (latitude: Double, longitude: Double) {
        // 迭代求逆：先猜 WGS，再正算 GCJ，按误差修正，3 次足够厘米级
        var wgsLat = latitude
        var wgsLon = longitude
        for _ in 0..<3 {
            let gcj = wgs84ToGcj02(latitude: wgsLat, longitude: wgsLon)
            wgsLat += latitude - gcj.latitude
            wgsLon += longitude - gcj.longitude
        }
        return (wgsLat, wgsLon)
    }

    static func wgs84ToGcj02(latitude: Double, longitude: Double)
        -> (latitude: Double, longitude: Double) {
        if outOfChina(latitude: latitude, longitude: longitude) {
            return (latitude, longitude)
        }
        var dLat = transformLat(x: longitude - 105.0, y: latitude - 35.0)
        var dLon = transformLon(x: longitude - 105.0, y: latitude - 35.0)
        let radLat = latitude / 180.0 * .pi
        var magic = sin(radLat)
        magic = 1 - ee * magic * magic
        let sqrtMagic = sqrt(magic)
        dLat = (dLat * 180.0) / ((a * (1 - ee)) / (magic * sqrtMagic) * .pi)
        dLon = (dLon * 180.0) / (a / sqrtMagic * cos(radLat) * .pi)
        return (latitude + dLat, longitude + dLon)
    }

    private static func outOfChina(latitude: Double, longitude: Double) -> Bool {
        longitude < 72.004 || longitude > 137.8347
            || latitude < 0.8293 || latitude > 55.8271
    }

    private static func transformLat(x: Double, y: Double) -> Double {
        var ret = -100.0 + 2.0 * x + 3.0 * y + 0.2 * y * y
            + 0.1 * x * y + 0.2 * sqrt(abs(x))
        ret += (20.0 * sin(6.0 * x * .pi) + 20.0 * sin(2.0 * x * .pi)) * 2.0 / 3.0
        ret += (20.0 * sin(y * .pi) + 40.0 * sin(y / 3.0 * .pi)) * 2.0 / 3.0
        ret += (160.0 * sin(y / 12.0 * .pi) + 320.0 * sin(y * .pi / 30.0)) * 2.0 / 3.0
        return ret
    }

    private static func transformLon(x: Double, y: Double) -> Double {
        var ret = 300.0 + x + 2.0 * y + 0.1 * x * x
            + 0.1 * x * y + 0.1 * sqrt(abs(x))
        ret += (20.0 * sin(6.0 * x * .pi) + 20.0 * sin(2.0 * x * .pi)) * 2.0 / 3.0
        ret += (20.0 * sin(x * .pi) + 40.0 * sin(x / 3.0 * .pi)) * 2.0 / 3.0
        ret += (150.0 * sin(x / 12.0 * .pi) + 300.0 * sin(x / 30.0 * .pi)) * 2.0 / 3.0
        return ret
    }
}

/// 一次系统定位读数（与目标 App 看到的是同一份 locationd 下发数据）
struct LocationReading: Equatable {
    var coordinate: CLLocationCoordinate2D
    var horizontalAccuracy: CLLocationAccuracy
    var timestamp: Date
    /// 外设产生标记（iReloc 虚拟外设的特征）
    var isProducedByAccessory: Bool
    /// 软件模拟标记（爱思等工具的特征）
    var isSimulatedBySoftware: Bool

    static func == (lhs: LocationReading, rhs: LocationReading) -> Bool {
        lhs.coordinate.latitude == rhs.coordinate.latitude
            && lhs.coordinate.longitude == rhs.coordinate.longitude
            && lhs.timestamp == rhs.timestamp
            && lhs.isProducedByAccessory == rhs.isProducedByAccessory
            && lhs.isSimulatedBySoftware == rhs.isSimulatedBySoftware
    }
}

enum LockState: Equatable {
    case unknown            // 还没有读数
    case noTarget           // 没设目标坐标，只显示当前定位
    case waiting            // 有目标，未锁定
    case locked(distance: Double)   // 误差 <25m 且外设标记
    case lockedSoftware(distance: Double) // 误差 <25m 且软件模拟标记（显式开启软件模拟锁定时）
    case waitingSoftwareTakeover(distance: Double) // 外设失效后等软件模拟接管（宽限期内）
    case rebounded(distance: Double) // 曾锁定，现偏离/标记消失
    case simulatedBySoftware // 软件模拟标记（未开启软件模拟锁定，非 iReloc 路线）
}

struct TargetApp: Identifiable, Codable, Equatable {
    var id: String { bundleID }
    var bundleID: String
    var displayName: String
    /// 容器 UUID，枚举后填入；未知时为 nil
    var containerUUID: String?
}
