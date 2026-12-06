// HongguoClean v3 - 红果短剧 7.3.5 (TrollFools 注入 App Store 版)
// v2 探针结论：
//   底部栏 = SSTabBarController(CYLTabBarController) + CYLTabBar，不是 UITabBarController 的 setViewControllers
//   商城页 = FQMSEcomXTabMallViewController(tab=商城)
//   磁盘缓存真凶 = TTVideoCacheManager / TTVideoEngineLocalServerConfigure / TTVideoEngineOwnPlayer
// v3：① 直接过滤 SSTabBarController 的 viewControllers + 定时纠偏 + 隐藏残留按钮
//     ② 三层封杀磁盘缓存（cache manager 归零 + local server 归零 + 目录清道夫）
//     ③ 弹窗拦截保留
#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>
#import <objc/runtime.h>

#pragma mark - 配置与日志

static NSMutableDictionary *gCfg;
static NSString *gDocs, *gLogPath;
static NSMutableSet *gLoggedKeys;

static void cleanLog(NSString *fmt, ...) {
    va_list ap; va_start(ap, fmt);
    NSString *msg = [[NSString alloc] initWithFormat:fmt arguments:ap];
    va_end(ap);
    if (!gLogPath) return;
    static NSDateFormatter *df; static dispatch_once_t once;
    dispatch_once(&once, ^{ df = [NSDateFormatter new]; df.dateFormat = @"MM-dd HH:mm:ss"; });
    NSString *line = [NSString stringWithFormat:@"[%@] %@\n", [df stringFromDate:[NSDate date]], msg];
    NSFileHandle *fh = [NSFileHandle fileHandleForWritingAtPath:gLogPath];
    if (!fh) { [line writeToFile:gLogPath atomically:NO encoding:NSUTF8StringEncoding error:nil]; }
    else { [fh seekToEndOfFile]; [fh writeData:[line dataUsingEncoding:NSUTF8StringEncoding] ]; [fh closeFile]; }
}

static void cleanLogOnce(NSString *key, NSString *fmt, ...) {
    if (!gLoggedKeys) gLoggedKeys = [NSMutableSet set];
    if ([gLoggedKeys containsObject:key]) return;
    [gLoggedKeys addObject:key];
    va_list ap; va_start(ap, fmt);
    NSString *msg = [[NSString alloc] initWithFormat:fmt arguments:ap];
    va_end(ap);
    cleanLog(@"%@", msg);
}

static BOOL cfgBool(NSString *k, BOOL d) { id v = gCfg[k]; return v ? [v boolValue] : d; }
static NSArray *cfgArray(NSString *k, NSArray *d) { id v = gCfg[k]; return [v isKindOfClass:[NSArray class]] ? v : d; }
static double cfgNum(NSString *k, double d) { id v = gCfg[k]; return v ? [v doubleValue] : d; }

static void loadCfg(void) {
    NSMutableDictionary *d = [@{
        @"RemoveMallTab"        : @YES,
        @"MallTabClassPatterns" : @[@"EcomXTabMall", @"MallViewController", @"ShopMallViewController", @"IESEC", @"FishTab"],
        @"MallTabTitles"        : @[@"商场", @"商城", @"购物", @"特卖"],
        @"DisableVideoCache"    : @YES,
        @"CacheJanitor"         : @YES,
        @"CacheJanitorMB"       : @10,
        @"BlockAds"             : @YES,
        @"BlockPopupPatterns"   : @[@"SplashAd", @"Interstitial", @"RewardAd", @"BDInstallPopup",
                                    @"InstallPop", @"UpdatePop", @"GuidePop", @"UpgradePop", @"AdPop"],
        @"DumpRuntime"          : @YES,
    } mutableCopy];
    NSString *p = [gDocs stringByAppendingPathComponent:@"Clean.plist"];
    NSDictionary *user = [NSDictionary dictionaryWithContentsOfFile:p];
    if (user) [d addEntriesFromDictionary:user];
    gCfg = d;
    if (!user) [gCfg writeToFile:p atomically:YES];
}

