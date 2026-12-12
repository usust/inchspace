# 第三轮 UI 效率验收

2026 年 12 月 11 日。此轮沿用原生 macOS 窗口、侧栏和设计令牌，改动集中在选择、执行与反馈。测试环境为 Apple Silicon、macOS 27.2.1 和 Xcode 27.2，部署目标为 macOS 26.5。

## 已验证的操作路径

| 场景 | 本轮操作与结果 |
| --- | --- |
| 删除 5 个 Codex 对话 | 在表格中多选后按 Delete，只出现一次确认。标题显示数量，正文列出前三个标题与永久删除的后果。取消保留原记录；确认后只删除选中 ID，焦点回到表格。 |
| 移动一组服务器 | 选择服务器，打开底部「移动到分组」，选一次目标。收藏、检测、删除也可作用于选中服务器。⌘D 或右键菜单可为所选服务器分别创建副本，部分失败时只重试失败项。双击或 Return 打开单台服务器的终端。 |
| 禁用多条 Hosts 映射 | 选中后点「禁用」，整批生成一个新文档并一次提交。受保护条目列为跳过。写入前检查磁盘原文，避免覆盖编辑期间的外部修改。 |
| 移除 Python 环境登记 | 多选后点「移除登记」，一次确认。原环境目录及已安装模块保留。也可复制激活命令，或为选中环境打开终端。 |
| 在访达中显示多个归档文件 | 多选后点「在访达中显示」，一次传递所选路径。检查器显示数量和状态分布；可对符合条件的文件撤销整理、重试或标记跳过。 |
| 为多个应用设定同一语言 | 选中应用，选一次目标语言并执行。逐项写入并读回验证，未声明该语言的应用会列出跳过原因。单项保存与重启继续使用原流程。 |
| 通过剪贴板快速连接 | 快速连接可粘贴 `ssh user@host -p 22`、`user@host` 或 `ssh://` 地址，核对预填字段后连接。解析器将输入作为数据处理。 |
| 从远程目录创建同步任务 | 当前远程目录的菜单直接打开新建同步任务，预填服务器和远程路径。本机目标由用户选择。同步任务支持批量立即执行、暂停、启用和删除。 |
| 结束占用多个端口的进程 | 选择多个端口或一个进程组，统一确认进程名、PID 和端口数。对同一 PID 只调用一次结束操作。可直接复制端口、PID 和查询命令。 |
| 导入多行 Hosts 和环境变量 | 可从剪贴板或文本文件解析声明，Hosts 支持备注和制表符，环境变量支持 `.env` 和 `export` 行。环境变量按来源文件分别写回。⌘D 创建独立声明并避开已有名称，复制为 export 行和导出文件另有入口。 |

## 其它交互

- **运行中心**继续逐个操作。任务卡的 Return 或双击打开日志。菜单可复制任务、运行一次、复制命令或在访达显示工作目录。本机服务可按 Homebrew、系统 launchd 和用户服务筛选，并可复制标识、查看终端日志或定位已知的服务文件。
- **启动台**在整理模式支持单选、⌘ 切换、⇧ 范围和当前页全选。多项可通过底栏移入分组、建立新分组、打开或移除。拖动沿用单个入口的排序行为。
- **远程文件**支持在本机面板用空格快速查看文件、复制路径和打开目录终端。远端文件可先下载再打开。本机移到废纸篓后可撤销；恢复时使用系统返回的位置，目标同名或文件已被替换时会保留现有文件并报告原因。
- **终端和 Xen**分别延续原有会话与虚拟机模型。关闭其他或全部会话前会检查目标窗格的进程。Xen 批量电源操作逐台等待任务结果并核验虚拟机状态；结果未知时暂停剩余项目，避免重复提交。
- **ZIP 清理和应用修复**可一次选择或拖入多个对象。ZIP 队列可显示全部输出、重试失败项。应用修复保留单个诊断报告，所选应用经一次明确确认后逐项复检，调用既有授权服务。
- **总览和反馈**支持从最近使用列表右键固定工具。选择数量、进度和结果有文字与辅助功能播报。复制成功显示短暂勾选；启用减少动态效果时，批量条使用淡入淡出。

