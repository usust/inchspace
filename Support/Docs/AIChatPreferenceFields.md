# 智能助手可管理的应用偏好

在「智能助手」中可以直接说“把启动台改为每页 4 行、每行 6 列，终端字号调成 15，桌宠气泡停留 10 秒”。开启自动管理后，这四项可在同一次修改中完成。已打开的终端会更新字号，桌宠即使收起也能保存气泡设置。说“撤销刚才的修改”会恢复本次实际改变且此后没有再改过的常规字段。

本页列出 `AIChatPreferenceFields` 注册的偏好。模型服务、任务、工作区、服务器、同步计划等资源配置另见[工具目录](AIChatToolCatalog.md)。用 `find_settings` 按模块或关键词查询当前版本实际支持的字段和取值，用 `read_settings` 读取、`update_settings` 写入。下面的字段名仅用于核对接口，日常提问不需要记住。

- **常规**表示开启自动管理后可直接读写。`undo_settings` 仅保留当前对话最近一批可逆修改，退出应用后不再保留。撤销只恢复设置值，无法找回已经丢弃的通知、历史输出或其他运行状态。
- **需确认**表示写入前会说明影响。同批已知风险可一起确认。这些字段不参与自动撤销，可以再次明确要求修改。macOS 对日历、文件夹、自动化等权限的系统提示仍然有效。
- **仅本机**表示模型只能收到状态摘要，配置原文留在本机。用户自己写进提问的内容仍会随消息发送给所选服务。
- 除自动更新外，下表字段都支持 `reset: true` 恢复应用初始值。涉及风险的重置也需确认。旧值不受支持、正在拖动、注册快捷键失败或业务模块拒绝保存时，不会报告修改成功。

「网络状态」提供 `shortcuts.toolNetworkHealth` 快捷键和 `petAlerts.networkHealth` 桌宠提醒开关。两项都不会启动请求。检测地址、自动监测、检测间隔和超时时间由你在[网络状态](NetworkHealth.md)页配置。

[Mac 互联](MacLink.md) 的快捷键 `shortcuts.toolMacLink` 只打开工具页面。你在本机开启「我的 Mac」后，寸空间会通过同一 Apple 账户的 iCloud 云盘自动发现其他已开启的 Mac。互联开关、账户信息、设备列表、文件夹授权、私有中继配置和远程协助授权均不属于智能助手可管理的偏好。

## 通用、启动台和布局

以下项目均属常规偏好。

| 字段 | 取值和约束 | 保存入口及生效时机 |
| --- | --- | --- |
| `launchpad.rows`、`launchpad.columns` | 每页 2–6 行，每行 3–8 列，默认 4 行 6 列 | `LaunchpadRepository.setLayout` 重新分页，`saveEdit` 立即保存。拖动中或本地数据不可读时拒绝写入，保存失败恢复原布局 |
| `window.hidesAfterOpen`、`window.shortcutOpensLaunchpad` | 开关，均默认开启 | `AppVisibilityController` 和 `AppWindowPreferences`，下次打开项目或按快捷键时生效 |
| `window.showsDockIcon`、`window.showsMenuBarIcon` | 开关，均默认开启 | `AppVisibilityController` 立即应用。全局快捷键不可用时保留唤回窗口的入口 |
| `window.position` | `lastPosition`、`screenCenter`、`nearPointer` | 下次创建主窗口时生效 |
| `shortcuts.global`、`shortcuts.capture`、`shortcuts.selection` | 唤起、截图翻译、划词翻译。默认分别为 `opt+space`、`ctrl+opt+s`、`ctrl+opt+d` | `AppVisibilityController`、`ScreenTranslationController` 重新注册并保存 |
| `shortcuts.search`、`shortcuts.quickVault`、`shortcuts.tool…` | 全局搜索、密码库快速查询、各工具。`none` 移除。`shortcuts.toolRunner` 指运行中心，`shortcuts.toolDirectoryComparison` 指本机目录对比，`shortcuts.toolPdfPageSizes` 指 PDF 页面尺寸检查，`shortcuts.toolFileEncoding` 指文本文件编码检查，`shortcuts.toolQrCodeReader` 指图片二维码读取器，`shortcuts.toolImageMetadata` 指图片元数据检查，`shortcuts.toolWorkdays` 指工作日计算器，`shortcuts.toolTransferEstimate` 指传输用时估算 | `ToolShortcuts.assign` 或 `clear`，只变更快捷键，不触发对应动作 |
| `sidebar.pinnedTools` | 完整有序工具 ID 列表，用英文逗号分隔。`none` 清空。拒绝重复项、未知页面和固定导航入口 | `PinnedTools` 与侧栏共用存储，立即同步 |
| `sidebar.chatHistoryVisible` | 开关，默认开启 | 与 AI 对话共用 `aiChat.historyVisible`。宽窗口直接生效，窄窗口仍按浮层交互 |
| `overview.showFavorites` | 开关，默认关闭 | 总览工具区切换收藏或最近使用 |
| `overview.order` | `summary,activity,projects,shortcuts,connections,runner,resources` 的完整排列 | `OverviewModules` 立即同步顺序，保留隐藏状态 |
| `overview.showSummary`、`showActivity`、`showProjects`、`showShortcuts`、`showConnections`、`showRunner`、`showResources` | 均以 `overview.` 开头，开关，至少保留一个可见模块 | 同一份总览布局中更新可见性，保留当前顺序 |
| `archive.browserLayout` | `list` 或 `icons` | `ArchiveViewModel.browserLayout` 立即更新浏览方式，不启用监听或整理 |