#pragma mark - 通用 hook 工具

typedef enum { RetVoid = 0, RetBoolNO = 1, RetZero = 2 } RetKind;
static void impRetVoid(id s, SEL c) { (void)s; (void)c; }
static BOOL impRetNO(id s, SEL c) { (void)s; (void)c; return NO; }
static long long impRetZero(id s, SEL c) { (void)s; (void)c; return 0; }

static BOOL forceReturnKind(const char *clsName, const char *selName, RetKind kind) {
    Class c = objc_getClass(clsName);
    if (!c) return NO;
    SEL sel = sel_registerName(selName);
    Method m = class_getInstanceMethod(c, sel);
    BOOL isCls = NO;
    if (!m) { m = class_getClassMethod(c, sel); isCls = YES; }
    if (!m) { cleanLog(@"[skip] no method %s %s", clsName, selName); return NO; }
    IMP old = method_getImplementation(m);
    if (old == (IMP)impRetVoid || old == (IMP)impRetNO || old == (IMP)impRetZero) return YES;
    IMP imp = kind == RetVoid ? (IMP)impRetVoid : (kind == RetBoolNO ? (IMP)impRetNO : (IMP)impRetZero);
    method_setImplementation(m, imp);
    cleanLog(@"[hook] %c[%s %s] -> fixed", isCls ? '+' : '-', clsName, selName);
    return YES;
}

static BOOL classMatching(const char *name, const char **kws, int nk) {
    for (int i = 0; i < nk; i++) if (strstr(name, kws[i])) return YES;
    return NO;
}

#pragma mark - 探针

static void dumpClassNames(const char *kw) {
    if (!cfgBool(@"DumpRuntime", YES)) return;
    int n = objc_getClassList(NULL, 0);
    Class *cs = (Class *)malloc(sizeof(Class) * n); n = objc_getClassList(cs, n);
    NSMutableString *s = [NSMutableString string]; int hits = 0;
    for (int i = 0; i < n; i++) {
        const char *nm = class_getName(cs[i]);
        if (strstr(nm, kw)) { [s appendFormat:@" %s", nm]; if (++hits > 80) break; }
    }
    free(cs);
    cleanLog(@"CLASSES[%s] n=%d:%@", kw, hits, s);
}

static void dumpSelectors(const char *clsKw, const char *selKw) {
    if (!cfgBool(@"DumpRuntime", YES)) return;
    int n = objc_getClassList(NULL, 0);
    Class *cs = (Class *)malloc(sizeof(Class) * n); n = objc_getClassList(cs, n);
    int total = 0; NSMutableString *s = [NSMutableString string];
    for (int i = 0; i < n && total < 400; i++) {
        const char *cn = class_getName(cs[i]);
        if (!strstr(cn, clsKw)) continue;
        unsigned int mc = 0; Method *ms = class_copyMethodList(cs[i], &mc);
        for (unsigned int j = 0; j < mc && total < 400; j++) {
            const char *sn = sel_getName(method_getName(ms[j]));
            if (selKw[0] && !strcasestr(sn, selKw)) continue;
            [s appendFormat:@" [%s %s]", cn, sn]; total++;
        }
        free(ms);
    }
    free(cs);
    cleanLog(@"SELECTORS[%s* %s] n=%d:%@", clsKw, selKw, total, s);
}

#pragma mark - 1. 商场 tab

static BOOL isMallTabVC(UIViewController *vc) {
    NSString *cls = NSStringFromClass([vc class]);
    NSString *title = vc.tabBarItem.title ?: vc.title ?: @"";
    for (NSString *p in cfgArray(@"MallTabClassPatterns", @[]))
        if ([cls rangeOfString:p options:NSCaseInsensitiveSearch].location != NSNotFound) return YES;
    for (NSString *t in cfgArray(@"MallTabTitles", @[]))
        if (title.length && [title containsString:t]) return YES;
    return NO;
}

