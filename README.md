# hongguo

红果短剧 iOS 7.3.5 精简版 IPA（自用）。

Release `7.35` 是原始包，Release `7.35-clean` 是打补丁后的包，由 GitHub Actions 从原始包自动注入 `Clean.dylib` 生成，不使用任何服务器。

## 做了什么

`src/Clean.m` 编译成 `Clean.dylib`，注入到主二进制（追加 `LC_LOAD_DYLIB`，不破坏原有 load command 布局）：

1. **底部「商场」入口移除** — hook `UITabBarController` 的 `setViewControllers:` / `setViewControllers:animated:`，按类名和 tab 标题双重匹配过滤掉商城/购物类控制器。过滤在 `setViewControllers` 这一层做，所以不管商城 tab 是本地配置还是服务端下发都拦得住。
2. **不往手机里写播放缓存** — hook `VePlayerSettingManager` 的 `getSettingValueWithKey:`，把 cache/preload 类配置读出来直接归零；再对运行期所有含 `VideoEngine` / `PlayerStrategy` / `VideoCache` / `PlayerSetting` / `MDLStrategy` 的类强制 `setDiskCacheEnabled:NO`、`setEnablePreload:NO`、`setPreloadSize:0`；`NSURLCache` 磁盘容量置 0。
3. **弹窗拦截** — hook `UIViewController presentViewController:animated:completion:`，类名命中 `SplashAd` / `Interstitial` / `RewardAd` / `BDInstallPopup` / `InstallPop` / `UpdatePop` / `GuidePop` / `UpgradePop` 的直接不弹；另外把 `SSSplashAdService`、`SSReadingAdSplashService` 的开屏判定强制返回 NO。

## 调试

首次启动会在 App 的 `Documents/Clean.plist` 生成默认配置（`UIFileSharingEnabled` 已打开，可用「文件」App 直接改），`Documents/Clean.log` 记录所有 hook 命中和被移除的 tab、被拦截的弹窗类名。

```plist
RemoveMallTab        <true/>   # 关掉就恢复商城 tab
MallTabTitles        <array><string>商场</string><string>商城</string><string>购物</string></array>
MallTabClassPatterns <array><string>IESEC</string><string>ShopTab</string>…</array>
DisableVideoCache    <true/>
BlockAds             <true/>
DumpTabBar           <true/>   # 每次设置 tab 都写日志，方便看真实类名
```

如果装了之后底部还有商城，把 `Clean.log` 里 `TAB(...)` 那几行发出来，按真实类名/标题加进配置就行，不用重新打包。

## 构建

推 `src/` 或 `tools/` 到 `main` 会自动跑 Actions；也可以手动 `workflow_dispatch`。产物传到 `7.35-clean` Release。

本地复现：

```bash
SDK=$(xcrun --sdk iphoneos --show-sdk-path)
xcrun --sdk iphoneos clang -arch arm64 -miphoneos-version-min=14.0 -fobjc-arc -O2 \
  -dynamiclib -framework Foundation -framework UIKit \
  -install_name @executable_path/Frameworks/Clean.dylib -o Clean.dylib src/Clean.m
unzip -q _7.3.5.ipa -d work
cp Clean.dylib work/Payload/Eggplant.app/Frameworks/
python3 tools/inject.py work/Payload/Eggplant.app/Eggplant @executable_path/Frameworks/Clean.dylib
( cd work && zip -q -r -1 -y ../clean.ipa Payload )
```