快捷键按 `ctrl`、`opt`、`shift`、`cmd` 顺序选择修饰键，加小写主键名，如 `ctrl+opt+r`。至少包含 `ctrl`、`opt`、`cmd` 中的一项。支持常用 ANSI 字母、数字、标点、方向键、空格、回车、制表、删除、翻页、Home、End 和 F1–F20。已占用组合、内置菜单快捷键和无法识别的物理键不会被替换为猜测值。

## 终端

字段均以 `terminal.` 开头，复用 `TerminalPreferences`。外观和回滚缓冲区由 `TerminalManager.applyPreferences()` 同步到现有标签与分屏，设置窗口关闭时同样生效。

| 字段 | 取值和时机 | 写入策略 |
| --- | --- | --- |
| `fontSize`、`fontFamily`、`lineHeight` | 整数 12–18 pt，`SF Mono` 或 `Menlo`，行高 1.00–1.50、步长 0.05。默认 14 pt、SF Mono、1.20 | 常规 |
| `theme`、`cursorShape`、`cursorBlinks` | 主题取自 `TerminalThemePreference`。光标为 `block`、`bar`、`underline`，闪烁为开关 | 常规 |
| `customBackgroundColor`、`customForegroundColor`、`customCursorColor`、`customSelectionColor` | `#RRGGBB` 或 `#RRGGBBAA`，选择 `custom` 主题后显示 | 常规 |
| `promptStyle`、`customPrompt` | 新会话使用内置样式或最长 80 个字的纯文本。拒绝控制字符和 Shell 展开符号 | 常规，自定义文字仅本机 |
| `startupDirectory` | `home`、`last`、`custom`，自定义位置不可用时终端回退个人目录 | 需确认，启动目录可能影响 Shell 启动脚本读取的本机环境 |
| `inheritWorkingDirectory` | 分屏继承当前工作目录的开关 | 常规，创建分屏时生效 |
| `customDirectory` | 本机现有目录的绝对路径或 `~/` 路径，空值清除。不会新建文件夹 | 仅本机，需确认目录变化 |
| `shell`、`cleanShellStartup` | `system` 或本机已安装的内置候选 Shell，干净启动为开关 | 需确认，新会话可能运行不同 Shell 或加载启动脚本 |
| `scrollbackLines` | 1000、10000、50000 | 需确认，减少行数可能丢失历史输出 |
| `copySelectionAutomatically`、`confirmBeforeClosing`、`automaticallyReconnect` | 选择后自动复制、关闭前确认、断开后自动重连 | 需确认，分别涉及剪贴板、运行中进程和远程连接 |

## 桌面宠物与通知

`DesktopPetController`、`PetAlertSink`、`PetStyleStore`、`PetMailAlerts` 与页面共用实例。修改提醒的配置开关不会自动把收起的宠物放到桌面。计时偏好只设置下次时长，不启动计时。已开启某一提醒也不代表对应的系统权限已获批准。