static NSArray *filterTabs(NSArray *vcs, NSString *phase) {
    if (![vcs isKindOfClass:[NSArray class]] || !vcs.count) return vcs;
    NSMutableString *s = [NSMutableString stringWithFormat:@"TAB(%@) n=%lu:", phase, (unsigned long)vcs.count];
    for (UIViewController *vc in vcs)
        [s appendFormat:@" [%@|%@]", NSStringFromClass([vc class]), vc.tabBarItem.title ?: @"-"];
    cleanLog(@"%@", s);
    if (!cfgBool(@"RemoveMallTab", YES)) return vcs;
    NSMutableArray *keep = [NSMutableArray array];
    for (UIViewController *vc in vcs) {
        if (isMallTabVC(vc)) cleanLog(@"REMOVE tab: %@ (%@)", NSStringFromClass([vc class]), vc.tabBarItem.title ?: @"-");
        else [keep addObject:vc];
    }
    return keep.count ? keep : vcs;
}

static IMP gOrigCylSetVCs = NULL, gOrigCylSetVCsAnim = NULL;

static void myCylSetVCs(id self, SEL _cmd, NSArray *vcs) {
    NSArray *f = filterTabs(vcs, @"SSTabBarController setViewControllers:");
    ((void(*)(id, SEL, NSArray*))gOrigCylSetVCs)(self, _cmd, f);
}
static void myCylSetVCsAnim(id self, SEL _cmd, NSArray *vcs, BOOL anim) {
    NSArray *f = filterTabs(vcs, @"SSTabBarController setViewControllers:animated:");
    ((void(*)(id, SEL, NSArray*, BOOL))gOrigCylSetVCsAnim)(self, _cmd, f, anim);
}

static UITabBarController *findTabController(UIViewController *vc) {
    if (!vc) return nil;
    if ([vc isKindOfClass:[UITabBarController class]]) return (UITabBarController *)vc;
    for (UIViewController *c in vc.childViewControllers) {
        UITabBarController *t = findTabController(c);
        if (t) return t;
    }
    return findTabController(vc.presentedViewController);
}

// 定时纠偏：VC 数组 + 残留按钮
static void enforceTabs(void) {
    if (!cfgBool(@"RemoveMallTab", YES)) return;
    UIApplication *app = [UIApplication sharedApplication];
    UIWindow *w = app.keyWindow;
    if (!w && app.windows.count) w = app.windows.firstObject;
    UITabBarController *t = findTabController(w.rootViewController);
    if (!t) return;
    NSArray *vcs = t.viewControllers;
    NSMutableArray *keep = [NSMutableArray array];
    for (UIViewController *vc in vcs) if (!isMallTabVC(vc)) [keep addObject:vc];
    if (keep.count && keep.count != vcs.count) {
        cleanLog(@"ENFORCE tabs %lu -> %lu", (unsigned long)vcs.count, (unsigned long)keep.count);
        NSInteger sel = t.selectedIndex;
        NSArray *orig = vcs;
        t.viewControllers = keep;          // 走我们自己的 hook 再过滤一次，安全
        if (sel >= 0 && sel < (NSInteger)orig.count && isMallTabVC(orig[sel])) t.selectedIndex = 0;
        if (t.selectedIndex >= (NSInteger)keep.count) t.selectedIndex = 0;
    }
    // 若 VC 仍残留在 childViewControllers 里（CYL 可能直接 addChild），手动摘掉
    for (UIViewController *vc in [t.childViewControllers copy]) {
        if (!isMallTabVC(vc)) continue;
        cleanLog(@"FORCE remove child VC %@", NSStringFromClass([vc class]));
        [vc willMoveToParentViewController:nil];
        [vc.view removeFromSuperview];
        [vc removeFromParentViewController];
    }
    // 兜底：把 tabBar 里含「商场/商城」文字的按钮直接隐藏
    UITabBar *bar = t.tabBar;
    if (bar) {
        for (UIView *sub in bar.subviews) {
            __block NSString *found = nil;
            __block void (^scan)(UIView *) = nil;
            scan = ^(UIView *v) {
                if ([v isKindOfClass:[UILabel class]]) {
                    NSString *txt = ((UILabel *)v).text;
                    for (NSString *m in cfgArray(@"MallTabTitles", @[]))
                        if (txt.length && [txt containsString:m]) { found = txt; return; }
                }
                for (UIView *c in v.subviews) { if (found) return; scan(c); }
            };
            scan(sub);
            if (found && !sub.hidden) { sub.hidden = YES; cleanLog(@"HIDE tab bar button: %@", found); }
        }
    }
}