## 构建和测试

**Debug 构建通过。完整测试共 438 项，437 项通过，0 项失败，1 项跳过。** 生产目标没有新增 Swift 编译警告。构建工具提示项目未使用 AppIntents，已跳过元数据提取。

完整测试在独立宿主中运行。测试数据使用临时工作目录、独立偏好域、模拟写入器和协议响应；验收未对真实 `/etc/hosts`、用户 Shell 配置或 Xen 虚拟机执行变更。系统翻译集成测试会在本机未安装离线语言包时跳过。管理员授权弹窗和 VoiceOver 实际朗读未作人工验收。本机服务日志查询 macOS 统一日志；文件同步继续使用已有的服务器到本机方向。端口页可复制 PID 和 `lsof` 命令，活动监视器中直接定位某个 PID 的入口未提供。

布局测试直接创建视图时，SwiftUI 提示 `SceneStorage` 在窗口场景之外会使用默认值。下表的键盘与焦点检查在实际窗口内完成。

| 验证对象 | 覆盖内容 |
| --- | --- |
| 共享批量逻辑 | 重复提交、ID 去重、原子组边界、取消后未执行数量、跳过与失败分别汇总、只重试失败项、旧选择恢复、确认文案。 |
| 文件和配置 | Hosts 单次提交及保护行、`.env` 字面值导入、按文件更新、Python 仅移除登记、归档按所选路径重试、废纸篓按实际位置恢复且拒绝覆盖。 |
| 服务和系统工具 | 使用临时 Codex 历史验证分页及按 ID 删除。使用样例 PID、语言偏好域和本地 Xen 协议响应检查去重、适用性与错误处理。ZIP 用实际临时压缩包验证清理结果。 |
| 原生窗口 | 实际发送 ⌘A、⇧⌘A、Esc 和 Delete，核对表格选中数、确认框及取消后的记录数。Return 将两条所选对话传给工作目录操作，删除后键盘焦点回到表格。启动台整理模式已验证当前页全选和清除。环境变量页按 ⌘D 后，临时配置中新增两条声明，表格从三行增至五行，选择清空，剪贴板内容保持原值。窄窗与宽窗均使用实际 NSWindow 截图。 |

## 截图矩阵

表中每张图片均来自隔离数据上的 Codex 对话页。六个示例对话中选择五个执行删除，测试服务为逐项执行加入延时以拍到进度。尺寸为逻辑点，图片为对应的 2× Retina 像素。

