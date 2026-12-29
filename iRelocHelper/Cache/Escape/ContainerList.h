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

/// 容器管理器：数据容器路径数组（/var/mobile/Containers/Data/Application/<UUID>），
/// 拿不到返回 nil。
NSArray<NSString *> *_Nullable
    containerListFromContainerManager(NSString *_Nullable *_Nullable summary);

NS_ASSUME_NONNULL_END