| 字段 | 取值和时机 | 写入策略 |
| --- | --- | --- |
| `pet.bubbleSeconds`、`pet.size`、`pet.showsAudio` | 气泡停留 3–60 秒，默认 8 秒。大小 `small`、`medium`、`large`。耳机与音箱装饰为开关 | 常规，更新当前显示和后续提醒 |
| `pet.enabled` | 显示或收起桌宠 | 需确认，显示会恢复已开启的监视，收起会停止监视和计时 |
| `pet.character`、`pet.posture`、`pet.personality` | 内置基础角色、姿势、性格。优先使用每日随机或自定义角色。姿势须角色支持 | 常规 |
| `pet.nickname`、`pet.birthday` | 昵称最多 20 个字，生日为 `MM-DD`，均可清空。相关开关开启时显示 | 常规，原文仅本机 |
| `petFavorites.*`、`petMenu.*` | 每个内置角色的随机收藏开关、每项右键菜单动作的显示开关 | 常规，不执行菜单操作 |
| `pet.tap`、`pet.doubleTap`、`pet.drag`、`pet.hoverInfo` | 手势动作取自可用的 `PetShortcut.gestures`。拖动、悬停状态为开关 | 常规，未启用的识别或计时动作需要先开启对应功能 |
| `pet.prioritize`、`pet.mergeDownloads`、`pet.mergeScreenshots`、`pet.mergeMail`、`pet.importantOnly` | 优先提醒、同类提醒合并和专注过滤开关 | 常规 |
| `pet.keepMissed`、`pet.privateMode`、`pet.dockToWindow` | 保留错过的提醒、只显示图标、跟随窗口边缘 | 需确认，可能清空提醒、显示隐私内容或需要辅助功能授权 |
| `pet.quietHours`、`pet.quietFullScreen`、`pet.quietStart`、`pet.quietEnd` | 免打扰及全屏暂停开关，24 小时制 `HH:mm`，开始与结束相同表示全天 | 常规 |
| `pet.focusMinutes`、`pet.restMinutes`、`pet.countdownMinutes` | 专注 1–180 分钟、休息 1–60 分钟、倒计时 5、10、30 或 60 分钟 | 常规 |
| `pet.breakMinutes`、`pet.waterMinutes`、`pet.eyeMinutes`、`pet.stretchMinutes` | 久坐、喝水、护眼、伸展，5–180 分钟，步长 5 | 常规 |
| `petAlerts.*` | 每项 `PetAlertKind` 的开关，另有邮件 `petAlerts.mail`。例如 `petAlerts.aiActivity` 和 `petAlerts.aiApproval` | 所有开关均需确认，可能申请系统权限、启动监听或改变桌宠提醒；具体影响见风险说明 |
| `petLimits.screenshotClutter`、`petLimits.desktopClutter`、`petLimits.downloadBacklog`、`petLimits.largeDownloads` | 截图和桌面 5–500，下载积压 5–1000，步长均为 5。大文件 10–100000 MB，步长 10 | 需确认；已启用的文件夹监视会使用新阈值 |
| `petClipboard.*`、`petDrop.*` | 分别按 `PetClipboardType` 和 `PetDropAction` 生成开关 | 识别范围变化需确认。拖放菜单显示项属常规，不会执行文件操作 |
| `pet.dockerTarget`、`pet.githubActionsTarget` | 单个合法容器名或 `owner/repo`，清空可移除。已开启的监视会切换到新目标 | 仅本机，需确认 Docker 命令或 GitHub CLI 联网查询 |

## 锁定策略、更新与范围限制

- `bitwarden.lockOnSuspend` 与 `bitwarden.idleMinutes` 通过 `BitwardenStore` 保存。锁屏或睡眠时锁定为开关，闲置锁定仅支持 0、5、15、60 分钟，0 表示关闭。数值仅本机可见，修改可能改变保护强度，需确认。不会自动解锁、读取登录项或更改钥匙串内容。
- `updates.automatic` 仅在当前版本配置了更新服务时提供。通过 `UpdateManager` 更改是否定期联网检查，需确认，不会直接下载或安装。软件更新由 Sparkle 管理，没有统一的应用初始值，故不提供重置。
- 需要选择本机资源、绑定动态设备或系统身份验证的设置继续在对应页面完成，包括自定义宠物素材、监视目录授权、Git 项目选择、剪贴板排除应用、天气城市、音频设备覆盖、密码库自动解锁。桌宠快速预设、导入导出备份及系统级设置也没有作为单一普通偏好开放。
- 当使用某个分类的 `*` 标记时，每个具体开关都有单独的字段名。模型只能提交已注册的完整字段，不能使用通配符、原始存储键或命令。