static void installTabHooks(void) {
    // CYLTabBarController 是 SSTabBarController 的父类，它的 setViewControllers: 才真正被调用
    const char *owners[] = {"CYLTabBarController", "SSTabBarController"};
    for (int i = 0; i < 2; i++) {
        Class c = objc_getClass(owners[i]);
        if (!c) continue;
        SEL s1 = @selector(setViewControllers:);
        SEL s2 = @selector(setViewControllers:animated:);
        if (!gOrigCylSetVCs) {
            Method m = class_getInstanceMethod(c, s1);
            if (m) {
                gOrigCylSetVCs = method_setImplementation(m, (IMP)myCylSetVCs);
                cleanLog(@"[hook] %s setViewControllers:", owners[i]);
            }
        }
        if (!gOrigCylSetVCsAnim) {
            Method m = class_getInstanceMethod(c, s2);
            if (m) { gOrigCylSetVCsAnim = method_setImplementation(m, (IMP)myCylSetVCsAnim);
                     cleanLog(@"[hook] %s setViewControllers:animated:", owners[i]); }
        }
    }
}

#pragma mark - 2. 缓存封杀

static IMP gOrigSettingGet = NULL;
static id mySettingGet(id self, SEL _cmd, NSString *key) {
    id v = ((id(*)(id, SEL, NSString*))gOrigSettingGet)(self, _cmd, key);
    if (!cfgBool(@"DisableVideoCache", YES)) return v;
    if ([key isKindOfClass:[NSString class]]) {
        NSString *k = [key lowercaseString];
        if (([k containsString:@"cache"] || [k containsString:@"preload"]) &&
            [v isKindOfClass:[NSNumber class]] && [v doubleValue] > 0) {
            cleanLogOnce([@"set:" stringByAppendingString:key], @"SETTING %@ = %@ -> 0", key, v);
            return @(0);
        }
    }
    return v;
}

// 缓存目录清道夫：即便引擎仍偷偷写盘，也保证不占存储
static void purgeCacheDirs(void) {
    if (!cfgBool(@"CacheJanitor", YES)) return;
    NSString *caches = [NSSearchPathForDirectoriesInDomains(NSCachesDirectory, NSUserDomainMask, YES) firstObject];
    NSString *tmp = NSTemporaryDirectory();
    NSFileManager *fm = [NSFileManager defaultManager];
    double limit = cfgNum(@"CacheJanitorMB", 10) * 1024.0 * 1024.0;
    long long freed = 0;
    for (NSString *base in @[caches ?: @"", tmp ?: @""]) {
        if (!base.length) continue;
        for (NSString *item in [fm contentsOfDirectoryAtPath:base error:nil]) {
            if ([item hasPrefix:@"Clean."]) continue;
            NSString *p = [base stringByAppendingPathComponent:item];
            NSDictionary *attr = [fm attributesOfItemAtPath:p error:nil];
            if (![attr[NSFileType] isEqual:NSFileTypeDirectory]) continue;
            long long size = 0;
            NSDirectoryEnumerator *e = [fm enumeratorAtPath:p];
            for (NSString *f in e) {
                NSDictionary *fa = [e fileAttributes];
                if ([fa[NSFileType] isEqual:NSFileTypeRegular]) size += [fa[NSFileSize] longLongValue];
            }
            if (size > (long long)limit) {
                for (NSString *sub in [fm contentsOfDirectoryAtPath:p error:nil])
                    [fm removeItemAtPath:[p stringByAppendingPathComponent:sub] error:nil];
                freed += size;
                cleanLog(@"JANITOR purged %@ (%.1f MB)", item, size / 1048576.0);
            }
        }
    }
    if (freed) cleanLog(@"JANITOR total freed %.1f MB", freed / 1048576.0);
}

