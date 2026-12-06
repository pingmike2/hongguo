// v5: 商城 tab 是服务端下发后才冒出来的 → items 标题定位 + setItems 钩子 + 0.5s 看门狗
// HongguoClean v4 - 红果短剧 7.3.5 (TrollFools 注入 App Store 版)
//
// v3 崩溃根因（crash 栈 lastExceptionBacktrace）：
//   Eggplant setViewControllers: 里用 CFDictionary 建 tab 配置字典时抛异常 ——
//   我们把 4 个 VC 过滤成 3 个，数量和它内部的 tabBarItemsAttributes 对不上 → 越界/取 nil → SIGABRT。
//   结论：绝对不能改 viewControllers 的数量。
//
// v4 策略（参考 红果净化 2.2.6 的做法：动 SSTabBar 的按钮视图，不动 VC 数组）：
//   ① 只隐藏 SSTabBar 里的「商城」按钮 + 重排剩余按钮填满，VC 数组原样保留
//   ② 拦截 setSelectedIndex: 指向商城的选中
//   ③ 挂 SSTabBar layoutSubviews，布局后重新隐藏（防止刷新时复活）
//   ④ 缓存三重封杀 + 目录清道夫 + 弹窗拦截（与 v3 相同，未参与本次崩溃）
#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>
#import <objc/runtime.h>
#import <objc/message.h>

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

static void hideMallEntries(void);
static void dumpBottomArea(NSString *tag);
static void reflowBars(void);

static BOOL cfgBool(NSString *k, BOOL d) { id v = gCfg[k]; return v ? [v boolValue] : d; }
static NSArray *cfgArray(NSString *k, NSArray *d) { id v = gCfg[k]; return [v isKindOfClass:[NSArray class]] ? v : d; }
static double cfgNum(NSString *k, double d) { id v = gCfg[k]; return v ? [v doubleValue] : d; }

static void loadCfg(void) {
    NSMutableDictionary *d = [@{
        @"RemoveMallTab"        : @YES,
        @"MallTabClassPatterns" : @[@"EcomXTabMall", @"MallViewController", @"ShopMallViewController", @"IESEC"],
        @"MallTabTitles"        : @[@"商场", @"商城", @"购物", @"特卖"],
        @"DisableVideoCache"    : @YES,
        @"CacheJanitor"         : @YES,
        @"CacheJanitorMB"       : @10,
        @"BlockAds"             : @YES,
        @"BlockPopupPatterns"   : @[@"SplashAd", @"Interstitial", @"RewardAd", @"BDInstallPopup",
                                    @"InstallPop", @"UpdatePop", @"GuidePop", @"UpgradePop", @"AdPop"],
        @"DumpRuntime"          : @NO,
        @"UnlockVIP"            : @YES,
    } mutableCopy];
    NSString *p = [gDocs stringByAppendingPathComponent:@"Clean.plist"];
    NSDictionary *user = [NSDictionary dictionaryWithContentsOfFile:p];
    if (user) [d addEntriesFromDictionary:user];
    gCfg = d;
}

#pragma mark - 通用 hook 工具

typedef enum { RetVoid = 0, RetBoolNO = 1, RetBoolYES = 2 } RetKind;
static void impRetVoid(id s, SEL c) { (void)s; (void)c; }
static BOOL impRetNO(id s, SEL c) { (void)s; (void)c; return NO; }
static BOOL impRetYES2(id s, SEL c) { (void)s; (void)c; return YES; }

static BOOL forceReturnKind(const char *clsName, const char *selName, RetKind kind) {
    Class c = objc_getClass(clsName);
    if (!c) return NO;
    Method m = class_getInstanceMethod(c, sel_registerName(selName));
    if (!m) return NO;
    IMP old = method_getImplementation(m);
    if (old == (IMP)impRetVoid || old == (IMP)impRetNO || old == (IMP)impRetYES2) return YES;
    IMP nimp = (kind == RetVoid) ? (IMP)impRetVoid : (kind == RetBoolYES ? (IMP)impRetYES2 : (IMP)impRetNO);
    method_setImplementation(m, nimp);
    cleanLog(@"[hook] -[%s %s] -> fixed", clsName, selName);
    return YES;
}

#pragma mark - 1. 商城 tab（只动按钮，不动 VC 数组）

