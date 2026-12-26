# MuseMulti（自用 iOS 多账号）

每个账号一个独立的 `WKWebsiteDataStore`（iOS 17+），登录态、Cookie、localStorage 互不干扰。底部胶囊切号，右上角菜单可重命名/删除账号，下拉刷新，左滑右滑前进后退。默认建 4 个账号，点 + 可继续加。

按 2026-12-24 定版的功能表分期做（要 1 切号、2 额度、3 智能切号、6 群聊、7 @点名/媒体、8 群发；其余不要）：

- **一期（本包）**：1 切号 + 2 额度（底部胶囊显示每账号剩余额度，菜单「额度详情」看重置时间与额外额度，仪表盘按钮手动刷新）+ 3 智能切号（闪电按钮切到额度最高的账号，菜单可开「按额度排序」）。
- **二期（待做）**：6 群聊、7 @点名/媒体、8 群发，需协议直连，调研中。

额度查询走 muse.ai 网页自身的订阅接口（非官方 API），用各账号自己的登录 Cookie 请求，标识失效时自动重新发现；打开 App 与手动刷新时查询，登录后自动补查，不后台狂刷。

## 在 Mac 上编译安装

1. Mac 装 Xcode（App Store 免费，体积较大，提前下好）。
2. 解压后双击 `MuseMulti.swiftpm`，用 Xcode 打开。
3. iPhone 用数据线连 Mac，解锁并点「信任此电脑」。iPhone 需 iOS 17 或更新。
4. Xcode 顶部运行目标选你的 iPhone。
5. 左侧点项目根节点 → 选中 AppModule target → Signing & Capabilities → Team 选你的 Apple ID（没有就点 Add Account 登录添加）。Bundle Identifier 若报冲突，把 `com.zhangxingyu.musemulti` 改成别的唯一字符串（在 Package.swift 里改）。
6. 点左上角运行按钮（▶），等编译装好。
7. iPhone 上若提示不受信任：设置 → 通用 → VPN 与设备管理 → 点你的 Apple ID → 信任。
8. 打开 MuseMulti，逐个账号登录即可。账号名在右上角菜单里改。

## 注意

- 免费 Apple ID 签名 7 天过期，到期 App 打不开，连 Mac 重新点一次运行即可，登录数据不丢。
- 免费签名同时最多 3 个自签 App。
- 主界面是 muse.ai 网页版套壳，功能与网页版一致；额度为非官方接口查询，muse.ai 改版时可能暂时查不到，胶囊会显示「查询失败」，不影响切号使用。
- 登录走 muse.ai 官方页面，密码不经过本 App 代码；代码就两个 Swift 文件，可自行检查。
- 登录方式限制（WKWebView 通病）：Google 一键登录会被 Google 以 disallowed_useragent 拦截；通行密钥（Passkey）只能用于 App 已关联的域名，本 App 关联不了 muse.ai/meta.com，大概率也用不了。每个账号请用邮箱验证码或账号密码登录；装好后先拿一个账号试登录，确认能进再登其余账号。

## 二期探针

账号页右上角菜单 →「协议探针」：选已登录小号发送测试文本，日志显示凭据链、Noise 握手、订阅与回复增量。协议为逆向实现（参考叠号开源项目，Apache-2.0），未实测前不保证可用。
