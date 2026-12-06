// HongguoClean - 红果短剧 精简补丁
// 1) 移除底部「商场/商城」tab
// 2) 关闭播放磁盘缓存 / 预加载
// 3) 屏蔽广告与安装/更新类弹窗
// 配置: Documents/Clean.plist   日志: Documents/Clean.log
#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>
#import <objc/runtime.h>

#pragma mark - 配置与日志

static NSMutableDictionary *gCfg;
static NSString *gDocs;
static NSString *gLogPath;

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

static BOOL cfgBool(NSString *key, BOOL def) {
    id v = gCfg[key];
    return v ? [v boolValue] : def;
}
static NSArray *cfgArray(NSString *key, NSArray *def) {
    id v = gCfg[key];
    return [v isKindOfClass:[NSArray class]] ? v : def;
}

static void loadCfg(void) {
    NSMutableDictionary *d = [@{
        @"RemoveMallTab"   : @YES,
        @"MallTabClassPatterns" : @[@"IESEC", @"ShopTab", @"MallTab", @"StoreLynxTab", @"Commerce"],
        @"MallTabTitles"   : @[@"商场", @"商城", @"购物", @"特卖", @"超市"],
        @"DisableVideoCache" : @YES,
        @"BlockAds"        : @YES,
        @"BlockPopupPatterns" : @[@"SplashAd", @"Interstitial", @"RewardAd", @"BDInstallPopup",
                                  @"InstallPop", @"UpdatePop", @"GuidePop", @"UpgradePop"],
        @"LogPresentedVC"  : @YES,
        @"DumpTabBar"      : @YES,
    } mutableCopy];
    NSString *p = [gDocs stringByAppendingPathComponent:@"Clean.plist"];
    NSDictionary *user = [NSDictionary dictionaryWithContentsOfFile:p];
    if (user) [d addEntriesFromDictionary:user];
    gCfg = d;
    if (!user) [gCfg writeToFile:p atomically:YES];   // 首次运行生成默认配置
}

#pragma mark - 通用 swizzle 工具

// 把实例/类方法替换成固定返回值的 C 函数实现
// 注意：不能统一用 ^id(id,...) 的 block —— void/BOOL 返回值的 abi 对不上，
// 会随机拿到垃圾返回值，所以按返回类型分别给函数。
typedef enum { RetVoid = 0, RetBoolNO = 1, RetZero = 2 } RetKind;

static void impRetVoid(id s, SEL c) { (void)s; (void)c; }
static BOOL impRetNO(id s, SEL c) { (void)s; (void)c; return NO; }
static long long impRetZero(id s, SEL c) { (void)s; (void)c; return 0; }

// 实例方法找不到时自动回落类方法，返回 YES 表示 hook 成功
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

static void forceReturn(const char *clsName, const char *selName, RetKind kind) {
    if (!forceReturnKind(clsName, selName, kind))
        cleanLog(@"[skip] no method %s %s", clsName, selName);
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

static void dumpTabs(NSArray *vcs, NSString *phase) {
    if (!cfgBool(@"DumpTabBar", YES)) return;
    NSMutableString *s = [NSMutableString stringWithFormat:@"TAB(%@) count=%lu:", phase, (unsigned long)vcs.count];
    for (UIViewController *vc in vcs)
        [s appendFormat:@" [%@|%@]", NSStringFromClass([vc class]), vc.tabBarItem.title ?: @"-"];
    cleanLog(@"%@", s);
}

static IMP gOrigSetVCs = NULL, gOrigSetVCsAnim = NULL;

static NSArray *filterTabs(id self, NSArray *vcs, NSString *phase) {
    dumpTabs(vcs, phase);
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

static void installTabHooks(void) {
    Class c = objc_getClass("UITabBarController");
    if (!c) return;
    Method m1 = class_getInstanceMethod(c, @selector(setViewControllers:));
    Method m2 = class_getInstanceMethod(c, @selector(setViewControllers:animated:));
    if (m1) { gOrigSetVCs = method_setImplementation(m1, (IMP)mySetVCs); cleanLog(@"[hook] UITabBarController setViewControllers:"); }
    if (m2) { gOrigSetVCsAnim = method_setImplementation(m2, (IMP)mySetVCsAnim); cleanLog(@"[hook] UITabBarController setViewControllers:animated:"); }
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
            cleanLog(@"SETTING %@ = %@ -> 0", key, v);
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
    // 枚举播放器相关类，强制关缓存/预加载
    const char *keys[] = {"VideoEngine", "PlayerStrategy", "VideoCache", "PlayerSetting", "MDLStrategy"};
    int n = objc_getClassList(NULL, 0);
    Class *classes = (Class *)malloc(sizeof(Class) * n);
    n = objc_getClassList(classes, n);
    for (int i = 0; i < n; i++) {
        const char *nm = class_getName(classes[i]);
        BOOL match = NO;
        for (int k = 0; k < 5; k++) if (strstr(nm, keys[k])) { match = YES; break; }
        if (!match) continue;
        forceReturnKind(nm, "setDiskCacheEnabled:", RetVoid);
        forceReturnKind(nm, "setEnablePreload:", RetVoid);
        forceReturnKind(nm, "setPreloadSize:", RetVoid);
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
    if (cfgBool(@"LogPresentedVC", YES)) cleanLog(@"PRESENT %@", cls);
    if (shouldBlockVC(vc)) { cleanLog(@"BLOCK present %@", cls); return; }
    ((void(*)(id, SEL, UIViewController*, BOOL, void(^)(void)))gOrigPresent)(self, _cmd, vc, anim, completion);
}

static void installPopupHooks(void) {
    Class c = objc_getClass("UIViewController");
    Method m = class_getInstanceMethod(c, @selector(presentViewController:animated:completion:));
    if (m) { gOrigPresent = method_setImplementation(m, (IMP)myPresent); cleanLog(@"[hook] presentViewController:animated:completion:"); }
    forceReturn("SSSplashAdService", "shouldShowSplashAd", RetBoolNO);
    forceReturn("SSReadingAdSplashService", "shouldShowSplashAd", RetBoolNO);
    forceReturn("SSReadingAdSplashService", "shouldShowSplashAdAtHotLaunchByThirdParty", RetBoolNO);
    forceReturn("BDInstallPopup", "shouldShowPopup", RetBoolNO);
    forceReturn("BDUpdateService", "needShowUpdate", RetBoolNO);
}

#pragma mark - 启动

__attribute__((constructor)) static void initClean(void) {
    @autoreleasepool {
        gDocs = [NSSearchPathForDirectoriesInDomains(NSDocumentDirectory, NSUserDomainMask, YES) firstObject];
        gLogPath = [gDocs stringByAppendingPathComponent:@"Clean.log"];
        loadCfg();
        cleanLog(@"===== HongguoClean v1 start (bundle=%@) =====", [[NSBundle mainBundle] bundleIdentifier]);
        installTabHooks();
        installCacheHooks();
        installPopupHooks();
        cleanLog(@"===== hooks installed =====");
    }
}
