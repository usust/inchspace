# 应用语言与 macOS Liquid Glass

## 查找与筛选

「应用语言」递归扫描 `/Applications`、`~/Applications`、`/System/Applications` 和 `/System/Library/CoreServices/Applications`，并通过 Spotlight 补充其他位置。应用按实际路径去重，忽略应用包内的辅助程序。索引与读取权限会影响结果，也可以点击「添加应用」手动选择 `.app`。手动添加的位置在本次页面会话内保留，重新扫描时会再次读取。

列表支持按名称、应用标识和路径搜索，也可按「全部应用 / Apple 应用 / 用户应用」筛选。标识以 `com.apple.` 开头，或解析符号链接后位于系统 Applications、Library、Cryptexes 目录的应用归入 Apple 应用。此分类用于浏览，不验证代码签名。

## 保存与重启

检查器显示应用声明的语言、应用标识、路径和当前覆盖设置。选择语言后可「保存」或「保存并重启」。后者在写入并校验成功后，向选定路径的应用请求正常退出，最多等待 20 秒，然后重新打开。未运行的应用直接打开。拒绝退出或超时会保留已保存的语言设置。inchspace 本身及受限系统后台组件无法通过此入口重启。

语言覆盖通过 CFPreferences 写入当前用户、指定 bundle ID 的 `AppleLanguages`。恢复「跟随系统」会删除该键。保存失败时尝试还原先前的值。多个同标识副本共享覆盖设置，应用采用新语言的时间也取决于它自身的语言机制。

多选应用后可以设置同一语言或恢复跟随系统。批量操作会跳过未声明所选语言的应用，设置在应用下次启动时生效。

## 窗口与外观

工具栏使用系统导航标题和原生操作按钮。应用列表与语言检查器使用标准列表、表单及语义颜色。宽窗口可以并排查看列表和检查器，窄窗口通过「查看设置」打开所选应用的详情。

## 验证范围

`AppLanguageServiceTests`、`AppLanguageFilterTests` 和 `AppLanguageRestartServiceTests` 覆盖应用发现、语言枚举、偏好校验、恢复默认、来源分类及重启流程。重启用例使用注入的进程操作。

## 官方依据

- macOS 27 对侧栏、工具栏和 Liquid Glass 的原生更新。 [Modernize your AppKit app — WWDC26](https://developer.apple.com/videos/play/wwdc2026/289/)
- 优先使用标准控件和系统材质。 [Adopting Liquid Glass](https://developer.apple.com/documentation/TechnologyOverviews/adopting-liquid-glass)
- 单应用语言设置及重新打开应用。 [Change the language your Mac uses](https://support.apple.com/guide/mac-help/mh26684/mac)
- 读取精确偏好域，避免把系统语言误判为单应用设置。 [CFPreferencesCopyValue](https://developer.apple.com/documentation/corefoundation/cfpreferencescopyvalue(_:_:_:_:))
