//
//  ContainerList.m
//  iRelocHelper
//

#import "ContainerList.h"
#import <dlfcn.h>
#import <objc/message.h>
#include <xpc/xpc.h>

// 路径统一成 /private/var/... 形式：沙盒扩展认这个写法，
// /var/... 消费成功后 fileExists 仍会报不存在（2026-12-30 真机实证）
static NSString *normalizePath(NSString *path) {
    if ([path hasPrefix:@"/var/"]) {
        return [@"/private" stringByAppendingString:path];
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

NSDictionary<NSString *, NSString *> *
appNamesFromLaunchServices(void) {
    Class workspaceClass = NSClassFromString(@"LSApplicationWorkspace");
    SEL defaultSel = NSSelectorFromString(@"defaultWorkspace");
    SEL appsSel = NSSelectorFromString(@"allInstalledApplications");
    if (!workspaceClass || ![workspaceClass respondsToSelector:defaultSel]) {
        return nil;
    }
    NSMutableDictionary<NSString *, NSString *> *names =
        [NSMutableDictionary new];
    @try {
        id (*send)(id, SEL) = (id (*)(id, SEL))objc_msgSend;
        id workspace = send(workspaceClass, defaultSel);
        if (![workspace respondsToSelector:appsSel]) return nil;
        NSArray *apps = send(workspace, appsSel);
        SEL idSel = NSSelectorFromString(@"bundleIdentifier");
        SEL nameSel = NSSelectorFromString(@"localizedName");
        SEL shortNameSel = NSSelectorFromString(@"localizedShortName");
        SEL bundleURLSel = NSSelectorFromString(@"bundleURL");
        for (id app in [apps isKindOfClass:NSArray.class] ? apps : @[]) {
            if (![app respondsToSelector:idSel]) continue;
            NSString *bid = send(app, idSel);
            if (![bid isKindOfClass:NSString.class] || bid.length == 0) {
                continue;
            }
            NSString *name = nil;
            if ([app respondsToSelector:nameSel]) {
                name = send(app, nameSel);
            }
            if (![name isKindOfClass:NSString.class] || name.length == 0) {
                if ([app respondsToSelector:shortNameSel]) {
                    name = send(app, shortNameSel);
                }
            }
            if (![name isKindOfClass:NSString.class] || name.length == 0) {
                // 兜底：读 .app 包里 Info.plist 的显示名
                NSURL *bundleURL = [app respondsToSelector:bundleURLSel]
                    ? send(app, bundleURLSel) : nil;
                if ([bundleURL isKindOfClass:NSURL.class]) {
                    NSDictionary *info = [NSDictionary
                        dictionaryWithContentsOfURL:
                            [bundleURL URLByAppendingPathComponent:
                                @"Info.plist"]];
                    name = info[@"CFBundleDisplayName"] ?: info[@"CFBundleName"];
                }
            }
            if ([name isKindOfClass:NSString.class] && name.length > 0 &&
                ![name isEqualToString:bid]) {
                names[bid] = name;
            }
        }
    } @catch (NSException *exception) {
        return names.count ? [names copy] : nil;
    }
    return names.count ? [names copy] : nil;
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
    NSString *root = @"/private/var/mobile/Containers/Data/Application";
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

typedef void (*cq_set_identifiers_fn)(void *, xpc_object_t);
typedef void *(*cq_get_single_fn)(void *);

// 在 1..14 所有容器类别里按 bundle ID 精确查一次数据容器路径。
// identifierAsArray=YES 时传 xpc_array([bundleID])，否则传 xpc_string；
// 不同系统版本接受的形态不一致，两种都试。只读路径，不申请 token。
static NSString *queryContainerPath(NSString *bundleID, BOOL identifierAsArray,
                                    NSString **triedSummary) {
    void *mgr = dlopen("/usr/lib/system/libsystem_containermanager.dylib",
                       RTLD_NOW | RTLD_LOCAL);
    if (!mgr) return nil;
    cq_create_fn create = (cq_create_fn)dlsym(mgr, "container_query_create");
    cq_set_u64_fn setClass = (cq_set_u64_fn)dlsym(mgr, "container_query_set_class");
    cq_set_identifiers_fn setIdentifiers =
        (cq_set_identifiers_fn)dlsym(mgr, "container_query_set_identifiers");
    cq_get_single_fn getSingle =
        (cq_get_single_fn)dlsym(mgr, "container_query_get_single_result");
    cq_free_fn freeQuery = (cq_free_fn)dlsym(mgr, "container_query_free");
    co_get_path_fn getPath = (co_get_path_fn)dlsym(mgr, "container_object_get_path");
    if (!create || !setClass || !setIdentifiers || !getSingle || !freeQuery || !getPath) {
        dlclose(mgr);
        if (triedSummary) *triedSummary = @"identifiers 查询接口不可用";
        return nil;
    }
    NSString *root = @"/private/var/mobile/Containers/Data/Application/";
    NSString *found = nil;
    NSMutableArray<NSString *> *others = [NSMutableArray new];
    for (uint64_t cls = 1; cls <= 14 && !found; cls++) {
        void *query = create();
        if (!query) continue;
        setClass(query, cls);
        xpc_object_t identifier;
        if (identifierAsArray) {
            identifier = xpc_array_create(NULL, 0);
            xpc_array_append_value(identifier, xpc_string_create(bundleID.UTF8String));
        } else {
            identifier = xpc_string_create(bundleID.UTF8String);
        }
        setIdentifiers(query, identifier);
        void *result = getSingle(query);
        if (result) {
            const char *path = getPath(result);
            if (path && path[0]) {
                NSString *norm = normalizePath([NSString stringWithUTF8String:path] ?: @"");
                NSString *uuid = [norm hasPrefix:root]
                    ? [norm substringFromIndex:root.length] : nil;
                if (uuid && [[NSUUID alloc] initWithUUIDString:uuid]) {
                    found = norm;
                } else {
                    [others addObject:[NSString stringWithFormat:@"%llu:%@",
                        (unsigned long long)cls, norm]];
                }
            }
        }
        freeQuery(query);
    }
    dlclose(mgr);
    if (triedSummary) {
        if (found) {
            *triedSummary = [NSString stringWithFormat:@"%@ 命中 %@",
                identifierAsArray ? @"xpc_array" : @"xpc_string", found];
        } else if (others.count) {
            *triedSummary = [NSString stringWithFormat:@"返回的不是数据容器（%@）",
                [others componentsJoinedByString:@", "]];
        } else {
            *triedSummary = [NSString stringWithFormat:@"%@ 各 class 都无结果",
                identifierAsArray ? @"xpc_array" : @"xpc_string"];
        }
    }
    return found;
}

NSString *containerPathForBundleID(NSString *bundleID, NSString **summary) {
    if (bundleID.length == 0) return nil;
    NSString *first = nil;
    NSString *second = nil;
    NSString *path = queryContainerPath(bundleID, NO, &first);
    if (!path) path = queryContainerPath(bundleID, YES, &second);
    if (summary) {
        if (path) {
            *summary = [NSString stringWithFormat:@"identifiers 查询命中（%@）",
                second ? second : first];
        } else {
            *summary = [NSString stringWithFormat:@"identifiers 查询无结果（%@；%@）",
                first ?: @"-", second ?: @"-"];
        }
    }
    return path;
}

// MARK: - LaunchServices 数据库（csstore）
//
// lsd 把已装应用数据库放在 InternalDaemon 容器里
// （Library/Caches/com.apple.LaunchServices-*.csstore，CSStore2 格式，
// 魔数 "bdsl"）。记录布局与字符串表格式据 WQ Files / GestaltX
// （GPL-3.0）公开实现核对后独立编写。

#import "worse_query.h"
#include <sys/stat.h>
#include <sys/mount.h>
#include <sys/fsgetpath.h>
#include <fcntl.h>
#include <unistd.h>
#include <string.h>

static NSString *const kLSStorePathKey = @"iRelocHelper.LSStorePath";

// 数据库文件路径 -> 其 InternalDaemon 容器路径，形状不对返回 nil
static NSString *lsStoreContainer(NSString *path) {
    NSString *root = @"/private/var/mobile/Containers/Data/InternalDaemon/";
    NSString *norm = [path hasPrefix:@"/var/"]
        ? [@"/private" stringByAppendingString:path] : path;
    if (![norm hasPrefix:root]) return nil;
    NSArray *parts = [[norm substringFromIndex:root.length]
        componentsSeparatedByString:@"/"];
    if (parts.count != 4 ||
        ![[NSUUID alloc] initWithUUIDString:parts[0]] ||
        ![parts[1] isEqual:@"Library"] ||
        ![parts[2] isEqual:@"Caches"] ||
        ![parts[3] hasPrefix:@"com.apple.LaunchServices-"] ||
        ![parts[3] hasSuffix:@".csstore"]) return nil;
    return [root stringByAppendingString:parts[0]];
}

// 倒序 inode 找 csstore：装应用会重写数据库，它在最新 inode 一带
static NSString *findLSStore(void) {
    NSString *probe = [NSTemporaryDirectory()
        stringByAppendingPathComponent:NSUUID.UUID.UUIDString];
    int fd = open(probe.fileSystemRepresentation,
                  O_CREAT | O_EXCL | O_WRONLY | O_NOFOLLOW | O_CLOEXEC, 0600);
    struct stat info; struct statfs volume;
    BOOL valid = fd >= 0 && fstat(fd, &info) == 0 && fstatfs(fd, &volume) == 0;
    if (fd >= 0) { close(fd); unlink(probe.fileSystemRepresentation); }
    if (!valid) return nil;
    uint64_t upper = (uint64_t)info.st_ino + 100000;
    CFAbsoluteTime deadline = CFAbsoluteTimeGetCurrent() + 90;
    char buffer[4096];
    for (uint64_t inode = upper; inode > 0; inode--) {
        if (!(inode % 1024) && CFAbsoluteTimeGetCurrent() > deadline) break;
        if (fsgetpath(buffer, sizeof(buffer), &volume.f_fsid, inode) <= 0)
            continue;
        const char *file = strrchr(buffer, '/');
        if (!file || strncmp(file + 1, "com.apple.LaunchServices-", 25))
            continue;
        NSString *path = [NSString stringWithUTF8String:buffer];
        if (lsStoreContainer(path)) return path;
    }
    return nil;
}

typedef struct { uint32_t bytes, identifier, container; } LSLayout;
static const LSLayout kLSLayouts[] = {
    {0x250, 0x0c, 0x68},
    {0x23c, 0x0c, 0x64},
    {0x23c, 0x0c, 0x60},
    {0x23c, 0x08, 0x60},
    {0x25c, 0x0c, 0x6c},
    {0x25c, 0x10, 0x6c},
};

static uint32_t lsWord(const uint8_t *p) {
    uint32_t v; memcpy(&v, p, 4);
    return CFSwapInt32LittleToHost(v);
}

static BOOL lsIdentifierOK(NSString *s) {
    if (s.length < 3 || s.length > 255 || ![s containsString:@"."])
        return NO;
    NSCharacterSet *set = [NSCharacterSet characterSetWithCharactersInString:
        @"ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._"];
    return [s rangeOfCharacterFromSet:set.invertedSet].location == NSNotFound;
}

// 解析 csstore，返回 { 数据容器路径(/var/...): bundle ID }
static NSDictionary<NSString *, NSString *> *parseLSStore(NSData *data) {
    const uint8_t *bytes = data.bytes;
    NSUInteger length = data.length;
    if (length < 4096 || length > 64u * 1024 * 1024 ||
        memcmp(bytes, "bdsl", 4)) return nil;
    const NSUInteger layoutCount = sizeof(kLSLayouts) / sizeof(kLSLayouts[0]);
    NSMutableArray<NSMutableData *> *offsets = [NSMutableArray new];
    for (NSUInteger i = 0; i < layoutCount; i++)
        [offsets addObject:[NSMutableData new]];
    uint8_t *needed = calloc(1, 0x1000000 / 8);
    if (!needed) return nil;
    NSMutableDictionary<NSNumber *, NSString *> *strings = [NSMutableDictionary new];
    NSMutableDictionary<NSNumber *, NSString *> *paths = [NSMutableDictionary new];
    NSMutableSet<NSNumber *> *conflicting = [NSMutableSet new];
    NSDictionary *best = nil;
    @try {
        NSUInteger recordCount = 0;
        for (NSUInteger p = 0; p + 8 <= length; p += 4) {
            uint32_t size = lsWord(bytes + p + 4);
            if (size > length - p - 8) continue;
            for (NSUInteger l = 0; l < layoutCount; l++) {
                const LSLayout *layout = &kLSLayouts[l];
                if (size != layout->bytes) continue;
                const uint8_t *body = bytes + p + 8;
                uint32_t idref = lsWord(body + layout->identifier);
                if (!idref || (idref & 1) || (idref >> 2) >= 0x1000000)
                    continue;
                if (++recordCount > 100000) return nil;
                uint32_t position = (uint32_t)(p + 8);
                [offsets[l] appendBytes:&position length:4];
                uint32_t fields[] = {layout->identifier, layout->container};
                for (int f = 0; f < 2; f++) {
                    uint32_t ref = lsWord(body + fields[f]);
                    if (ref && !(ref & 1) && (ref >> 2) < 0x1000000)
                        needed[(ref >> 2) / 8] |= 1 << ((ref >> 2) % 8);
                }
            }
        }
        NSString *root = @"/private/var/mobile/Containers/Data/Application/";
        for (NSUInteger p = 0; p + 8 <= length; p += 4) {
            uint32_t sid = lsWord(bytes + p);
            if (!sid || sid >= 0x1000000) continue;
            if (!(needed[sid / 8] & (1 << (sid % 8)))) continue;
            uint32_t count = lsWord(bytes + p + 4);
            if (!count || count >= 2048 || count >= length - p - 8 ||
                memchr(bytes + p + 8, 0, count) ||
                (count % 4 && bytes[p + 8 + count] != 0)) continue;
            NSString *value = [[NSString alloc]
                initWithBytes:bytes + p + 8 length:count
                     encoding:NSUTF8StringEncoding];
            if (!value) continue;
            NSNumber *key = @(sid);
            NSString *canon = [value hasPrefix:@"/var/"]
                ? [@"/private" stringByAppendingString:value] : value;
            if ([canon hasSuffix:@"/"])
                canon = [canon substringToIndex:canon.length - 1];
            if ([canon hasPrefix:root] &&
                [[NSUUID alloc] initWithUUIDString:
                    [canon substringFromIndex:root.length]]) {
                if (paths[key] && ![paths[key] isEqual:canon])
                    [conflicting addObject:key];
                else
                    paths[key] = canon;
            }
            if (!strings[key]) strings[key] = value;
            if (strings.count >= 200000) return nil;
        }
        [paths removeObjectsForKeys:conflicting.allObjects];
        NSUInteger bestScore = 0;
        for (NSUInteger l = 0; l < layoutCount; l++) {
            const LSLayout *layout = &kLSLayouts[l];
            const uint32_t *positions = offsets[l].bytes;
            NSMutableDictionary *containers = [NSMutableDictionary new];
            for (NSUInteger r = 0; r < offsets[l].length / 4; r++) {
                const uint8_t *body = bytes + positions[r];
                uint32_t idref = lsWord(body + layout->identifier);
                uint32_t cref = lsWord(body + layout->container);
                NSString *bid = (idref & 1) ? nil : strings[@(idref >> 2)];
                if (!lsIdentifierOK(bid)) continue;
                NSString *container = (cref & 1) ? nil : paths[@(cref >> 2)];
                if (!container) continue;
                NSString *norm = normalizePath(container);
                if (containers[norm] && ![containers[norm] isEqual:bid])
                    containers[norm] = @"";
                else
                    containers[norm] = bid;
            }
            for (NSString *path in containers.allKeys)
                if (![containers[path] length])
                    [containers removeObjectForKey:path];
            if (containers.count > bestScore) {
                bestScore = containers.count;
                best = [containers copy];
            }
        }
    } @finally {
        free(needed);
    }
    return best.count >= 2 ? best : nil;
}

NSDictionary<NSString *, NSString *> *
containerListFromLSStore(NSString *group, NSString **summary) {
    NSString *path = [NSUserDefaults.standardUserDefaults
        stringForKey:kLSStorePathKey];
    NSString *container = lsStoreContainer(path);
    if (!container) {
        path = findLSStore();
        container = lsStoreContainer(path);
    }
    if (!container) {
        if (summary) *summary = @"LaunchServices 数据库：没找到 csstore 文件";
        return nil;
    }
    int64_t handle = worse_query(container, group, false, true);
    if (handle < 0) {
        if (summary) {
            *summary = [NSString stringWithFormat:
                @"LaunchServices 数据库：容器扩展没拿到（错误码 %lld）",
                (long long)handle];
        }
        return nil;
    }
    NSData *data = nil;
    @try {
        struct stat st;
        if (lstat(path.fileSystemRepresentation, &st) == 0 &&
            S_ISREG(st.st_mode) && st.st_size >= 0x1000 &&
            st.st_size <= 64 * 1024 * 1024) {
            data = [NSData dataWithContentsOfFile:path];
        }
    } @finally {
        worse_query_release(handle);
    }
    if (!data) {
        [NSUserDefaults.standardUserDefaults removeObjectForKey:kLSStorePathKey];
        if (summary) *summary = @"LaunchServices 数据库：文件读不到";
        return nil;
    }
    NSDictionary *map = parseLSStore(data);
    if (!map) {
        if (summary) {
            *summary = [NSString stringWithFormat:
                @"LaunchServices 数据库：%@ 解析不出容器（%.1f MB）",
                path.lastPathComponent, data.length / 1048576.0];
        }
        return nil;
    }
    [NSUserDefaults.standardUserDefaults setObject:path forKey:kLSStorePathKey];
    if (summary) {
        *summary = [NSString stringWithFormat:
            @"LaunchServices 数据库：解析到 %lu 个数据容器",
            (unsigned long)map.count];
    }
    return map;
}
