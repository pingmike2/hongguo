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

// 日志硬上限：超过 48KB 就把文件裁到最近 24KB，绝不无限增长
#define kLogSoftCap (48 * 1024)
#define kLogKeep    (24 * 1024)
static long long gLogBytes = -1;

static void rotateLogIfNeeded(NSString *path) {
    NSFileManager *fm = [NSFileManager defaultManager];
    if (gLogBytes < 0) {
        NSDictionary *a = [fm attributesOfItemAtPath:path error:nil];
        gLogBytes = a ? [a[NSFileSize] longLongValue] : 0;
    }
    if (gLogBytes <= kLogSoftCap) return;
    NSString *all = [NSString stringWithContentsOfFile:path encoding:NSUTF8StringEncoding error:nil];
    if (!all.length) { gLogBytes = 0; return; }
    NSString *tail = all.length > kLogKeep ? [all substringFromIndex:all.length - kLogKeep] : all;
    NSRange nl = [tail rangeOfString:@"\n"];
    if (nl.location != NSNotFound && nl.location + 1 < tail.length) tail = [tail substringFromIndex:nl.location + 1];
    tail = [@"[log rotated, older lines dropped]\n" stringByAppendingString:tail];
    [tail writeToFile:path atomically:YES encoding:NSUTF8StringEncoding error:nil];
    gLogBytes = tail.length;
}

