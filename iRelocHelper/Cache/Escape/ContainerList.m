//
//  ContainerList.m
//  iRelocHelper
//

#import "ContainerList.h"
#import <dlfcn.h>
#import <objc/message.h>

// 路径统一成 /var/... 形式（系统常给 /private/var/...）
static NSString *normalizePath(NSString *path) {
    if ([path hasPrefix:@"/private/var/"]) {
        return [path substringFromIndex:8];
    }
    return path;
}

NSDictionary<NSString *, NSString *> *
containerListFromLaunchServices(NSString **summary) {
    Class workspaceClass = NSClassFromString(@"LSApplicationWorkspace");
    SEL defaultSel = NSSelectorFromString(@"defaultWorkspace");
    SEL appsSel = NSSelectorFromString(@"allInstalledApplications");
    if (!workspaceClass || ![workspaceClass respondsToSelector:defaultSel]) {
        if (summary) *summary = @"LaunchServices 接口不可用";
        return nil;
    }
    NSMutableDictionary<NSString *, NSString *> *map = [NSMutableDictionary new];
    NSUInteger appCount = 0, pluginCount = 0;
    @try {
        id (*send)(id, SEL) = (id (*)(id, SEL))objc_msgSend;
        id workspace = send(workspaceClass, defaultSel);
        if (![workspace respondsToSelector:appsSel]) {
            if (summary) *summary = @"LaunchServices 没有应用列表";
            return nil;
        }
        NSArray *apps = send(workspace, appsSel);
        SEL containerSel = NSSelectorFromString(@"dataContainerURL");
        SEL idSel = NSSelectorFromString(@"bundleIdentifier");
        SEL pluginsSel = NSSelectorFromString(@"plugInKitPlugins");
        void (^add)(id) = ^(id proxy) {
            if (![proxy respondsToSelector:containerSel] ||
                ![proxy respondsToSelector:idSel]) return;
            NSURL *url = send(proxy, containerSel);
            NSString *bid = send(proxy, idSel);
            if (![url isKindOfClass:NSURL.class] ||
                ![bid isKindOfClass:NSString.class] ||
                url.path.length == 0 || bid.length == 0) return;
            NSString *path = normalizePath(url.path);
            if (!map[path]) map[path] = bid;
        };
        for (id app in [apps isKindOfClass:NSArray.class] ? apps : @[]) {
            appCount++;
            add(app);
            NSArray *plugins = [app respondsToSelector:pluginsSel]
                ? send(app, pluginsSel) : nil;
            for (id plugin in [plugins isKindOfClass:NSArray.class] ? plugins : @[]) {
                pluginCount++;
                add(plugin);
            }
        }
    } @catch (NSException *exception) {
        if (summary) {
            *summary = [NSString stringWithFormat:
                @"LaunchServices 接口异常：%@", exception.reason];
        }
        return nil;
    }
    if (summary) {
        *summary = [NSString stringWithFormat:
            @"LaunchServices：%lu 个应用、%lu 个插件，拿到 %lu 个数据容器",
            (unsigned long)appCount, (unsigned long)pluginCount,
            (unsigned long)map.count];
    }
    return map.count ? [map copy] : nil;
}

typedef void *(*cq_create_fn)(void);
typedef void (*cq_set_u64_fn)(void *, uint64_t);
typedef void (*cq_iterate_fn)(void *, bool (^)(void *));
typedef void (*cq_free_fn)(void *);
typedef const char *(*co_get_path_fn)(void *);

NSArray<NSString *> *
containerListFromContainerManager(NSString **summary) {
    void *mgr = dlopen("/usr/lib/system/libsystem_containermanager.dylib",
                       RTLD_NOW | RTLD_LOCAL);
    if (!mgr) {
        if (summary) *summary = @"容器管理器不可用";
        return nil;
    }
    cq_create_fn create = (cq_create_fn)dlsym(mgr, "container_query_create");
    cq_set_u64_fn setClass = (cq_set_u64_fn)dlsym(mgr, "container_query_set_class");
    cq_iterate_fn iterate = (cq_iterate_fn)dlsym(mgr, "container_query_iterate_results_sync");
    cq_free_fn freeQuery = (cq_free_fn)dlsym(mgr, "container_query_free");
    co_get_path_fn getPath = (co_get_path_fn)dlsym(mgr, "container_object_get_path");
    if (!create || !setClass || !iterate || !freeQuery || !getPath) {
        dlclose(mgr);
        if (summary) *summary = @"容器管理器查询接口不可用";
        return nil;
    }
    NSString *root = @"/var/mobile/Containers/Data/Application";
    NSMutableSet<NSString *> *found = [NSMutableSet new];
    NSMutableArray<NSString *> *perClass = [NSMutableArray new];
    // 类别编号不靠猜：1..14 全问一遍，按父目录筛数据容器
    for (uint64_t cls = 1; cls <= 14; cls++) {
        void *query = create();
        if (!query) continue;
        __block NSUInteger count = 0;
        setClass(query, cls);
        @try {
            iterate(query, ^bool(void *object) {
                const char *path = object ? getPath(object) : NULL;
                if (!path || !path[0]) return true;
                count++;
                NSString *norm = normalizePath(
                    [NSString stringWithUTF8String:path] ?: @"");
                if ([norm.stringByDeletingLastPathComponent isEqualToString:root]) {
                    [found addObject:norm];
                }
                return true;
            });
        } @catch (NSException *exception) {
            // 单个类别失败不影响其他类别
        }
        freeQuery(query);
        if (count) {
            [perClass addObject:[NSString stringWithFormat:@"%llu:%lu",
                cls, (unsigned long)count]];
        }
    }
    dlclose(mgr);
    if (summary) {
        *summary = [NSString stringWithFormat:
            @"容器管理器：拿到 %lu 个数据容器（各类别 %@）",
            (unsigned long)found.count,
            perClass.count ? [perClass componentsJoinedByString:@" "] : @"无"];
    }
    return found.count ? [found.allObjects
        sortedArrayUsingSelector:@selector(compare:)] : nil;
}