static void installCacheHooks(void) {
    if (!cfgBool(@"DisableVideoCache", YES)) return;

    Class vpm = objc_getClass("VePlayerSettingManager");
    if (vpm) {
        Method m = class_getInstanceMethod(vpm, sel_registerName("getSettingValueWithKey:"));
        if (m) { gOrigSettingGet = method_setImplementation(m, (IMP)mySettingGet);
                 cleanLog(@"[hook] VePlayerSettingManager getSettingValueWithKey:"); }
    }

    // 缓存管理器：容量归零
    const char *zeroSels[] = {
        "setMaxSize:", "setTotalSize:", "setCacheSize:", "setMaxCacheSize:", "setDiskCacheMaxSize:",
        "setCacheMaxSize:", "setCacheMaxAge:", "setMaxCacheAge:", "setCacheDirMaxCacheSize:",
        "setCacheMaxSeconds:", "setMDLCacheMode:", "setCacheFileMode:", "setEnableRangeCacheDuration:",
        "setPreloadParallelNum:", "setMaxFileMemCacheSize:", "setPrepareMaxCachesMs:",
        "setPreloadSize:", "setPreloadSizeFactor:", "setSessionCacheIntervalMs:", NULL
    };
    const char *clsKeys[] = {"TTVideoCacheManager", "TTVideoEngineLocalServerConfigure", "TTVideoEngineOwnPlayer",
                             "TTVideoEngineLoadCacheInfo", "_TTVideoEnginePreloadTrackItem",
                             "TTVideoEngineLocalServerTaskInfo", "TTVideoEngineStrategyMedia",
                             "TTVideoEngineStrategyMediaUrlItem", "TTVideoEngineURLInfo",
                             "TTVideoEnginePreloaderURLItem", "TTVideoEnginePreloaderVideoModelItem",
                             "TTVideoEnginePreloaderVidItem", "FQVShortVideoVideoModelCacheManager"};
    for (size_t c = 0; c < sizeof(clsKeys) / sizeof(clsKeys[0]); c++) {
        Class cls = objc_getClass(clsKeys[c]);
        if (!cls) continue;
        for (int k = 0; zeroSels[k]; k++)
            forceReturnKind(clsKeys[c], zeroSels[k], RetVoid);
    }

    // BOOL 开关：全部置 NO
    const char *noSels[] = {"setEnableDiskCache:", "setIsEnableHLSProxyPreloadAllTs:",
                            "setIsEnableHLSProxyPreloadFirstTs:", "setEnableIndexCache:",
                            "setEnablePlayerPreloadGear:", "setPreciseCache:", "setPreciseCacheForDash:",
                            NULL};
    for (size_t c = 0; c < sizeof(clsKeys) / sizeof(clsKeys[0]); c++) {
        for (int k = 0; noSels[k]; k++) {
            Class cls = objc_getClass(clsKeys[c]);
            if (!cls) continue;
            if (class_getInstanceMethod(cls, sel_registerName(noSels[k])))
                forceReturnKind(clsKeys[c], noSels[k], RetBoolNO);
        }
    }

    // setCacheParameter:maxSize: 单独处理（两参）
    Class tcm = objc_getClass("TTVideoCacheManager");
    if (tcm) {
        Method m = class_getInstanceMethod(tcm, sel_registerName("setCacheParameter:maxSize:"));
        if (m) {
            static IMP orig; orig = method_getImplementation(m);
            method_setImplementation(m, imp_implementationWithBlock(^void(id s, id p, long long sz){
                cleanLogOnce(@"cacheparam", @"CACHEPARAM maxSize=%lld -> 0", sz);
                ((void(*)(id, SEL, id, long long))orig)(s, sel_registerName("setCacheParameter:maxSize:"), p, 0);
            }));
            cleanLog(@"[hook] TTVideoCacheManager setCacheParameter:maxSize: -> 0");
        }
    }

    NSURLCache *uc = [NSURLCache sharedURLCache];
    uc.diskCapacity = 0;
    uc.memoryCapacity = 1024 * 512;
}