static void cleanLog(NSString *fmt, ...) {
    va_list ap; va_start(ap, fmt);
    NSString *msg = [[NSString alloc] initWithFormat:fmt arguments:ap];
    va_end(ap);
    if (!gLogPath) return;
    static NSDateFormatter *df; static dispatch_once_t once;
    dispatch_once(&once, ^{ df = [NSDateFormatter new]; df.dateFormat = @"MM-dd HH:mm:ss"; });
    NSString *line = [NSString stringWithFormat:@"[%@] %@\n", [df stringFromDate:[NSDate date]], msg];
    rotateLogIfNeeded(gLogPath);
    NSData *ld = [line dataUsingEncoding:NSUTF8StringEncoding];
    NSFileHandle *fh = [NSFileHandle fileHandleForWritingAtPath:gLogPath];
    if (!fh) { [ld writeToFile:gLogPath atomically:NO]; }
    else { [fh seekToEndOfFile]; [fh writeData:ld]; [fh closeFile]; }
    gLogBytes += (long long)ld.length;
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
static void installVipHooks(void);
static void patchVipObjectGetters(void);
static void dumpVipClasses(void);
static void patchVipNumberGetters(void);
static void installUserVipInfoHook(void);
static int genericPatchNamed(BOOL log);
static void installLayoutSwizzles(void);
static NSArray *replaceMallVCs(NSArray *vcs);
static void mySetVCsLog(id self, SEL _cmd, NSArray *vcs);
static void mySetVCsAnim2(id self, SEL _cmd, NSArray *vcs, BOOL animated);
static BOOL viewIsMallEntry(UIView *v);
static BOOL vcIsMallEntry(UIViewController *vc);
static BOOL gLoggedVCS;
static int gMallTabIndex = -1;
static int gVcCount = 0;
static const NSInteger kMallTag = 0x4D414C4C;   // 'MALL'，仅用于记住哪个格子是商城
static IMP gOrigSetVCsLog, gOrigSetVCsAnim2;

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
        @"DumpVip"              : @NO,
        @"JSONPatch"            : @NO,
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
        if (mi < 0 && gMallTabIndex >= 0 && gMallTabIndex < (int)vcs.count) mi = gMallTabIndex;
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

// 收集某个容器下所有“条目按钮”（任意类名含 Button，且有一定尺寸）
static void collectEntryButtons(UIView *v, NSMutableArray *out, int depth) {
    if (!v || depth > 4) return;
    const char *cn = class_getName([v class]);
    // 只认真按钮类（SSTabBarTextButton / UITabBarButton ...）。
    // 之前把 "Item"/"Tab" 也算进来，会把 CYLTabBar 里的 SSTabBar 本身当成按钮一起压成 62.5，
    // 于是 SSTabBar 内部的 125 等分被挤在 62.5 宽的裁切框里 —— 这就是“还是不正”的根因。
    BOOL isButton = strstr(cn, "Button") != NULL;
    BOOL isBarlike = (strstr(cn, "Bar") != NULL) && !strstr(cn, "Button");
    if (depth > 0 && isBarlike) return;          // 子层条形容器绝不当按钮，也不往里钻
    if (depth > 0 && isButton && v.frame.size.height > 10 && v.frame.size.width > 4) [out addObject:v];
    for (UIView *c in v.subviews) collectEntryButtons(c, out, depth + 1);
}

static BOOL viewIsMallEntry(UIView *v) {
    if (viewHasMallText(v)) return YES;
    for (NSString *p in cfgArray(@"MallTabClassPatterns", @[])) {
        if (![p isKindOfClass:[NSString class]] || !p.length) continue;
        NSString *cn = NSStringFromClass([v class]);
        if ([cn rangeOfString:p options:NSCaseInsensitiveSearch].location != NSNotFound) return YES;
    }
    return NO;
}

// 对一个容器内的按钮做 n 等分（n = 可见按钮数），商城按钮彻底收走
static BOOL reflowContainer(UIView *container) {
    if (!container) return NO;
    NSMutableArray *btns = [NSMutableArray array];
    collectEntryButtons(container, btns, 0);
    if (btns.count < 2 || btns.count > 10) return NO;
    CGFloat W = container.bounds.size.width;
    if (W < 120) return NO;

    // 商城槽位 = 商城 VC 在 viewControllers 里的下标（换成空 VC 后靠文字认不出）。
    // 注意：被清掉的格子 x=-1000，下一轮会排到第 0 位，所以判定必须在「动手之前」用原始坐标做，
    // 并给格子打 tag 记住，之后每轮只认 tag —— 否则会把首页误当商城。
    [btns sortUsingComparator:^NSComparisonResult(UIView *a, UIView *b) {
        CGFloat ax = (a.tag == kMallTag) ? 1e9 : a.frame.origin.x;      // 已标记的排最后，不参与定位
        CGFloat bx = (b.tag == kMallTag) ? 1e9 : b.frame.origin.x;
        if (ax < bx) return NSOrderedAscending;
        if (ax > bx) return NSOrderedDescending;
        return NSOrderedSame;
    }];
    int slot = -1;                                                     // 未标记格子的位置序
    for (UIView *b in btns) {
        if (b.tag == kMallTag) continue;
        slot++;
        BOOL byIdx = (gMallTabIndex >= 0 && slot == gMallTabIndex && (int)btns.count == gVcCount);
        if (!byIdx && !viewIsMallEntry(b)) continue;
        b.tag = kMallTag;
        CGRect f = b.frame; f.size.width = 0; f.origin.x = -1000; b.frame = f;
        b.hidden = YES; b.alpha = 0; b.userInteractionEnabled = NO;
        cleanLogOnce(@"mallebtn", @"MALLEBTN cleared slot=%d cls=%@ byIdx=%d", slot, NSStringFromClass([b class]), byIdx);
    }
    NSMutableArray *vis = [NSMutableArray array];
    for (UIView *b in btns) {
        if (b.tag == kMallTag) continue;
        if (b.hidden || b.alpha < 0.05 || b.frame.size.height < 10) continue;
        [vis addObject:b];
    }
    [vis sortUsingComparator:^NSComparisonResult(UIView *a, UIView *b) {
        CGFloat ax = a.frame.origin.x, bx = b.frame.origin.x;
        if (ax < bx) return NSOrderedAscending;
        if (ax > bx) return NSOrderedDescending;
        return NSOrderedSame;
    }];
    if (vis.count < 1) return NO;
    CGFloat nw = W / vis.count;
    BOOL changed = NO;
    for (NSUInteger i = 0; i < vis.count; i++) {
        UIView *b = vis[i];
        CGFloat wantX = i * nw;
        if (fabs(b.frame.origin.x - wantX) > 0.5 || fabs(b.frame.size.width - nw) > 0.5) {
            CGRect f = b.frame;
            f.origin.x = wantX; f.size.width = nw;
            b.frame = f;
            changed = YES;
        }
    }
    if (changed) {
        static int n = 0;
        if (n < 40) {
            n++;
            cleanLog(@"REFLOW %@ n=%lu W=%.0f -> %.1f each (#%d)",
                     NSStringFromClass([container class]), (unsigned long)vis.count, W, nw, n);
        }
    }
    return YES;
}

// 容器里还套着 tab 容器时，交给内层处理，外层不许压
static BOOL hasInnerBarContainer(UIView *v, int depth) {
    if (!v || depth > 4) return NO;
    for (UIView *c in v.subviews) {
        const char *n = class_getName([c class]);
        if (strstr(n, "Bar") && !strstr(n, "Button") && ![c isKindOfClass:[UILabel class]] && c.subviews.count >= 2) return YES;
        if (hasInnerBarContainer(c, depth + 1)) return YES;
    }
    return NO;
}

static BOOL containerLooksLikeTabBar(UIView *v) {
    if (!v) return NO;
    if (v.frame.size.height < 30 || v.frame.size.height > 140) return NO;
    if (v.frame.size.width < 250) return NO;
    NSString *cn = NSStringFromClass([v class]);
    if (!([cn containsString:@"TabBar"] || [cn containsString:@"Tabbar"])) return NO;
    if (hasInnerBarContainer(v, 0)) return NO;   // 交给内层，外层不许压
    return YES;
}

// 全窗口扫描：任何“看起来是 tab 条”的容器都重排
static void reflowAllIn(UIView *v, int depth) {
    if (!v || depth > 30) return;
    if (containerLooksLikeTabBar(v)) reflowContainer(v);
    for (UIView *c in v.subviews) reflowAllIn(c, depth + 1);
}

static void reflowAll(void) {
    UIApplication *app = [UIApplication sharedApplication];
    NSMutableArray *wins = [NSMutableArray array];
    for (UIWindow *w in app.windows) [wins addObject:w];
    if (app.keyWindow && ![wins containsObject:app.keyWindow]) [wins addObject:app.keyWindow];
    for (UIWindow *w in wins) reflowAllIn(w, 0);
}

// 商城源头阻断：系统下发几个 VC 就收几个（数量不变，索引字典不会越界），
// 但把商城那个就地替换成空 VC —— 商城页面根本不会被创建，也就没有下发了。
// VC 版判定：绝不能拿 UIViewController 当 UIView 用（会 unrecognized selector 崩）
static BOOL vcIsMallEntry(UIViewController *vc) {
    if (!vc) return NO;
    NSString *cn = NSStringFromClass([vc class]);
    for (NSString *p in cfgArray(@"MallTabClassPatterns", @[])) {
        if (![p isKindOfClass:[NSString class]] || !p.length) continue;
        if ([cn rangeOfString:p options:NSCaseInsensitiveSearch].location != NSNotFound) return YES;
    }
    NSString *t = vc.title;
    for (NSString *m in cfgArray(@"MallTabTitles", @[])) {
        if ([m isKindOfClass:[NSString class]] && t && [t containsString:m]) return YES;
    }
    return NO;
}

static NSArray *replaceMallVCs(NSArray *vcs) {
    if (!cfgBool(@"RemoveMallTab", YES) || ![vcs isKindOfClass:[NSArray class]] || vcs.count < 2) return vcs;
    NSMutableArray *m = nil;
    if (!gLoggedVCS) { gLoggedVCS = YES;
        NSMutableArray *names = [NSMutableArray array];
        for (id v in vcs) [names addObject:NSStringFromClass([v class])];
        gVcCount = (int)vcs.count;
        cleanLog(@"VCSET n=%lu %@", (unsigned long)vcs.count, [names componentsJoinedByString:@" | "]);
    }
    for (NSUInteger i = 0; i < vcs.count; i++) {
        id v = vcs[i];
        if (![v isKindOfClass:[UIViewController class]]) continue;
        if (!vcIsMallEntry((UIViewController *)v)) continue;
        if (!m) m = [NSMutableArray arrayWithArray:vcs];
        UIViewController *blank = [[UIViewController alloc] init];
        blank.view.backgroundColor = [UIColor blackColor];
        [m replaceObjectAtIndex:i withObject:blank];
        gMallTabIndex = (int)i;
        cleanLog(@"MALLSRC vc[%lu]=%@ -> 空VC(数量仍=%lu)", (unsigned long)i,
                 NSStringFromClass([v class]), (unsigned long)vcs.count);
    }
    return m ?: vcs;
}

static void mySetVCsLog(id self, SEL _cmd, NSArray *vcs) {
    NSArray *use = replaceMallVCs(vcs);
    if (gOrigSetVCsLog) ((void (*)(id, SEL, NSArray *))gOrigSetVCsLog)(self, _cmd, use);
}

static void mySetVCsAnim2(id self, SEL _cmd, NSArray *vcs, BOOL animated) {
    NSArray *use = replaceMallVCs(vcs);
    if (gOrigSetVCsAnim2) ((void (*)(id, SEL, NSArray *, BOOL))gOrigSetVCsAnim2)(self, _cmd, use, animated);
}

static void reflowBars(void) {
    if (gInLayout) return;
    if (gInReflow) return;
    gInReflow = YES;
    reflowAll();
    gInReflow = NO;
}

// —— 对“拥有这些按钮的那个视图类”动态挂 layoutSubviews，布局一结束就立刻重排 ——
static NSMutableDictionary *gLayoutOrig = nil;

static void myLayoutSwizzle(id self, SEL _cmd) {
    NSString *cn = NSStringFromClass([self class]);
    NSValue *v = gLayoutOrig[cn];
    if (v) ((void(*)(id, SEL))[v pointerValue])(self, _cmd);
    if (gInReflow || gInLayout) return;
    gInReflow = YES;
    reflowContainer((UIView *)self);
    gInReflow = NO;
}

static void swizzleLayoutOf(Class c) {
    if (!c) return;
    NSString *cn = NSStringFromClass(c);
    if ([cn hasPrefix:@"UI"] || [cn hasPrefix:@"NS"] || [cn hasPrefix:@"_UI"]) return;
    if (!gLayoutOrig) gLayoutOrig = [NSMutableDictionary dictionary];
    if (gLayoutOrig[cn]) return;
    unsigned int mc = 0;
    Method *ms = class_copyMethodList(c, &mc);
    Method hit = NULL;
    SEL ls = @selector(layoutSubviews);
    for (unsigned int i = 0; i < mc; i++)
        if (method_getName(ms[i]) == ls) { hit = ms[i]; break; }
    if (ms) free(ms);
    if (!hit) return;                       // 没自己实现布局就不碰，免得改到 UIView
    IMP o = method_getImplementation(hit);
    gLayoutOrig[cn] = [NSValue valueWithPointer:o];
    method_setImplementation(hit, (IMP)myLayoutSwizzle);
    cleanLog(@"[layoutswz] %@ layoutSubviews", cn);
}

// 给每个 tab 条容器及其父类挂布局钩子
static void installLayoutSwizzles(void) {
    for (UIWindow *w in [UIApplication sharedApplication].windows) {
        NSMutableArray *stack = [NSMutableArray arrayWithObject:w];
        int guard = 0;
        while (stack.count && guard++ < 4000) {
            UIView *v = stack.lastObject; [stack removeLastObject];
            if (containerLooksLikeTabBar(v)) {
                swizzleLayoutOf([v class]);
                if (v.superview) swizzleLayoutOf([v.superview class]);
            }
            for (UIView *c in v.subviews) [stack addObject:c];
        }
    }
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
static IMP gOrigSetVCsAnim2 = NULL;

static void installTabHooks(void) {
    // 真类是 UITabBar（日志里按钮 cls=UITabBarButton），SSTabBar 只是子类或无实体
    const char *barCls[] = {"SSTabBar", "UITabBar"};
    for (int i = 0; i < 2; i++) swizzleLayoutOf(objc_getClass(barCls[i]));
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
                  cleanLog(@"[hook] SSTabBarController setViewControllers: (商城VC就地替换)"); }
        Method m3 = class_getInstanceMethod(stc, @selector(setViewControllers:animated:));
        if (m3 && !gOrigSetVCsAnim2) { gOrigSetVCsAnim2 = method_setImplementation(m3, (IMP)mySetVCsAnim2);
                  cleanLog(@"[hook] SSTabBarController setViewControllers:animated:"); }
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

// 只对主 App image 里的类动手，绝不碰系统类。
// 逐个 class_getImageName 会把启动拖死(实测触发 launch watchdog 0x8BADF00D)，
// 这里一次拿到整个 image 的类名表做缓存。
static NSSet *gAppSet = nil;
static NSArray *gAppNames = nil;

static void ensureAppClasses(void) {
    if (gAppSet) return;
    Class probe = objc_getClass("SSUser");
    if (!probe) probe = objc_getClass("UIApplication");
    const char *img = probe ? class_getImageName(probe) : NULL;
    NSMutableArray *r = [NSMutableArray array];
    if (img) {
        unsigned int cnt = 0;
        const char **names = objc_copyClassNamesForImage(img, &cnt);
        for (unsigned int i = 0; names && i < cnt; i++)
            if (names[i]) [r addObject:[NSString stringWithUTF8String:names[i]]];
        if (names) free(names);
    }
    gAppNames = [r copy];
    gAppSet = [NSSet setWithArray:r];
    cleanLog(@"APPCLS n=%lu", (unsigned long)r.count);
}

// 红果内嵌番茄小说阅读 SDK；对它做 VIP 改写会触发“番茄小说会员”弹提示，直接隔离
static BOOL classNameIsReaderModule(NSString *cn) {
    // 红果内嵌了番茄阅读 / 抖音直播 / 微信音乐等 SDK，各有自己的会员体系。
    // 把它们的 vip getter 掰成 YES 就会弹各自的会员提示（“番茄小说会员”弹窗的来源）。
    // 只改红果自家的 SS* 类，其余一律不碰。
    if (!cn.length) return YES;
    if (![cn hasPrefix:@"SS"]) return YES;                      // 非 SS 前缀 = 内嵌 SDK
    static NSSet *skip;
    if (!skip) skip = [NSSet setWithArray:@[@"SSAudio", @"SSMVIPPrivilege", @"SSVIPPrivilege",
                                            @"SSVIPEntrance", @"SSVipEntrance", @"SSVipFloat",
                                            @"SSBizVip", @"SSCommunitySub", @"SSCategorySub",
                                            @"SSCustomSearchSub", @"SSCyberStudioMember"]];
    for (NSString *k in skip) if ([cn hasPrefix:k]) return YES;
    return NO;
}

static BOOL classIsInApp(Class c) {
    if (!c) return NO;
    ensureAppClasses();
    return [gAppSet containsObject:NSStringFromClass(c)];
}

static int genericPatchNamed(BOOL log) {
    ensureAppClasses();
    int hooked = 0;
    for (NSString *cname in gAppNames) {
        if ([cname hasPrefix:@"Clean"] || [cname containsString:@"KAlert"]) continue;
        if (classNameIsReaderModule(cname)) continue;
        Class c = objc_getClass(cname.UTF8String);
        if (!c) continue;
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
            // 只认精确名单。之前子串匹配（“hasany”“svip”）会命中阅读/直播 SDK 的入口方法
            static NSSet *yesSet, *noSet;
            if (!yesSet) {
                yesSet = [NSSet setWithArray:@[@"isvip", @"is_vip", @"isvipmember", @"isvipvalid", @"nowisvip",
                                              @"hasanyvip", @"hasanysubvip", @"isunionvip", @"isadvip",
                                              @"isvipuser", @"isadfreebyvip", @"hasuservipinfo", @"ownfreepubvipcard",
                                              @"ispublisvip", @"nowispublisvip"]];
                noSet  = [NSSet setWithArray:@[@"ismodeldisable", @"shouldshowad", @"canshowad", @"isadshow",
                                              @"shouldrequestad", @"needshowad", @"isplayad"]];
            }
            BOOL wantYes = [yesSet containsObject:low];
            BOOL wantNo  = [noSet  containsObject:low];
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
    // SSUser 上真实存在的 BOOL 状态源（“我的”页会员入口就看这些）
    static const char *userYes[] = {"nowIsVip", "hasAnyVip", "hasAnySubVip", "hasUserVipInfo", "isPublisVip",
                                    "nowIsPublisVip", "isVipMember", "isVipValid", "isVipUser", NULL};
    Class u = objc_getClass("SSUser");
    for (int k = 0; u && userYes[k]; k++) {
        Method um = class_getInstanceMethod(u, sel_registerName(userYes[k]));
        if (!um) continue;
        const char *enc = method_getTypeEncoding(um);
        if (enc && enc[0] == 'B') {
            method_setImplementation(um, (IMP)impRetYES2);
            cleanLog(@"VIPSTATE SSUser.%s -> YES", userYes[k]);
        }
    }
    // “我的”页 tab 上的会员感知提示（气泡/感知卡）直接掐掉
    Class pc = objc_getClass("SSMyUser637ViewController");
    Method pm = pc ? class_getInstanceMethod(pc, sel_registerName("tryShowMyTabisVipPerception")) : nil;
    if (pm) method_setImplementation(pm, (IMP)impRetVoid);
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
        if (containsAny(k, @[@"isvip", @"is_vip", @"unionvip"])) return YES;
        if (containsAny(k, @[@"showad", @"needad", @"enablead"])) return NO;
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
    if (!cfgBool(@"JSONPatch", NO) || !cfgBool(@"UnlockVIP", YES) || !data || data.length < 8 || data.length > 4 * 1024 * 1024) return r;
    NSString *s = [[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding];
    if (!s || (![s containsString:@"vip"] && ![s containsString:@"expire_time"])) return r;
    NSString *patched = jsonPatch(s);
    if (!patched) return r;
    cleanLogOnce(@"jsonkeys", @"JSONPATCH %@ keys hit", @"vip");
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
    // 全量扫描很贵，绝不能留在启动构造期(会触发 launch watchdog 0x8BADF00D)
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
        @autoreleasepool {
            ensureAppClasses();
            patchVipObjectGetters();
            patchVipNumberGetters();
            installUserVipInfoHook();
            int n = genericPatchNamed(YES);
            cleanLog(@"VIP install done, generic=%d", n);
            if (cfgBool(@"DumpVip", NO)) dumpVipClasses();
        }
    });
}


#pragma mark - 4b. VIP 强化：整数/对象 getter + 运行时类型清单

// 万能哑对象：任何 selector 都接得住，按名字猜返回值
@interface CleanDummy : NSObject
+ (instancetype)shared;
@end
@implementation CleanDummy
+ (instancetype)shared {
    static CleanDummy *d; static dispatch_once_t once;
    dispatch_once(&once, ^{ d = [CleanDummy new]; });
    return d;
}
// v14 崩溃根因：respondsToSelector 一律 YES + forwardInvocation 把「类对象」当实例返回，
// App 拿去 objc_retain 直接 SIGSEGV。哑对象不许万能转发，只做「非 nil 占位」。
- (BOOL)respondsToSelector:(SEL)s { return NO; }
- (NSMethodSignature *)methodSignatureForSelector:(SEL)s { return nil; }
- (void)forwardInvocation:(NSInvocation *)inv { }
- (NSUInteger)count { return 0; }
- (NSString *)description { return @"<CleanPlaceholder>"; }
@end

// 名字带 vip 的对象 getter：nil 时给个哑对象，免得 UI 直接短路
static NSMutableDictionary *gOrigObjGetters = nil;
static id myVipObjGetter(id self, SEL _cmd) {
    NSString *key = [NSString stringWithFormat:@"%@-%@", NSStringFromClass(object_getClass(self)), NSStringFromSelector(_cmd)];
    NSValue *v = gOrigObjGetters[key];
    id r = v ? ((id(*)(id, SEL))[v pointerValue])(self, _cmd) : nil;
    if (!r) {
        return nil;
    }
    return r;
}

static void patchVipObjectGetters(void) {
    if (!gOrigObjGetters) gOrigObjGetters = [NSMutableDictionary dictionary];
    ensureAppClasses();
    int hooked = 0;
    for (NSString *cname in gAppNames) {
        NSString *lcn = [cname lowercaseString];
        if ([lcn rangeOfString:@"user"].location == NSNotFound &&
            [lcn rangeOfString:@"account"].location == NSNotFound) continue;
        if (classNameIsReaderModule(cname)) continue;
        Class c = objc_getClass(cname.UTF8String);
        if (!c) continue;
        unsigned int mc = 0;
        Method *ms = class_copyMethodList(c, &mc);
        if (!ms) continue;
        for (unsigned int k = 0; k < mc; k++) {
            SEL sel = method_getName(ms[k]);
            const char *sn = sel_getName(sel);
            if (!sn || strchr(sn, ':')) continue;
            if (!strcasestr(sn, "vip")) continue;
            // 只碰「用户/账号模型」上的 vip 对象属性，且限定白名单，避免把 view 类也喂哑对象
            NSString *lsn = [[NSString stringWithUTF8String:sn] lowercaseString];
            NSArray *wl = @[@"vipinfo", @"vip_info", @"vipmodel", @"vipuserinfo", @"vipentity",
                            @"vipdata", @"vip_status_model", @"vipcardinfo", @"vipprofileshow",
                            @"vipinfolist", @"vipbadge", @"viptag"];
            if (![lsn isEqualToString:@"vipinfo"]) continue;
            const char *enc = method_getTypeEncoding(ms[k]);
            if (!enc || enc[0] != '@' || enc[1] == '?') continue;
            NSString *key = [NSString stringWithFormat:@"%@-%s", NSStringFromClass(c), sn];
            if (gOrigObjGetters[key]) continue;
            IMP o = method_getImplementation(ms[k]);
            if (o == (IMP)myVipObjGetter) continue;
            gOrigObjGetters[key] = [NSValue valueWithPointer:o];
            method_setImplementation(ms[k], (IMP)myVipObjGetter);
            if (++hooked <= 20) cleanLog(@"VIPOBJ hook -[%@ %s]", NSStringFromClass(c), sn);
        }
        free(ms);
    }
    cleanLog(@"VIPOBJ total=%d", hooked);
}

// 运行时把名字带 vip 的类和方法全列出来（只读，不调用）
static void dumpVipClasses(void) {
    ensureAppClasses();
    int lines = 0;
    NSArray *first = @[@"SSUserVipInfo", @"SSMyUserViewVipModel", @"SSMyUserVipCategoryCellModel", @"SSUser"];
    NSSet *firstSet = [NSSet setWithArray:first];
    NSMutableArray *order = [NSMutableArray arrayWithArray:first];
    for (NSString *n in gAppNames) if (![firstSet containsObject:n]) [order addObject:n];
    for (NSString *cn in order) {
        if (lines >= 400) break;
        Class c = objc_getClass(cn.UTF8String);
        if (!c) continue;
        BOOL wantVip = ([cn.lowercaseString rangeOfString:@"vip"].location != NSNotFound);
        BOOL wantUser = ([cn isEqualToString:@"SSUser"] || [cn isEqualToString:@"SSAccountInfo"] ||
                         [cn isEqualToString:@"SSUserVipInfo"] || [cn hasPrefix:@"SSMyUser"]);
        if (!wantVip && !wantUser) continue;
        cleanLog(@"VIPCLS %@", cn); lines++;
        unsigned int mc = 0;
        Method *ms = class_copyMethodList(c, &mc);
        for (unsigned int k = 0; k < mc && lines < 400; k++) {
            const char *sn = sel_getName(method_getName(ms[k]));
            const char *enc = method_getTypeEncoding(ms[k]);
            if (!sn || strchr(sn, ':')) continue;
            cleanLog(@"   .%s  %s", sn, enc ?: ""); lines++;
        }
        if (ms) free(ms);
    }
    cleanLog(@"VIPCLS dump end (%d lines)", lines);
}

// —— 4c. 红果真实 VIP 模型：SSVipInfo 的 isVip/expireTime 都是 NSNumber 对象，不是 BOOL ——
static NSMutableArray *gVipNumHooks = nil;

static id myVipNumGetter(id self, SEL _cmd) {
    NSString *cls = NSStringFromClass(object_getClass(self));
    NSString *sel = NSStringFromSelector(_cmd);
    NSMutableDictionary *m = gVipNumHooks[1];
    IMP o = (IMP)[m[[NSString stringWithFormat:@"%@-%@", cls, sel]] pointerValue];
    id r = o ? ((id(*)(id, SEL))o)(self, _cmd) : nil;
    const char *n = sel_getName(_cmd);
    BOOL isTime = (strcasestr(n, "expire") || strcasestr(n, "lefttime"));
    // 按原返回值类型给，别把 NSString "0" 换成 NSNumber —— 上层若用 isEqualToString: 会直接崩
    if ([r isKindOfClass:[NSString class]]) return isTime ? @"4102444800" : @"1";
    if ([r isKindOfClass:[NSNumber class]] && isTime && [r longLongValue] > 4102444800LL) return r;
    return isTime ? @4102444800LL : @YES;
}

static void patchVipNumberGetters(void) {
    static BOOL done = NO;
    if (done) return;
    done = YES;
    if (!gVipNumHooks) gVipNumHooks = [NSMutableArray arrayWithObjects:[NSMutableSet set], [NSMutableDictionary dictionary], nil];
    NSMutableSet *seen = gVipNumHooks[0];
    NSMutableDictionary *orig = gVipNumHooks[1];
    NSArray *names = @[@"isVip", @"is_vip", @"isUnionVip", @"isAdVip", @"isAdFreeVip", @"isAdFreeSubVip",
                       @"isVipValid", @"isVipMember", @"expireTime", @"expire_time", @"leftTime"];
    int n = objc_getClassList(NULL, 0);
    if (n <= 0) return;
    Class *cs = (Class *)malloc(sizeof(Class) * n);
    n = objc_getClassList(cs, n);
    int hooked = 0;
    for (int i = 0; i < n; i++) {
        Class c = cs[i];
        if (!classIsInApp(c)) continue;
        NSString *cn = NSStringFromClass(c);
        BOOL wantVip = ([cn.lowercaseString rangeOfString:@"vip"].location != NSNotFound);
        if (classNameIsReaderModule(cn)) continue;
        if (!(wantVip || [cn isEqualToString:@"SSUser"] || [cn isEqualToString:@"SSAccountInfo"])) continue;
        for (NSString *sn in names) {
            Method m = class_getInstanceMethod(c, NSSelectorFromString(sn));
            if (!m) continue;
            const char *enc = method_getTypeEncoding(m);
            if (!enc || enc[0] != '@') continue;
            NSString *key = [NSString stringWithFormat:@"%@-%@", cn, sn];
            if ([seen containsObject:key]) continue;
            IMP cur = method_getImplementation(m);
            if (cur == (IMP)myVipNumGetter) { [seen addObject:key]; continue; }
            orig[key] = [NSValue valueWithPointer:cur];
            [seen addObject:key];
            method_setImplementation(m, (IMP)myVipNumGetter);
            if (++hooked <= 20) cleanLog(@"VIPNUM -[%@ %@] -> YES/2100", cn, sn);
        }
    }
    cleanLog(@"VIPNUM total=%d", hooked);
}

// SSUser.vipInfo 为 nil 时，造一个真的 SSVipInfo 出来（KVC 塞值），UI 才认
static IMP gOrigUserVipInfo = NULL;
static id myUserVipInfo(id self, SEL _cmd) {
    id r = gOrigUserVipInfo ? ((id(*)(id, SEL))gOrigUserVipInfo)(self, _cmd) : nil;
    cleanLogOnce(@"vipinfo-state",
                 @"VIPOBJ SSUser.vipInfo -> %@ (isNil=%d)",
                 r ? NSStringFromClass([r class]) : @"nil", r == nil);
    if (r) return r;
    Class vc = objc_getClass("SSVipInfo");
    if (!vc) return nil;
    static id fake = nil;
    if (!fake) {
        @try {
            fake = [vc new];
            [fake setValue:@YES forKey:@"isVip"];
            [fake setValue:@YES forKey:@"isUnionVip"];
            [fake setValue:@YES forKey:@"isAdVip"];
            [fake setValue:@YES forKey:@"continueMonthBuy"];
            [fake setValue:@YES forKey:@"autoRenew"];
            [fake setValue:@4102444800LL forKey:@"expireTime"];
            [fake setValue:@8640000LL forKey:@"leftTime"];
            [fake setValue:@1 forKey:@"subType"];
            [fake setValue:@1 forKey:@"renewType"];
            cleanLog(@"VIPFAKE SSVipInfo built ok");
        } @catch (NSException *e) {
            cleanLog(@"VIPFAKE KVC failed: %@", e.reason);
            fake = nil;
        }
    }
    return fake;
}

static void installUserVipInfoHook(void) {
    Class u = objc_getClass("SSUser");
    if (!u) return;
    Method m = class_getInstanceMethod(u, NSSelectorFromString(@"vipInfo"));
    if (!m) return;
    IMP cur = method_getImplementation(m);
    if (cur == (IMP)myUserVipInfo) return;
    gOrigUserVipInfo = method_setImplementation(m, (IMP)myUserVipInfo);
    cleanLog(@"[hook] SSUser vipInfo -> 造 SSVipInfo");
}

#pragma mark - 启动

__attribute__((constructor)) static void initClean(void) {
    @autoreleasepool {
        gDocs = [NSSearchPathForDirectoriesInDomains(NSDocumentDirectory, NSUserDomainMask, YES) firstObject];
        gLogPath = [gDocs stringByAppendingPathComponent:@"Clean.log"];
        loadCfg();
        cleanLog(@"===== HongguoClean v15 start (bundle=%@) =====", [[NSBundle mainBundle] bundleIdentifier]);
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
                if (tick % 4 == 0) installLayoutSwizzles();
                if (cfgBool(@"UnlockVIP", YES) && (tick < 180 ? (tick % 5 == 0) : (tick % 30 == 0))) {
                    dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{ @autoreleasepool {
                        genericPatchNamed(NO);
                        patchVipObjectGetters();
                        patchVipNumberGetters();
                    }});
                }
            }
        });
        dispatch_resume(timer);
    }
}
