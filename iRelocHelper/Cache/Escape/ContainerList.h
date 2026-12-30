//
//  ContainerList.h
//  iRelocHelper
//
//  枚举已装应用数据容器的两条快路（inode 慢扫的替代）：
//  1. LaunchServices 私有接口：直接给出 bundle ID -> 数据容器路径；
//  2. 容器管理器查询（libsystem_containermanager）：列容器路径。
//  在部分 iOS 版本上 fsgetpath 只能解析自己文件的 inode，
//  pathleak 扫多久都是 0，这两条路不受影响。
//

#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

/// LaunchServices：{ 数据容器路径: bundle ID }，拿不到返回 nil。
/// summary 写一句人话结果，给日志用。
NSDictionary<NSString *, NSString *> *_Nullable
    containerListFromLaunchServices(NSString *_Nullable *_Nullable summary);

/// LaunchServices：{ bundle ID: 应用显示名 }，拿不到返回 nil。
/// 列表里显示应用名而不是一串包名，靠这个。
NSDictionary<NSString *, NSString *> *_Nullable
    appNamesFromLaunchServices(void);

/// 容器管理器：数据容器路径数组（/var/mobile/Containers/Data/Application/<UUID>），
/// 拿不到返回 nil。
NSArray<NSString *> *_Nullable
    containerListFromContainerManager(NSString *_Nullable *_Nullable summary);

/// LaunchServices 数据库（lsd 的 csstore）：{ 数据容器路径: bundle ID }。
/// 27.x 上 LS 接口拒绝普通应用、inode 扫描看不到别的应用容器，
/// 这是同类工具（WQ Files / GestaltX，GPL-3.0）实际用的枚举路线。
NSDictionary<NSString *, NSString *> *_Nullable
    containerListFromLSStore(NSString *group,
                             NSString *_Nullable *_Nullable summary);

/// 容器管理器按 bundle ID 精确查数据容器路径（container_query_set_identifiers），
/// 返回 /private/var/mobile/Containers/Data/Application/<UUID>。
/// 不依赖 csstore 记录配对，是 bundle ID -> 容器路径的权威来源；查不到返回 nil，
/// summary 写一句人话结果，给日志用。
NSString *_Nullable
    containerPathForBundleID(NSString *bundleID, NSString *_Nullable *_Nullable summary);

NS_ASSUME_NONNULL_END