#pragma mark - 3. 弹窗

static IMP gOrigPresent = NULL;
static BOOL shouldBlockVC(UIViewController *vc) {
    if (!cfgBool(@"BlockAds", YES)) return NO;
    NSString *cls = NSStringFromClass([vc class]);
    for (NSString *p in cfgArray(@"BlockPopupPatterns", @[]))
        if ([cls rangeOfString:p options:NSCaseInsensitiveSearch].location != NSNotFound) return YES;
    return NO;
}
static void myPresent(id self, SEL _cmd, UIViewController *vc, BOOL anim, void (^completion)(void)) {
    NSString *cls = NSStringFromClass([vc class]);
    cleanLog(@"PRESENT %@", cls);
    if (shouldBlockVC(vc)) { cleanLog(@"BLOCK present %@", cls); return; }
    ((void(*)(id, SEL, UIViewController*, BOOL, void(^)(void)))gOrigPresent)(self, _cmd, vc, anim, completion);
}

static void installPopupHooks(void) {
    Method m = class_getInstanceMethod(objc_getClass("UIViewController"), @selector(presentViewController:animated:completion:));
    if (m) { gOrigPresent = method_setImplementation(m, (IMP)myPresent);
             cleanLog(@"[hook] presentViewController:animated:completion:"); }
    forceReturnKind("SSReadingAdSplashService", "shouldShowSplashAd", RetBoolNO);
    forceReturnKind("SSReadingAdSplashService", "shouldShowSplashAdAtHotLaunchByThirdParty", RetBoolNO);
}

#pragma mark - 启动

static void scheduleSweeps(void) {
    // tab 纠偏：启动后 0.3s 起连续 20 次，之后每 30s 复查
    for (int i = 1; i <= 20; i++) {
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(i * 0.3 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
            @autoreleasepool { enforceTabs(); }
        });
    }
    // 缓存清道夫：8s 后首扫，之后每 60s
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(8 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        @autoreleasepool { purgeCacheDirs(); }
    });
}

__attribute__((constructor)) static void initClean(void) {
    @autoreleasepool {
        gDocs = [NSSearchPathForDirectoriesInDomains(NSDocumentDirectory, NSUserDomainMask, YES) firstObject];
        gLogPath = [gDocs stringByAppendingPathComponent:@"Clean.log"];
        loadCfg();
        cleanLog(@"===== HongguoClean v3 start (bundle=%@) =====", [[NSBundle mainBundle] bundleIdentifier]);
        installTabHooks();
        installCacheHooks();
        installPopupHooks();
        cleanLog(@"===== hooks installed =====");
        scheduleSweeps();
        static dispatch_source_t timer;
        timer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, dispatch_get_main_queue());
        dispatch_source_set_timer(timer, dispatch_time(DISPATCH_TIME_NOW, 60 * NSEC_PER_SEC),
                                  60 * NSEC_PER_SEC, 5 * NSEC_PER_SEC);
        dispatch_source_set_event_handler(timer, ^{ @autoreleasepool { enforceTabs(); purgeCacheDirs(); } });
        dispatch_resume(timer);
        if (cfgBool(@"DumpRuntime", YES)) {
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(12 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
                @autoreleasepool {
                    dumpSelectors("SSTabBarController", "");
                    dumpSelectors("CYLTabBar", "");
                    dumpSelectors("SSShopMallBottomTabManager", "");
                    dumpSelectors("FQMSEcomXTabMall", "");
                    dumpClassNames("EcomXTabMall");
                    cleanLog(@"DUMP end");
                }
            });
        }
    }
}
