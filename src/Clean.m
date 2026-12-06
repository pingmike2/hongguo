// HongguoClean v2 - 红果短剧 (App Store 7.3.5, TrollFools 注入)
// v2 重点：加运行期探针，把真实 tab / 缓存 API 全部打进日志
// 1) 移除底部「商场」tab   2) 关闭播放磁盘缓存/预加载   3) 屏蔽广告/安装/升级弹窗
// 配置: Documents/Clean.plist   日志: Documents/Clean.log
#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>
#import <objc/runtime.h>

#pragma mark - 配置与日志

static NSMutableDictionary *gCfg;
static NSString *gDocs;
static NSString *gLogPath;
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
    else { [fh seekToEndOfFile]; [fh writeData:[line dataUsingEncoding:NSUTF8StringEncoding]]; [fh closeFile]; }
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

static BOOL cfgBool(NSString *key, BOOL def) { id v = gCfg[key]; return v ? [v boolValue] : def; }
static NSArray *cfgArray(NSString *key, NSArray *def) { id v = gCfg[key]; return [v isKindOfClass:[NSArray class]] ? v : def; }

static void loadCfg(void) {
    NSMutableDictionary *d = [@{
        @"RemoveMallTab"     : @YES,
        @"MallTabClassPatterns" : @[@"IESEC", @"ShopTab", @"MallTab", @"StoreLynxTab", @"Commerce", @"FishTab"],
        @"MallTabTitles"     : @[@"商场", @"商城", @"购物", @"特卖", @"超市"],
        @"DisableVideoCache" : @YES,
        @"BlockAds"          : @YES,
        @"BlockPopupPatterns": @[@"SplashAd", @"Interstitial", @"RewardAd", @"BDInstallPopup",
                                 @"InstallPop", @"UpdatePop", @"GuidePop", @"UpgradePop", @"AdPop"],
        @"DumpRuntime"       : @YES,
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
    if (!m) return NO;
    IMP imp = kind == RetVoid ? (IMP)impRetVoid : (kind == RetBoolNO ? (IMP)impRetNO : (IMP)impRetZero);
    method_setImplementation(m, imp);
    cleanLog(@"[hook] %c[%s %s] -> fixed", isCls ? '+' : '-', clsName, selName);
    return YES;
}

static BOOL classMatching(const char *name, const char **kws, int nk) {
    for (int i = 0; i < nk; i++) if (strstr(name, kws[i])) return YES;
    return NO;
}

#pragma mark - 运行期探针

static void dumpClassNames(const char *kw) {
    if (!cfgBool(@"DumpRuntime", YES)) return;
    int n = objc_getClassList(NULL, 0);
    Class *cs = (Class *)malloc(sizeof(Class) * n);
    n = objc_getClassList(cs, n);
    NSMutableString *s = [NSMutableString string];
    int hits = 0;
    for (int i = 0; i < n; i++) {
        const char *nm = class_getName(cs[i]);
        if (strstr(nm, kw)) { [s appendFormat:@" %s", nm]; if (++hits > 120) break; }
    }
    free(cs);
    cleanLog(@"CLASSES[%s] n=%d:%@", kw, hits, s);
}

// 把匹配类的、包含 selKw 的 selector 全打出来（这就是红果真实缓存 API）
static void dumpSelectors(const char *clsKw, const char *selKw) {
    if (!cfgBool(@"DumpRuntime", YES)) return;
    int n = objc_getClassList(NULL, 0);
    Class *cs = (Class *)malloc(sizeof(Class) * n);
    n = objc_getClassList(cs, n);
    int total = 0;
    NSMutableString *s = [NSMutableString string];
    for (int i = 0; i < n && total < 600; i++) {
        const char *cn = class_getName(cs[i]);
        if (!strstr(cn, clsKw)) continue;
        unsigned int mc = 0;
        Method *ms = class_copyMethodList(cs[i], &mc);
        for (unsigned int j = 0; j < mc && total < 600; j++) {
            const char *sn = sel_getName(method_getName(ms[j]));
            if (selKw[0] && !strcasestr(sn, selKw)) continue;
            [s appendFormat:@" [%s %s]", cn, sn];
            total++;
        }
        free(ms);
    }
    free(cs);
    cleanLog(@"SELECTORS[%s* %s] n=%d:%@", clsKw, selKw, total, s);
}

static void dumpTabItems(UITabBar *bar) {
    if (!bar) return;
    NSMutableString *s = [NSMutableString string];
    for (UITabBarItem *it in bar.items)
        [s appendFormat:@" [%@|%@|tag=%ld]", NSStringFromClass(it.class), it.title ?: @"-", (long)it.tag];
    cleanLog(@"TABBARITEMS n=%lu:%@", (unsigned long)bar.items.count, s);
}

static void dumpVCTree(UIViewController *vc, int depth) {
    if (!vc || depth > 8) return;
    NSString *indent = [@"" stringByPaddingToLength:depth * 2 withString:@"  " startingAtIndex:0];
    NSString *barCls = @"-";
    if ([vc isKindOfClass:[UITabBarController class]]) {
        UITabBar *b = ((UITabBarController *)vc).tabBar;
        barCls = b ? NSStringFromClass(b.class) : @"nil";
    }
    cleanLog(@"VCTREE %@%@ | title=%@ | tab=%@ | tabbar=%@",
             indent, NSStringFromClass(vc.class), vc.title ?: @"-",
             vc.tabBarItem.title ?: @"-", barCls);
    for (UIViewController *c in vc.childViewControllers) dumpVCTree(c, depth + 1);
    if (vc.presentedViewController) dumpVCTree(vc.presentedViewController, depth + 1);
}

static void dumpSubviews(UIView *v, int depth) {
    if (!v || depth > 6) return;
    for (UIView *sv in v.subviews) {
        const char *cn = class_getName([sv class]);
        if (strstr(cn, "Tab") || strstr(cn, "Mall") || strstr(cn, "Shop") || strstr(cn, "Bar")) {
            NSString *txt = @"";
            if ([sv isKindOfClass:[UILabel class]]) txt = [(UILabel *)sv text] ?: @"";
            cleanLog(@"VIEW d=%d %s frame=%@ text=%@", depth, cn, NSStringFromCGRect(sv.frame), txt);
        }
        dumpSubviews(sv, depth + 1);
    }
}

static void dumpRuntime(void) {
    UIApplication *app = [UIApplication sharedApplication];
    UIWindow *w = app.keyWindow;
    if (!w && app.windows.count) w = app.windows.firstObject;
    cleanLog(@"DUMP begin window=%@ root=%@", NSStringFromClass(w.class), NSStringFromClass(w.rootViewController.class));
    dumpVCTree(w.rootViewController, 0);
    dumpSubviews(w, 0);
    dumpClassNames("TabBar");
    dumpClassNames("Mall");
    dumpClassNames("Shop");
    dumpClassNames("Cache");
    dumpSelectors("TTVideoEngine", "cache");
    dumpSelectors("TTVideoEngine", "preload");
    dumpSelectors("VePlayer", "cache");
    dumpSelectors("Cache", "size");
    cleanLog(@"DUMP end");
}

#pragma mark - 1. 底部商场 tab 移除

static BOOL isMallTabVC(UIViewController *vc) {
    NSString *cls = NSStringFromClass([vc class]);
    NSString *title = vc.tabBarItem.title ?: vc.title ?: @"";
    for (NSString *p in cfgArray(@"MallTabClassPatterns", @[]))
        if ([cls rangeOfString:p options:NSCaseInsensitiveSearch].location != NSNotFound) return YES;
    for (NSString *t in cfgArray(@"MallTabTitles", @[]))
        if (title.length && [title containsString:t]) return YES;
    return NO;
}

static IMP gOrigSetVCs = NULL, gOrigSetVCsAnim = NULL;

static NSArray *filterTabs(id self, NSArray *vcs, NSString *phase) {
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

static void mySetVCs(id self, SEL _cmd, NSArray *vcs) {
    NSArray *f = filterTabs(self, vcs, @"setViewControllers");
    ((void(*)(id, SEL, NSArray*))gOrigSetVCs)(self, _cmd, f);
    UITabBarController *t = (UITabBarController *)self;
    if (t.selectedIndex >= (NSInteger)f.count) t.selectedIndex = 0;
}
static void mySetVCsAnim(id self, SEL _cmd, NSArray *vcs, BOOL anim) {
    NSArray *f = filterTabs(self, vcs, @"setViewControllers:animated:");
    ((void(*)(id, SEL, NSArray*, BOOL))gOrigSetVCsAnim)(self, _cmd, f, anim);
    UITabBarController *t = (UITabBarController *)self;
    if (t.selectedIndex >= (NSInteger)f.count) t.selectedIndex = 0;
}

// 兜底：直接过滤 UITabBar 的 item
static IMP gOrigBarSetItems = NULL;
static void myBarSetItems(id self, SEL _cmd, NSArray *items, BOOL anim) {
    if (cfgBool(@"DumpRuntime", YES)) dumpTabItems(self);
    NSMutableArray *keep = [NSMutableArray array];
    for (UITabBarItem *it in items) {
        BOOL mall = NO;
        for (NSString *t in cfgArray(@"MallTabTitles", @[]))
            if (it.title.length && [it.title containsString:t]) { mall = YES; break; }
        if (mall && cfgBool(@"RemoveMallTab", YES)) cleanLog(@"REMOVE tabbar item: %@", it.title);
        else [keep addObject:it];
    }
    ((void(*)(id, SEL, NSArray*, BOOL))gOrigBarSetItems)(self, _cmd, keep.count ? keep : items, anim);
}

static void installTabHooks(void) {
    Class c = objc_getClass("UITabBarController");
    Method m1 = class_getInstanceMethod(c, @selector(setViewControllers:));
    Method m2 = class_getInstanceMethod(c, @selector(setViewControllers:animated:));
    if (m1) { gOrigSetVCs = method_setImplementation(m1, (IMP)mySetVCs); cleanLog(@"[hook] UITabBarController setViewControllers:"); }
    if (m2) { gOrigSetVCsAnim = method_setImplementation(m2, (IMP)mySetVCsAnim); cleanLog(@"[hook] UITabBarController setViewControllers:animated:"); }
    Class bc = objc_getClass("UITabBar");
    Method m3 = class_getInstanceMethod(bc, @selector(setItems:animated:));
    if (m3) { gOrigBarSetItems = method_setImplementation(m3, (IMP)myBarSetItems); cleanLog(@"[hook] UITabBar setItems:animated:"); }
    // 任何 tabItem 赋值都记一笔，方便看出真实标题
    Method m4 = class_getInstanceMethod(objc_getClass("UIViewController"), @selector(setTabBarItem:));
    if (m4) {
        __block IMP orig = method_getImplementation(m4);
        method_setImplementation(m4, imp_implementationWithBlock(^void(UIViewController *self_, UITabBarItem *item){
            cleanLog(@"setTabBarItem %@ -> %@", NSStringFromClass([self_ class]), item.title ?: @"-");
            ((void(*)(id, SEL, UITabBarItem*))orig)(self_, @selector(setTabBarItem:), item);
        }));
        cleanLog(@"[hook] setTabBarItem:");
    }
}

#pragma mark - 2. 播放缓存 / 预加载 关闭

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

static void installCacheHooks(void) {
    Class vpm = objc_getClass("VePlayerSettingManager");
    if (vpm) {
        Method m = class_getInstanceMethod(vpm, sel_registerName("getSettingValueWithKey:"));
        if (m) { gOrigSettingGet = method_setImplementation(m, (IMP)mySettingGet); cleanLog(@"[hook] VePlayerSettingManager getSettingValueWithKey:"); }
    }
    const char *keys[] = {"VideoEngine", "PlayerStrategy", "VideoCache", "PlayerSetting", "MDLStrategy", "CacheManager"};
    const char *sels[] = {"setDiskCacheEnabled:", "setEnablePreload:", "setPreloadSize:", "setCacheMaxSize:",
                          "setDiskCacheMaxSize:", "setCacheSize:", "setMaxCacheSize:", "setCacheMaxAge:",
                          "setEnableDiskCache:", "setDiskCacheDir:"};
    int n = objc_getClassList(NULL, 0);
    Class *classes = (Class *)malloc(sizeof(Class) * n);
    n = objc_getClassList(classes, n);
    for (int i = 0; i < n; i++) {
        const char *nm = class_getName(classes[i]);
        if (!classMatching(nm, keys, 6)) continue;
        for (int k = 0; k < 10; k++) {
            Method m = class_getInstanceMethod(classes[i], sel_registerName(sels[k]));
            if (!m) continue;
            method_setImplementation(m, (IMP)impRetVoid);
            cleanLog(@"[hook] -[%s %s] -> fixed", nm, sels[k]);
        }
    }
    free(classes);
    dispatch_async(dispatch_get_main_queue(), ^{
        NSURLCache *uc = [NSURLCache sharedURLCache];
        uc.diskCapacity = 0;
        uc.memoryCapacity = 1024 * 512;
    });
}

#pragma mark - 3. 弹窗拦截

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
    Class c = objc_getClass("UIViewController");
    Method m = class_getInstanceMethod(c, @selector(presentViewController:animated:completion:));
    if (m) { gOrigPresent = method_setImplementation(m, (IMP)myPresent); cleanLog(@"[hook] presentViewController:animated:completion:"); }
    forceReturnKind("SSSplashAdService", "shouldShowSplashAd", RetBoolNO);
    forceReturnKind("SSReadingAdSplashService", "shouldShowSplashAd", RetBoolNO);
    forceReturnKind("SSReadingAdSplashService", "shouldShowSplashAdAtHotLaunchByThirdParty", RetBoolNO);
}

#pragma mark - 启动

__attribute__((constructor)) static void initClean(void) {
    @autoreleasepool {
        gDocs = [NSSearchPathForDirectoriesInDomains(NSDocumentDirectory, NSUserDomainMask, YES) firstObject];
        gLogPath = [gDocs stringByAppendingPathComponent:@"Clean.log"];
        loadCfg();
        cleanLog(@"===== HongguoClean v2 start (bundle=%@) =====", [[NSBundle mainBundle] bundleIdentifier]);
        installTabHooks();
        installCacheHooks();
        installPopupHooks();
        cleanLog(@"===== hooks installed =====");
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(6 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
            @autoreleasepool { dumpRuntime(); }
        });
    }
}
