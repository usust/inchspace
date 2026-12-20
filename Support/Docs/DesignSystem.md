# 寸空间 macOS 界面规范

SwiftUI 组件位于 `inchspace/DesignSystem/`。主窗口使用系统统一工具栏；界面的强调色跟随 macOS 设置。终端主题只控制终端画布与外观预览。

## 布局与外观

| 用途 | Swift 令牌或样式 | 取值 |
| --- | --- | --- |
| 页面边距 | `pageMargin`、`compactMargin` | 24、20 pt |
| 区块、卡片、行、行内间距 | `sectionGap`、`cardPadding`、`rowGap`、`inlineGap` | 24、16、12、8 pt |
| 可点击行最小高度 | `minRowHeight` | 44 pt，表格使用系统行高 |
| 阅读宽度 | `browserWidth`、`formWidth` | 1120、720 pt |
| 编辑表单宽度 | `sheetCompact`、`sheetStandard`、`sheetWide` | 480、560、640 pt |
| 控件、卡片、面板、浮层圆角 | `radiusControl`、`radiusCard`、`radiusPanel`、`radiusFloating` | 8、12、16、20 pt |
| 分栏与检查器断点 | `compactWidth`、`inspectorBreakpoint` | 720、980 pt，按内容宽度计算 |
| 主窗口侧栏 | `sidebarBreakpoint` | 窗口宽度跨过 1000 pt 时自动收合或展开，仍可手动切换 |
| 内容卡面与描边 | `surfaceCard`、`separator` | 系统控件背景色、系统分隔色，增强对比度时提高描边对比度 |
| 内嵌区与悬停 | `surfaceInset`、`surfaceHover` | 主文字色的 4%、6% |
| 页头、分区、行标题 | `pageTitle`、`sectionTitle`、`.headline` | 系统语义字号 |
| 说明、注释、路径 | `.callout`、`.caption`、`.callout.monospaced()` | 说明用次要文字色，计数使用等宽数字 |

`AppSeverity` 为状态配文字和系统符号。运行、在线、已完成用绿色，连接中和同步中用蓝色，等待、重启和警告用橙色。停止、暂停、离线和未连接用次要色，失败和错误用红色。普通内容使用系统背景或不透明卡面，浮层材质需要提供降低透明度时的不透明替代。

## 页面与组件

| 组件 | 用法 |
| --- | --- |
| `AppPage` | `.dashboard` 与 `.form` 提供滚动、边距及最大宽度；`.browser` 由 List 或 Table 自己滚动；`.workspace` 提供完整工作区 |
| `AppSection`、`AppCard` | 组织仪表盘区块。`AppSection` 可带一个右侧操作；卡面带内边距与描边 |
| `AppFeatureTitle`、`AppMetric`、`AppListRow`、`AppIconTile` | 页内标题、数字与单位、带辅助信息的行和单色符号底板 |
| `AppToolbar`、`appWindowToolbar`、`appCommands` | 原生工具栏显示导航路径和全局搜索。工具页头显示彩色图标、标题、单行摘要和当前操作。点击与菜单命令调用同一方法 |
| `appPrimaryToolbarAction()` | 页头最右侧的主操作使用强调色、动作名称和符号。图标按钮提供辅助功能名称和帮助提示 |
| `LocalToolSearchField` | 使用系统 `NSSearchField`，与相关筛选同排，最大宽度 300 pt。页面保留原焦点，点击、Tab 或页面的 ⌘F 可以进入搜索 |
| `.appTable()`、`AppTableDate` | 使用系统 inset 表格及不透明背景，关闭交替行底色。零行时保留表头与筛选，空态放在表格上。日期列按系统地区设置显示月、日和时间，悬停和辅助功能提供完整日期 |
| `AppStatusBadge`、`AppBanner`、`AppEmptyState` | 状态、可重试的就地反馈和带下一步的空态。成功提示在三秒后收起 |
| `AppSplit` | 为并列内容设置最小宽度。拖动调整，双击复位，宽度按 `storageKey` 保存，支持辅助功能增减操作 |
| `appInspector`、`AppInspector` | 前者负责呈现与关闭，后者提供可滚动的标题与详情。表单型详情可以直接使用 `Form(.grouped)` |
| `AppEditorSheet` | 编辑器标题、可自定义的内容、固定操作区。长内容使用 `ScrollView` 或 `Form` |
| `AppTrustSheet` | 首次或变更的服务器密钥确认，展示服务器、算法与完整指纹，调用原服务的确认回调 |