static BOOL isMallTabVC(UIViewController *vc) {
    NSString *cls = NSStringFromClass([vc class]);
    NSString *title = vc.tabBarItem.title ?: vc.title ?: @"";
    for (NSString *p in cfgArray(@"MallTabClassPatterns", @[]))
        if ([cls rangeOfString:p options:NSCaseInsensitiveSearch].location != NSNotFound) return YES;
    for (NSString *t in cfgArray(@"MallTabTitles", @[]))
        if (title.length && [title containsString:t]) return YES;
    return NO;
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

static NSArray *tabButtons(UITabBar *bar) {
    if ([bar respondsToSelector:@selector(tabBarButtons)]) {
        id v = ((id(*)(id, SEL))objc_msgSend)(bar, @selector(tabBarButtons));
        if ([v isKindOfClass:[NSArray class]] && [v count]) return v;
    }
    NSMutableArray *a = [NSMutableArray array];
    for (UIView *sv in bar.subviews) {
        if ([sv isKindOfClass:[UIControl class]] || strstr(class_getName([sv class]), "Button")) [a addObject:sv];
    }
    if (!a.count) for (UIView *sv in bar.subviews) [a addObject:sv];
    [a sortUsingComparator:^NSComparisonResult(UIView *x, UIView *y) {
        return x.frame.origin.x <= y.frame.origin.x ? NSOrderedAscending : NSOrderedDescending;
    }];
    return a;
}


static BOOL viewHasMallText(UIView *v) {
    if ([v isKindOfClass:[UILabel class]]) {
        NSString *txt = ((UILabel *)v).text;
        for (NSString *m in cfgArray(@"MallTabTitles", @[]))
            if (txt.length && [txt containsString:m]) return YES;
    }
    for (UIView *c in v.subviews) if (viewHasMallText(c)) return YES;
    return NO;
}

static int gMallIdx = -1;
static BOOL gInLayout = NO;

static void applyMallHidden(void) {
    if (!cfgBool(@"RemoveMallTab", YES) || gInLayout) return;
    gInLayout = YES;
    UIApplication *app = [UIApplication sharedApplication];
    UIWindow *w = app.keyWindow;
    if (!w && app.windows.count) w = app.windows.firstObject;
    UITabBarController *t = findTabController(w.rootViewController);
    if (t) {
        NSArray *vcs = t.viewControllers;   // 只读，绝不改动
        int mi = -1;
        NSMutableString *s = [NSMutableString string];
        for (NSUInteger i = 0; i < vcs.count; i++) {
            UIViewController *vc = (UIViewController *)vcs[i];
            [s appendFormat:@" [%lu %@/%@]", (unsigned long)i,
             NSStringFromClass([vc class]), vc.tabBarItem.title ?: @"-"];
            if (mi < 0 && isMallTabVC(vc)) mi = (int)i;
        }
        cleanLogOnce(@"vcs", @"VCS n=%lu:%@", (unsigned long)vcs.count, s);
        if (mi >= 0) {
            gMallIdx = mi;
            UITabBar *bar = t.tabBar;
            NSArray *btns = tabButtons(bar);
            cleanLogOnce(@"btns", @"TABBUTTONS n=%lu cls=%@", (unsigned long)btns.count,
                         btns.count ? NSStringFromClass([btns[0] class]) : @"-");
            int miItems = -1;
            NSArray *items = bar.items;
            for (NSUInteger i = 0; i < items.count; i++) {
                UITabBarItem *it = (UITabBarItem *)items[i];
                for (NSString *t in cfgArray(@"MallTabTitles", @[]))
                    if (it.title.length && [it.title containsString:t]) { miItems = (int)i; break; }
                if (miItems >= 0) break;
            }
            cleanLogOnce([NSString stringWithFormat:@"items%lu", (unsigned long)items.count],
                         @"ITEMS n=%lu:%@", (unsigned long)items.count,
                         [[items valueForKey:@"title"] componentsJoinedByString:@"|"]);
            int idx = miItems >= 0 ? miItems : mi;
            UIView *target = nil;
            for (UIView *cand in btns) if (viewHasMallText(cand)) { target = cand; break; }
            if (!target && idx >= 0 && idx < (int)btns.count) target = (UIView *)btns[idx];
            if (target) {
                UIView *b = target;
                if (!b.hidden) {
                    b.hidden = YES;
                    cleanLog(@"HIDE mall button idx=%d cls=%@ items=%lu btns=%lu", idx, NSStringFromClass([b class]), (unsigned long)items.count, (unsigned long)btns.count);
                }
                // 剩余按钮重新均分铺满
                if (b.hidden == NO) b.hidden = YES;
                hideMallEntries();
                reflowBars();
                if (b.alpha < 1.0) b.alpha = 1.0;
                NSMutableArray *vis = [NSMutableArray array];
                for (UIView *x in btns) if (!x.hidden && x.frame.size.width > 0) [vis addObject:x];
                CGFloat W = bar.bounds.size.width;
                if (vis.count && W > 0) {
                    CGFloat w = W / vis.count;
                    for (NSUInteger i = 0; i < vis.count; i++) {
                        UIView *x = vis[i];
                        CGFloat wantX = i * w;
                        if (fabs(x.frame.origin.x - wantX) > 0.5 || fabs(x.frame.size.width - w) > 0.5) {
                            CGRect f = x.frame; f.origin.x = wantX; f.size.width = w; x.frame = f;
                        }
                    }
                }
            }
            if ((NSInteger)t.selectedIndex == mi) {
                t.selectedIndex = 0;
                cleanLog(@"FORCE selectedIndex 0 (was mall)");
            }
        }
    }
    gInLayout = NO;
}


#pragma mark - 1b. 底部区域视图扫描（商城图标真身）

static void collectBottomViews(UIView *v, UIWindow *win, NSMutableArray *out, int depth) {
    if (!v || depth > 12) return;
    CGRect r = [v convertRect:v.bounds toView:win];
    CGFloat H = win.bounds.size.height;
    if (r.size.width > 1 && r.size.height > 1 && r.origin.y + r.size.height > H - 170 && r.origin.y < H) {
        [out addObject:@[@(depth), NSStringFromClass([v class]), NSStringFromCGRect(r), @(v.hidden), @(v.alpha)]];
    }
    for (UIView *c in v.subviews) collectBottomViews(c, win, out, depth + 1);
}

static void dumpBottomArea(NSString *tag) {
    UIApplication *app = [UIApplication sharedApplication];
    UIWindow *w = app.keyWindow;
    if (!w && app.windows.count) w = app.windows.firstObject;
    NSMutableArray *a = [NSMutableArray array];
    collectBottomViews(w, w, a, 0);
    cleanLog(@"BOTTOMDUMP[%@] n=%lu", tag, (unsigned long)a.count);
    for (NSArray *row in a) {
        NSString *txt = @"";
        UIView *found = nil;
        (void)found;
        cleanLog(@"BOT d=%@ %@ frame=%@ hidden=%@ alpha=%@",
                 row[0], row[1], row[2], row[3], row[4]);
    }
}

// 任何落在底部条带、且子孙里带「商场/商城」文字的视图，向上找到「条目级」容器把它隐藏
static UIView *mallEntryOf(UIView *labelView, CGFloat screenW) {
    UIView *cur = labelView;
    UIView *best = nil;
    while (cur && cur.superview) {
        CGRect r = cur.frame;
        if (r.size.width > screenW * 0.04 && r.size.width < screenW * 0.5 && r.size.height > 10) best = cur;
        if (r.size.width >= screenW * 0.5) break;
        cur = cur.superview;
    }
    return best ?: labelView;
}

static void hideMallEntries(void) {
    if (!cfgBool(@"RemoveMallTab", YES)) return;
    UIApplication *app = [UIApplication sharedApplication];
    UIWindow *w = app.keyWindow;
    if (!w && app.windows.count) w = app.windows.firstObject;
    if (!w) return;
    NSMutableArray *labels = [NSMutableArray array];
    NSMutableArray *stack = [NSMutableArray arrayWithObject:w];
    while (stack.count) {
        UIView *v = stack.lastObject; [stack removeLastObject];
        if ([v isKindOfClass:[UILabel class]]) {
            UILabel *l = (UILabel *)v;
            for (NSString *m in cfgArray(@"MallTabTitles", @[])) {
                if (l.text.length && [l.text containsString:m]) { [labels addObject:l]; break; }
            }
        }
        for (UIView *c in v.subviews) [stack addObject:c];
    }
    for (UILabel *l in labels) {
        CGRect r = [l convertRect:l.bounds toView:w];
        if (r.origin.y + r.size.height < w.bounds.size.height - 170) continue;   // 只管底部条带
        UIView *entry = mallEntryOf(l, w.bounds.size.width);
        if (entry && !entry.hidden) {
            entry.hidden = YES;
            NSString *chain = @"";
            UIView *c = entry;
            for (int i = 0; i < 4 && c; i++) { chain = [NSString stringWithFormat:@"%@ <- %@", chain, NSStringFromClass([c class])]; c = c.superview; }
            cleanLog(@"HIDE mall entry %@ frame=%@ chain=%@", NSStringFromClass([entry class]),
                     NSStringFromCGRect(entry.frame), chain);
        }
    }
}


// 按钮组重新均分：按类名分组（UITabBarButton / SSTabBarTextButton 各自一组），
// 不依赖父视图尺寸猜测，直接以 tabBar 宽度做 n 等分。
static BOOL gInReflow = NO;

static void collectButtons(UIView *v, NSMutableDictionary *groups, int depth) {
    if (!v || depth > 8) return;
    const char *cn = class_getName([v class]);
    if (strstr(cn, "Button")) {
        NSString *k = [NSString stringWithUTF8String:cn];
        NSMutableArray *arr = groups[k];
        if (!arr) { arr = [NSMutableArray array]; groups[k] = arr; }
        [arr addObject:v];
    }
    for (UIView *c in v.subviews) collectButtons(c, groups, depth + 1);
}

static void reflowBars(void) {
    if (gInReflow || gInLayout) return;
    gInReflow = YES;
    UIApplication *app = [UIApplication sharedApplication];
    UIWindow *w = app.keyWindow;
    if (!w && app.windows.count) w = app.windows.firstObject;
    UITabBarController *t = findTabController(w.rootViewController);
    if (!t) { cleanLogOnce(@"reflownil", @"REFLOW no tab controller"); gInReflow = NO; return; }
    UITabBar *bar = t.tabBar;
    if (!bar) { gInReflow = NO; return; }
    CGFloat W = bar.bounds.size.width;
    if (W < 100) W = w.bounds.size.width;
    cleanLogOnce(@"reflowenter", @"REFLOW enter bar=%@ W=%.0f", NSStringFromClass([bar class]), W);
    NSMutableDictionary *groups = [NSMutableDictionary dictionary];
    collectButtons(bar, groups, 0);
    for (NSString *k in groups) {
        NSMutableArray *vis = [NSMutableArray array];
        for (UIView *b in groups[k]) if (!b.hidden && b.alpha > 0.05 && b.frame.size.height > 10) [vis addObject:b];
        if (vis.count < 2 || vis.count > 6) continue;
        [vis sortUsingComparator:^NSComparisonResult(UIView *a, UIView *b) {
            return a.frame.origin.x <= b.frame.origin.x ? NSOrderedAscending : NSOrderedDescending;
        }];
        CGFloat nw = W / vis.count;
        BOOL changed = NO;
        for (NSUInteger i = 0; i < vis.count; i++) {
            UIView *b = vis[i];
            CGFloat wantX = i * nw;
            if (fabs(b.frame.origin.x - wantX) > 0.5 || fabs(b.frame.size.width - nw) > 0.5) {
                CGRect f = b.frame; f.origin.x = wantX; f.size.width = nw; b.frame = f;
                changed = YES;
            }
        }
        if (changed) {
            static int n = 0;
            if (n < 30) { n++; cleanLog(@"REFLOW %@ n=%lu W=%.0f -> %.1f each (#%d)", k, (unsigned long)vis.count, W, nw, n); }
        }
    }
    gInReflow = NO;
}

static IMP gOrigSSTabLayout = NULL;
static void mySSTabLayout(id self, SEL _cmd) {
    cleanLogOnce(@"layouthook", @"LAYOUTHOOK fired cls=%@", NSStringFromClass([self class]));
    ((void(*)(id, SEL))gOrigSSTabLayout)(self, _cmd);
    applyMallHidden();
    reflowBars();
}


static IMP gOrigBarItems = NULL, gOrigBarItemsAnim = NULL;
static void myBarSetItems(id self, SEL _cmd, NSArray *items) {
    ((void(*)(id, SEL, NSArray*))gOrigBarItems)(self, _cmd, items);
    dispatch_async(dispatch_get_main_queue(), ^{ @autoreleasepool { applyMallHidden(); } });
}
static void myBarSetItemsAnim(id self, SEL _cmd, NSArray *items, BOOL anim) {
    ((void(*)(id, SEL, NSArray*, BOOL))gOrigBarItemsAnim)(self, _cmd, items, anim);
    dispatch_async(dispatch_get_main_queue(), ^{ @autoreleasepool { applyMallHidden(); } });
}

static IMP gOrigSetSelIdx = NULL;
static void mySetSelIdx(id self, SEL _cmd, NSUInteger idx) {
    if (cfgBool(@"RemoveMallTab", YES) && gMallIdx >= 0 && (int)idx == gMallIdx) {
        cleanLogOnce(@"blocksel", @"BLOCK select mall tab (%lu) —— 后续同类拦截静默", (unsigned long)idx);
        return;
    }
    ((void(*)(id, SEL, NSUInteger))gOrigSetSelIdx)(self, _cmd, idx);
}

static IMP gOrigSetVCsLog = NULL;
static void mySetVCsLog(id self, SEL _cmd, NSArray *vcs) {
    // 只记录，绝不改数组长度（v3 就是在这里崩的）
    NSMutableString *s = [NSMutableString stringWithFormat:@"SETVCS n=%lu:", (unsigned long)vcs.count];
    for (UIViewController *vc in vcs)
        [s appendFormat:@" [%@/%@]", NSStringFromClass([vc class]), vc.tabBarItem.title ?: @"-"];
    cleanLogOnce(@"setvcs", @"%@", s);
    ((void(*)(id, SEL, NSArray*))gOrigSetVCsLog)(self, _cmd, vcs);
}

static void installTabHooks(void) {
    // 真类是 UITabBar（日志里按钮 cls=UITabBarButton），SSTabBar 只是子类或无实体
    const char *barCls[] = {"SSTabBar", "UITabBar"};
    for (int i = 0; i < 2 && !gOrigSSTabLayout; i++) {
        Class sst = objc_getClass(barCls[i]);
        if (!sst) continue;
        Method m = class_getInstanceMethod(sst, @selector(layoutSubviews));
        if (m) { gOrigSSTabLayout = method_setImplementation(m, (IMP)mySSTabLayout);
                 cleanLog(@"[hook] %s layoutSubviews", barCls[i]); }
    }
    // 服务端下发后 UIKit 会 setItems: 重建按钮，钩住它立刻压掉商城
    for (int i = 0; i < 2; i++) {
        Class sst = objc_getClass(barCls[i]);
        if (!sst) continue;
        SEL s1 = @selector(setItems:), s2 = @selector(setItems:animated:);
        Method m1 = class_getInstanceMethod(sst, s1);
        if (m1 && !gOrigBarItems) {
            gOrigBarItems = method_setImplementation(m1, (IMP)myBarSetItems);
            cleanLog(@"[hook] %s setItems:", barCls[i]);
        }
        Method m2 = class_getInstanceMethod(sst, s2);
        if (m2 && !gOrigBarItemsAnim) {
            gOrigBarItemsAnim = method_setImplementation(m2, (IMP)myBarSetItemsAnim);
            cleanLog(@"[hook] %s setItems:animated:", barCls[i]);
        }
    }
    Class stc = objc_getClass("SSTabBarController");
    if (stc) {
        Method m = class_getInstanceMethod(stc, @selector(setSelectedIndex:));
        if (m) { gOrigSetSelIdx = method_setImplementation(m, (IMP)mySetSelIdx);
                 cleanLog(@"[hook] SSTabBarController setSelectedIndex:"); }
        Method m2 = class_getInstanceMethod(stc, @selector(setViewControllers:));
        if (m2) { gOrigSetVCsLog = method_setImplementation(m2, (IMP)mySetVCsLog);
                  cleanLog(@"[hook] SSTabBarController setViewControllers: (只记录)"); }
    }
    for (int i = 1; i <= 240; i++) {
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(i * 0.5 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
            @autoreleasepool { applyMallHidden(); reflowBars(); }
        });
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

    const char *zeroSels[] = {
        "setMaxSize:", "setTotalSize:", "setCacheSize:", "setMaxCacheSize:", "setDiskCacheMaxSize:",
        "setCacheMaxSize:", "setCacheMaxAge:", "setMaxCacheAge:", "setCacheDirMaxCacheSize:",
        "setCacheMaxSeconds:", "setMDLCacheMode:", "setCacheFileMode:", "setEnableRangeCacheDuration:",
        "setPreloadParallelNum:", "setMaxFileMemCacheSize:", "setPrepareMaxCachesMs:",
        "setPreloadSize:", "setSessionCacheIntervalMs:", NULL
    };
    const char *clsKeys[] = {"TTVideoCacheManager", "TTVideoEngineLocalServerConfigure", "TTVideoEngineOwnPlayer",
                             "TTVideoEngineLoadCacheInfo", "_TTVideoEnginePreloadTrackItem",
                             "TTVideoEngineLocalServerTaskInfo", "TTVideoEngineStrategyMedia",
                             "TTVideoEngineStrategyMediaUrlItem", "TTVideoEngineURLInfo",
                             "TTVideoEnginePreloaderURLItem", "TTVideoEnginePreloaderVideoModelItem",
                             "TTVideoEnginePreloaderVidItem"};
    for (size_t c = 0; c < sizeof(clsKeys) / sizeof(clsKeys[0]); c++) {
        if (!objc_getClass(clsKeys[c])) continue;
        for (int k = 0; zeroSels[k]; k++) {
            Class cls = objc_getClass(clsKeys[c]);
            if (class_getInstanceMethod(cls, sel_registerName(zeroSels[k])))
                forceReturnKind(clsKeys[c], zeroSels[k], RetVoid);
        }
    }
    const char *noSels[] = {"setEnableDiskCache:", "setIsEnableHLSProxyPreloadAllTs:",
                            "setIsEnableHLSProxyPreloadFirstTs:", "setEnableIndexCache:",
                            "setEnablePlayerPreloadGear:", NULL};
    for (size_t c = 0; c < sizeof(clsKeys) / sizeof(clsKeys[0]); c++) {
        if (!objc_getClass(clsKeys[c])) continue;
        for (int k = 0; noSels[k]; k++) {
            Class cls = objc_getClass(clsKeys[c]);
            if (class_getInstanceMethod(cls, sel_registerName(noSels[k])))
                forceReturnKind(clsKeys[c], noSels[k], RetBoolNO);
        }
    }
    Class tcm = objc_getClass("TTVideoCacheManager");
    if (tcm) {
        Method m = class_getInstanceMethod(tcm, sel_registerName("setCacheParameter:maxSize:"));
        if (m) {
            static IMP orig;
            orig = method_getImplementation(m);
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


#pragma mark - 4. 本地 VIP / 去广告（移植自 KAlert 5.0.2 的思路，去掉它自带的公告弹窗）

static void impRetVoidQuiet(id s, SEL c) { (void)s; (void)c; }

static BOOL containsAny(NSString *hay, NSArray *needles) {
    for (NSString *n in needles) if ([hay rangeOfString:n].location != NSNotFound) return YES;
    return NO;
}

static NSArray *vipYesKeys(void) {
    static NSArray *a;
    if (!a) a = @[@"isvip", @"is_vip", @"unionvip", @"ad_vip", @"adfree", @"ad_free", @"free_ad",
                  @"subvip", @"hasany", @"vippower", @"is_vip_member", @"isvipmember", @"isvipuser",
                  @"isvipvalid", @"isvipever", @"issvvip", @"svip"];
    return a;
}
static NSArray *adNoKeys(void) {
    static NSArray *a;
    if (!a) a = @[@"showad", @"needad", @"enablead", @"chapterendad", @"shouldshowad", @"canshowad",
                  @"isadshow", @"adshow", @"shouldrequestad", @"allowad", @"isopenad", @"adopen",
                  @"isplayad", @"enablefeedad"];
    return a;
}

// 只对主 App image 里的类动手，绝不碰系统类
static BOOL classIsInApp(Class c) {
    const char *img = class_getImageName(c);
    if (!img) return NO;
    NSString *p = [NSString stringWithUTF8String:img];
    NSString *bid = [[NSBundle mainBundle] bundleIdentifier];
    return [p containsString:@"/Eggplant.app/"] || [p containsString:bid ?: @"Eggplant"];
}

static int genericPatchNamed(BOOL log) {
    int n = objc_getClassList(NULL, 0);
    if (n <= 0) return 0;
    Class *classes = (Class *)malloc(sizeof(Class) * n);
    n = objc_getClassList(classes, n);
    int hooked = 0;
    for (int i = 0; i < n; i++) {
        Class c = classes[i];
        if (!classIsInApp(c)) continue;
        NSString *cname = NSStringFromClass(c);
        if ([cname hasPrefix:@"Clean"] || [cname containsString:@"KAlert"]) continue;
        unsigned int mc = 0;
        Method *ms = class_copyMethodList(c, &mc);
        if (!ms) continue;
        for (unsigned int k = 0; k < mc; k++) {
            SEL sel = method_getName(ms[k]);
            const char *nm = sel_getName(sel);
            if (!nm || strchr(nm, ':')) continue;                 // 只要无参 getter
            const char *enc = method_getTypeEncoding(ms[k]);
            if (!enc || (enc[0] != 'B' && enc[0] != 'c')) continue;
            NSString *low = [[NSString stringWithUTF8String:nm] lowercaseString];
            BOOL wantYes = containsAny(low, vipYesKeys());
            BOOL wantNo = containsAny(low, adNoKeys());
            if (!wantYes && !wantNo) continue;
            IMP cur = method_getImplementation(ms[k]);
            if (cur == (IMP)impRetYES2 || cur == (IMP)impRetNO) continue;
            method_setImplementation(ms[k], wantYes ? (IMP)impRetYES2 : (IMP)impRetNO);
            hooked++;
            if (log && hooked <= 40)
                cleanLog(@"VIPGEN -[%@ %s] -> %@", cname, nm, wantYes ? @"YES" : @"NO");
        }
        free(ms);
    }
    free(classes);
    if (log) cleanLog(@"VIPGEN total=%d", hooked);
    return hooked;
}

// 具名类（红果里 SSUser 等确实存在，写死一份更稳）
static void specificVipHooks(void) {
    const char *yesCls[] = {"SSUser", "SSUserVipInfo", "SSUserInfo", NULL};
    const char *yesSel[] = {"isVip", "is_vip", "is_unionVip", "is_ad_vip", "isAdFreeSubVip",
                            "isPublishSubVip", "isShortStroySubVip", "hasAnySubVip",
                            "ownFreePubVipCard", "isVipValid", NULL};
    for (int c = 0; yesCls[c]; c++) {
        Class cls = objc_getClass(yesCls[c]);
        if (!cls) continue;
        for (int k = 0; yesSel[k]; k++) {
            Method m = class_getInstanceMethod(cls, sel_registerName(yesSel[k]));
            if (!m) continue;
            const char *enc = method_getTypeEncoding(m);
            if (enc && (enc[0] == 'B' || enc[0] == 'c'))
                method_setImplementation(m, (IMP)impRetYES2);
        }
    }
    forceReturnKind("SSUserCenterVIPSectionViewModel", "isModelDisable", RetBoolNO);
    forceReturnKind("SSAudioPlayInspireAdManager", "isEnable", RetBoolNO);
    forceReturnKind("SSAdVideoPatchAdapterImpl", "isAdFreeByVip", RetBoolYES);
    forceReturnKind("SSAdTopViewManager", "isAdFreeByVip", RetBoolYES);
}

// NSUserDefaults 层：vip 相关键返回 YES，广告相关键返回 NO
static IMP gOrigBoolForKey = NULL;
static BOOL myBoolForKey(id self, SEL _cmd, NSString *key) {
    if (gOrigBoolForKey && cfgBool(@"UnlockVIP", YES) && [key isKindOfClass:[NSString class]]) {
        NSString *k = [key lowercaseString];
        if (containsAny(k, @[@"isvip", @"is_vip", @"svip", @"unionvip", @"adfree", @"ad_free", @"free_ad"])) return YES;
        if (containsAny(k, @[@"showad", @"needad", @"enablead", @"adopen", @"ad_switch"])) return NO;
    }
    if (!gOrigBoolForKey) return NO;
    return ((BOOL(*)(id, SEL, NSString*))gOrigBoolForKey)(self, _cmd, key);
}

// JSON 层：把服务端下发的 vip:false / expire_time 改掉
static IMP gOrigJSON = NULL;
static NSArray *jsonRules(void) {
    static NSArray *rules;
    if (!rules) rules = @[
        @[@"(\"is_vip\"\\s*:\\s*)false", @"$1true"],
        @[@"(\"isVip\"\\s*:\\s*)false", @"$1true"],
        @[@"(\"isVIP\"\\s*:\\s*)false", @"$1true"],
        @[@"(\"is_unionVip\"\\s*:\\s*)false", @"$1true"],
        @[@"(\"is_ad_vip\"\\s*:\\s*)false", @"$1true"],
        @[@"(\"isAdFreeSubVip\"\\s*:\\s*)false", @"$1true"],
        @[@"(\"isPublishSubVip\"\\s*:\\s*)false", @"$1true"],
        @[@"(\"isShortStroySubVip\"\\s*:\\s*)false", @"$1true"],
        @[@"(\"hasAnySubVip\"\\s*:\\s*)false", @"$1true"],
        @[@"(\"ownFreePubVipCard\"\\s*:\\s*)false", @"$1true"],
        @[@"(\"free_ad\"\\s*:\\s*)false", @"$1true"],
        @[@"(\"ad_free\"\\s*:\\s*)false", @"$1true"],
        @[@"(\"is_vip\"\\s*:\\s*)0", @"$1true"],
        @[@"(\"isVip\"\\s*:\\s*)0", @"$1true"],
        @[@"(\"expire_time\"\\s*:\\s*)\\d+", @"$14102444800"],
    ];
    static NSArray *compiled;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        NSMutableArray *a = [NSMutableArray array];
        for (NSArray *r in rules) {
            NSRegularExpression *re = [NSRegularExpression regularExpressionWithPattern:r[0] options:0 error:nil];
            if (re) [a addObject:@[re, r[1]]];
        }
        compiled = [a copy];
    });
    return compiled;
}

static NSString *jsonPatch(NSString *s) {
    BOOL hit = NO;
    for (NSArray *r in jsonRules()) {
        NSRegularExpression *re = r[0];
        if ([re numberOfMatchesInString:s options:0 range:NSMakeRange(0, s.length)] > 0) {
            s = [re stringByReplacingMatchesInString:s options:0 range:NSMakeRange(0, s.length) withTemplate:r[1]];
            hit = YES;
        }
    }
    return hit ? s : nil;
}

static id myJSON(id self, SEL _cmd, NSData *data, NSJSONReadingOptions opt, NSError **err) {
    if (!gOrigJSON) return nil;
    id r = ((id(*)(id, SEL, NSData*, NSJSONReadingOptions, NSError**))gOrigJSON)(self, _cmd, data, opt, err);
    if (!cfgBool(@"UnlockVIP", YES) || !data || data.length < 8 || data.length > 4 * 1024 * 1024) return r;
    NSString *s = [[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding];
    if (!s || (![s containsString:@"vip"] && ![s containsString:@"expire_time"])) return r;
    NSString *patched = jsonPatch(s);
    if (!patched) return r;
    NSData *nd = [patched dataUsingEncoding:NSUTF8StringEncoding];
    cleanLogOnce(@"jsonpatch", @"JSONPATCH applied (%.1f KB)", data.length / 1024.0);
    return ((id(*)(id, SEL, NSData*, NSJSONReadingOptions, NSError**))gOrigJSON)(self, _cmd, nd, opt, err);
}

static void installVipHooks(void) {
    if (!cfgBool(@"UnlockVIP", YES)) return;
    static BOOL installed = NO;
    if (installed) return;
    installed = YES;
    specificVipHooks();
    Class ud = objc_getClass("NSUserDefaults");
    if (ud) {
        Method m = class_getInstanceMethod(ud, @selector(boolForKey:));
        if (m) { gOrigBoolForKey = method_setImplementation(m, (IMP)myBoolForKey);
                 cleanLog(@"[hook] NSUserDefaults boolForKey:"); }
    }
    Class js = objc_getClass("NSJSONSerialization");
    if (js) {
        Method m = class_getClassMethod(js, @selector(JSONObjectWithData:options:error:));
        if (m) { gOrigJSON = method_setImplementation(m, (IMP)myJSON);
                 cleanLog(@"[hook] NSJSONSerialization JSONObjectWithData:options:error:"); }
    }
    int n = genericPatchNamed(YES);
    cleanLog(@"VIP install done, generic=%d", n);
}

#pragma mark - 启动

__attribute__((constructor)) static void initClean(void) {
    @autoreleasepool {
        gDocs = [NSSearchPathForDirectoriesInDomains(NSDocumentDirectory, NSUserDomainMask, YES) firstObject];
        gLogPath = [gDocs stringByAppendingPathComponent:@"Clean.log"];
        loadCfg();
        cleanLog(@"===== HongguoClean v9 start (bundle=%@) =====", [[NSBundle mainBundle] bundleIdentifier]);
        installTabHooks();
        installVipHooks();
        installCacheHooks();
        installPopupHooks();
        cleanLog(@"===== hooks installed =====");
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(9 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
            @autoreleasepool { purgeCacheDirs(); }
        });
        for (NSNumber *t in @[@10, @30, @90]) {
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)([t doubleValue] * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
                @autoreleasepool { hideMallEntries(); dumpBottomArea([NSString stringWithFormat:@"%@s", t]); }
            });
        }
        static dispatch_source_t timer;
        timer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, dispatch_get_main_queue());
        dispatch_source_set_timer(timer, dispatch_time(DISPATCH_TIME_NOW, 2 * NSEC_PER_SEC),
                                  2 * NSEC_PER_SEC, 1 * NSEC_PER_SEC);
        dispatch_source_set_event_handler(timer, ^{
            @autoreleasepool {
                static int tick = 0; tick++;
                applyMallHidden(); reflowBars();
                if (tick % 2 == 0) purgeCacheDirs();
                if (cfgBool(@"UnlockVIP", YES) && (tick < 180 ? (tick % 5 == 0) : (tick % 30 == 0)))
                    genericPatchNamed(NO);
            }
        });
        dispatch_resume(timer);
    }
}