| 窗口 | 外观 | 未选 | 单选 | 多选 | 确认 | 进度 | 结果 |
| --- | --- | --- | --- | --- | --- | --- | --- |
| 960 × 620 | 浅色 | [未选](../Design/UXEfficiencyPolish/zero-960x620-light.jpg) | [单选](../Design/UXEfficiencyPolish/one-960x620-light.jpg) | [多选](../Design/UXEfficiencyPolish/multi-960x620-light.jpg) | [确认](../Design/UXEfficiencyPolish/confirm-960x620-light.jpg) | [进度](../Design/UXEfficiencyPolish/progress-960x620-light.jpg) | [结果](../Design/UXEfficiencyPolish/result-960x620-light.jpg) |
| 960 × 620 | 深色 | [未选](../Design/UXEfficiencyPolish/zero-960x620-dark.jpg) | [单选](../Design/UXEfficiencyPolish/one-960x620-dark.jpg) | [多选](../Design/UXEfficiencyPolish/multi-960x620-dark.jpg) | [确认](../Design/UXEfficiencyPolish/confirm-960x620-dark.jpg) | [进度](../Design/UXEfficiencyPolish/progress-960x620-dark.jpg) | [结果](../Design/UXEfficiencyPolish/result-960x620-dark.jpg) |
| 1280 × 840 | 浅色 | [未选](../Design/UXEfficiencyPolish/zero-1280x840-light.jpg) | [单选](../Design/UXEfficiencyPolish/one-1280x840-light.jpg) | [多选](../Design/UXEfficiencyPolish/multi-1280x840-light.jpg) | [确认](../Design/UXEfficiencyPolish/confirm-1280x840-light.jpg) | [进度](../Design/UXEfficiencyPolish/progress-1280x840-light.jpg) | [结果](../Design/UXEfficiencyPolish/result-1280x840-light.jpg) |
| 1280 × 840 | 深色 | [未选](../Design/UXEfficiencyPolish/zero-1280x840-dark.jpg) | [单选](../Design/UXEfficiencyPolish/one-1280x840-dark.jpg) | [多选](../Design/UXEfficiencyPolish/multi-1280x840-dark.jpg) | [确认](../Design/UXEfficiencyPolish/confirm-1280x840-dark.jpg) | [进度](../Design/UXEfficiencyPolish/progress-1280x840-dark.jpg) | [结果](../Design/UXEfficiencyPolish/result-1280x840-dark.jpg) |
| 1600 × 1000 | 浅色 | [未选](../Design/UXEfficiencyPolish/zero-1600x1000-light.jpg) | [单选](../Design/UXEfficiencyPolish/one-1600x1000-light.jpg) | [多选](../Design/UXEfficiencyPolish/multi-1600x1000-light.jpg) | [确认](../Design/UXEfficiencyPolish/confirm-1600x1000-light.jpg) | [进度](../Design/UXEfficiencyPolish/progress-1600x1000-light.jpg) | [结果](../Design/UXEfficiencyPolish/result-1600x1000-light.jpg) |
| 1600 × 1000 | 深色 | [未选](../Design/UXEfficiencyPolish/zero-1600x1000-dark.jpg) | [单选](../Design/UXEfficiencyPolish/one-1600x1000-dark.jpg) | [多选](../Design/UXEfficiencyPolish/multi-1600x1000-dark.jpg) | [确认](../Design/UXEfficiencyPolish/confirm-1600x1000-dark.jpg) | [进度](../Design/UXEfficiencyPolish/progress-1600x1000-dark.jpg) | [结果](../Design/UXEfficiencyPolish/result-1600x1000-dark.jpg) |

另有 13 张模块截图，包含多选检查器、启动台整理、运行中心两种对象和 ZIP 混合结果。后台窗口的原生选中行为以灰色呈现。

[服务器](../Design/UXEfficiencyPolish/module-servers-multi-1280x840-light.jpg) · [文件同步](../Design/UXEfficiencyPolish/module-sync-multi-1280x840-light.jpg) · [Hosts](../Design/UXEfficiencyPolish/module-hosts-multi-1280x840-dark.jpg) · [环境变量](../Design/UXEfficiencyPolish/module-environment-multi-1280x840-light.jpg) · [Python 环境](../Design/UXEfficiencyPolish/module-python-multi-1280x840-dark.jpg) · [自动归档](../Design/UXEfficiencyPolish/module-archive-multi-1280x840-light.jpg) · [启动台](../Design/UXEfficiencyPolish/module-launchpad.jpg) · [命令任务](../Design/UXEfficiencyPolish/module-runner-tasks.jpg) · [本机服务](../Design/UXEfficiencyPolish/module-runner-services.jpg) · [应用语言](../Design/UXEfficiencyPolish/module-language-fixture-1280x840-light.jpg) · [端口](../Design/UXEfficiencyPolish/module-ports-fixture-1280x840-dark.jpg) · [应用修复](../Design/UXEfficiencyPolish/module-repair-fixture-1280x840-dark.jpg) · [ZIP 清理](../Design/UXEfficiencyPolish/module-zip-fixture-1280x840-light.jpg)