### 仪表盘区块

```swift
AppPage(.dashboard) {
    AppSection("我的资源") {
        AppCard {
            AppListRow(symbol: "server.rack", title: "服务器", subtitle: "开发环境") {
                AppMetric(value: servers.count, unit: "台")
            }
        }
    }
}
```

### 页面命令与错误反馈

```swift
AppPage(.browser) {
    VStack(spacing: 0) {
        if let error { AppBanner(error, severity: .error, retry: reload) }
        table
    }
}
.appWindowToolbar(.portManager, subtitle: "显示 \(visibleCount) / 共 \(totalCount)") {
    Button("刷新端口", systemImage: "arrow.clockwise", action: reload)
        .appPrimaryToolbarAction().help("重新读取监听端口")
}
.appCommands {
    AppCommand("刷新端口", key: "r", action: reload)
}
```

### 编辑与状态恢复

```swift
AppEditorSheet("编辑任务") {
    Form { TextField("名称", text: $name) }.formStyle(.grouped)
} footer: {
    Button("取消", role: .cancel, action: cancel).keyboardShortcut(.cancelAction)
    Button("保存", action: save).buttonStyle(.borderedProminent)
        .keyboardShortcut(.defaultAction)
}
```

`AppNavigationShell` 管理主窗口导航。侧栏顶部固定「总览」「启动台」「AI 对话」「全部工具」，底部固定「设置」。中间依次显示常用入口、收藏和[已打开的功能页](OpenPagesPrompt.md)。同一功能在「已打开」中只列一次，保留原有快捷入口和收藏位置。列表按首次打开顺序排列，独立滚动，当前页只在列表中高亮。关闭当前页优先选择下一行，其次选择上一行，最后一页关闭后返回总览。关闭后台页不切换页面。前进和后退跳过已关闭的页面。

按 ⇧⌘P 聚焦全局搜索，终端以外也可按 ⌘K。⌘F 优先搜索当前工具。浏览工具库时保留底层页面，暂停它的菜单命令和批量操作，按 Esc 或后退回到原页。页面搜索、筛选、选中项和检查器显隐按各自的键恢复。离开或关闭有未保存行内编辑的页面前需要确认，取消后保留原页面与导航记录。关闭页面不终止终端会话或文件传输。

### 启动台

「启动台」固定在侧栏「总览」下方，总览页顶部另有蓝色的「应用收藏」主按钮。收起侧栏时可点工具栏的九宫格，也可用「前往」菜单的 ⇧⌘L。以上入口都直接打开「应用收藏」。在目录、网站、分组或整理模式中再次调用，会回到应用收藏的当前页。环境变量和应用语言的行内编辑如有未保存的更改，需先确认是否放弃。文件选择器和模态编辑窗口会保留。

应用运行时，单击菜单栏图标直接进入启动台，右键或按住 Control 单击可显示菜单。全局快捷键默认是 ⌥ 空格，已自定义的组合沿用本机设置。当前台主窗口可直接打开收藏的应用时，再按一次全局快捷键会隐藏窗口。在「设置 → 通用」关闭「全局快捷键直达启动台」可以恢复原来的显示与隐藏操作。

启动台只展示收藏库中的快捷入口，分为「应用收藏」「目录」「网站」三类。点击「添加应用」或按 ⌘N 可一次选取多个应用。单击图标即可打开，右键可重命名或从收藏中移除。各分类保留原有的排序和分页，应用还支持分组。点击「整理项目」或按 ⌘E 可拖动排序或批量整理。

### AI 对话与工具确认

「AI 对话」使用 `WorkspacePage`。内容宽度达到 840 pt 时，会话列表占 232 pt，可手动收起。更窄时显示 260 pt 的浮层，打开期间禁用底层对话并从辅助功能树中隐藏。按 Esc 优先收起浮层。正文、确认卡片和输入区对齐 `AppTokens.formWidth`。空白页居中，发送首条消息后输入区固定在底部。向上阅读时暂停跟随，点击「回到最新消息」恢复。

| 组件 | 交互要求 |
| --- | --- |
| `AIChatAssistantToggle` | 在模型选择器旁常驻显示「智能助手」开关。新建对话、复用空白对话及重启恢复时默认选中，支持文字问答和按需申请全部内置工具。点击取消选中，当前对话切换为不使用工具的普通对话。空白页快捷问题只填入草稿 |
| `AIChatApprovalCard` | 固定在输入区上方，一次处理一项请求。显示动作、影响和目标。由用户主动载入并选择本地资源，未选定时禁用批准。向任何模型分享结果都使用独立卡片，包含本机 Ollama。列出模型去向和全部待发送摘要，使用「仅本次发送」或「不发送」。每次决定都绑定到当前会话和请求 |
| `AIChatSidebar` | 会话行显示「待确认」或「待分享」及工具名称，用户返回原会话后再处理。切换页面不代替用户作出决定 |
| `AIChatToolHistory` | 在对应回答内展示调用状态和匿名摘要。点击工具名，使用应用现有导航进入对应模块。区分「已请求」和「已完成」，等待时停止显示思考动画。中断时提示核实实际结果。保留本地 ZIP 副本的访达入口，文件 URL 仅在本次运行有效 |

文件同步和归档的关键影响直接写在卡片上。单次同步和恢复自动计划分别说明覆盖风险、方向和持续时间。对增量归档，展示工作区、变更范围、归档模型与实际请求地址，另设默认关闭的资料发送确认框。换目标和刷新都会清空勾选。归档模型的授权和对话摘要的分享相互独立，历史记录中的分享状态只指向对话模型。

生成期间禁用「智能助手」开关。智能助手生成回答时，同时锁定当前模型。拒绝、停止、删除会话或超时都必须结束等待，禁止通过默认按钮、重试或恢复历史沿用上一次同意。确认卡片由 `AIChatSession` 持有，视图重建后使用当前 `approval.id`，丢弃旧卡片和过期文件选择器的回调。操作完成后需要用户到其他页面核实时，使用现有导航和业务模块处理。

### 新增 AI 对话工具

1. 在 `AIChatTools.swift` 为 `AIChatTool` 添加稳定的函数名、中文名称、影响说明、资源类型、归属页面、示例和读写属性。同步维护 `AIChatToolSchema` 与 `AIChatToolAction` 的严格参数校验。普通对话不声明工具，开启智能助手后声明全部已注册工具。拒绝未声明字段。对话模型不接收业务对象、资源 ID、路径或命令。工具定义接近上下文上限时，无参数函数可省略 `parameters`。本机仍只接收空对象，端口查询始终保留整数范围校验。
2. 通过 `ContentView` 注入已有服务。需要目标时，在 `AIChatToolTarget` 和异步 `AIChatToolExecutor.targets(for:)` 实现本机选择、预览与快照。执行前再次核对目标、相关配置和状态。耗时工作离开主线程并响应取消。任务提交后尚待业务模块确认时，返回 `submitted: true`。
3. 让 `AIChatToolRun` 统一处理整批校验、逐次授权、超时、上下文预算和分享。`AIChatToolOutput.summary` 仅包含允许分享的匿名字段，UTF-8 最多 1024 字节。错误使用本地可控的文案。临时资源和操作凭证不能进入消息正文、记录或日志。
4. 更新 `AIChatConversationView` 的快捷提问和[工具清单](AIChatToolCatalog.md)。用隔离服务和临时数据验证读写权限、拒绝、过期目标、取消、分享预览与实际发送内容一致、重启恢复和普通对话回归。检查深浅色、窄窗口、键盘导航与辅助功能名称。

### 检查器与窗口

```swift
browser.appInspector(isPresented: $showsInspector, storageKey: "servers.inspectorWidth") {
    AppInspector("服务器详情") { details }
}
```

检查器在当前模块的内容区内布局。内容宽度达到 980 pt 时，`AppSplit` 提供可拖动并记忆宽度的右栏。一般页面的窄窗检查器从右侧滑入，使用 8% 遮罩、前缘圆角和阴影。点击外部、按 Esc 或点击关闭按钮均可退出。打开期间，底层列表从辅助功能树中隐藏。减少动态效果时关闭滑动动画。自动归档在窄窗下打开原生 sheet，保留浏览位置和表格宽度。归档、环境变量、文件同步与服务器的详情使用分组 `Form` 和 `Section`。

主窗口最小外框为 960 × 620 pt。设置使用系统 `Settings` 场景与五个工具栏分类，外框为 620 × 560 pt。⌘W 关闭键盘所在的窗口，终端使用 ⇧⌘W 关闭当前分屏或会话。
