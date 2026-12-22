# 智能助手可管理的任务和资源

可以说“把运行中心的「构建」改名为「开发构建」，再把它加到收藏”。助手在本机查找任务，保存后核对修改结果。遇到两个同名任务时，请选择其中一个。改名和收藏不启动任务，也不为已有的登录任务重新注册系统登录项。

本页列出 `AIChatResourceFields` 注册的 44 个字段。其他配置见[应用偏好](AIChatPreferenceFields.md)和 [AI 服务](AIChatModelFields.md)。表中的字段名用于开发与测试，提问时直接用中文描述目标即可。

- **常规**配置在开启自动管理后可直接修改。当前对话保留最近一批可撤销修改，退出应用后清除。撤销时跳过已变更、已删除或无法再校验的目标。
- **需确认**的字段在写入前说明影响，不参加自动撤销。部分字段会按目标当前状态动态判断风险。暂停的同步计划修改间隔、模式或监听合并时间时可自动处理，启用后仍会要求确认。修改计划、归档规则和启动清单时，请核对实际影响。重新改回配置无法恢复已经清理的历史数据。
- 名称为 1–128 个字符，不能含控制字符或首尾空白。名称、备注、关联名单、整理偏好和文本排除规则的原文仅在本机查看。工具摘要不会向模型列出这些内容、任务命令、地址、路径、凭据、日志和本机标识符。用户自己输入的消息仍会发给所选服务。
- `find_settings` 按关键词查询，`read_settings` 按目标读取，`update_settings` 按字段写入。下表注明默认值的字段支持 `reset: true`。带 `exists` 的增删操作单独提交，`true` 新建，`false` 删除，新增时需在当前问题明确给出名称。

## 运行中心

| 字段 | 取值和效果 | 保存入口与确认 |
| --- | --- | --- |
| `runner.name`、`runner.favorite` | 任务显示名称、收藏开关。收藏默认关闭 | `RunnerStore.saveTaskMetadata`，常规，立即刷新 |
| `runner.group` | 已有分组的完整名称，默认「未分组」 | 同上，常规，保留其他任务所属分组 |
| `runner.port` | 任务网页端口 1–65535，默认 0 清除。配置过完整网址的任务需在编辑器调整 | 同上，常规。仅更改网页入口和端口提示，不改变进程监听的端口 |
| `runner.launchMode` | `temporary` 临时运行或 `background` 后台运行，默认临时。原有 `login` 可查询，开启登录自动启动需在原编辑器操作 | `RunnerStore.saveTask`，需确认，下次启动任务时生效。现有进程不会重启 |
| `runner.retainOutput` | 默认关闭。开启后从下次运行起，每次最多保留最后 100 行、16 KiB 本机输出。关闭会删除本任务已保留的输出 | `RunnerStore.retainOutput`，需确认。只读取设置状态 |
| `runnerGroup.name` | 分组改名，不能重名或使用「未分组」 | `RunnerStore.saveGroup`，常规，保留原成员 |
| `runnerGroup.exists` | 新建分组、移除空分组 | `saveGroup`、`removeEmptyGroup`，需确认 |

命令、环境变量、工作目录、Python 绑定、新建或删除命令任务请用运行中心。启动、停止、重启、暂停与恢复沿用[原有操作工具](AIChatToolCatalog.md)。

## 文件同步和版本保护

`FileSyncStore.savePlanEdit` 复用原有校验和持久化流程。编辑时不会主动启动或取消传输，也不会重启监听器。已启用的计划仍按新设置正常调度，缩短间隔后可能很快触发下一次同步。正在传输或等待确认主机身份时禁止编辑。原先按确认卡绑定的服务器和本机目录会再次核对，目标变更时请在同步页面核实。

| 字段 | 取值和效果 | 写入策略 |
| --- | --- | --- |
| `sync.name` | 同步任务名称，立即更新 | 常规 |
| `sync.intervalSeconds` | 定时同步间隔支持 60、300、900、1800、3600 秒，默认 300 | 已启用计划需确认，影响下次自动拉取。已暂停计划自动处理，恢复前不会传输 |
| `sync.mode` | 仅限已暂停的计划。`scheduled` 定时或 `realtime` 实时，默认定时。已有自定义监听程序或非默认合并时间时，切换请用原编辑器 | 已启用计划需确认。已暂停计划自动处理，保存后保持暂停 |
| `sync.debounceMilliseconds` | 已暂停的实时计划，200–5000 毫秒，默认 800 | 已启用计划需确认。已暂停计划自动处理，下次开启监听时生效 |
| `sync.historyPolicy` | 默认 `off` 关闭。开启时填写以英文逗号分隔的天数、版本数和 MB，如 `30,20,5000`，合法值见下三行 | 需确认。关闭保留历史文件。与下三项分开提交 |
| `sync.historyDays` | 已开启保护时可设 7、14、30、60、90、180、365 天，默认 30 | 需确认 |
| `sync.historyVersions` | 已开启保护时可设 1、5、10、20、50、100 个版本，默认 20 | 需确认 |
| `sync.historyMB` | 已开启保护时可设 500、1000、5000、10000、50000 MB，默认 5000 | 需确认 |

降低保留限制后，下次同步成功时可能清理旧版本。暂停、恢复、立即拉取和取消传输沿用原操作工具。跟随删除、主机信任、目录授权、监听程序路径、排除表达式、创建与删除任务仍由原模块管理。开启跟随删除或使用跳板机的活动任务无法直接调整定时或版本策略。

## 项目工作区、启动台与 Python

| 字段 | 取值和效果 | 保存入口与确认 |
| --- | --- | --- |
| `project.name`、`project.pinned` | 项目名称与置顶开关，默认不置顶 | `ProjectStore.save`，常规，立即更新 |
| `project.exists` | 新建项目、删除无关联资源和启动项的空项目 | `ProjectStore.save`、`remove`，需确认 |
| `project.tasks`、`project.shortcuts`、`project.servers`、`project.sync`、`project.python` | 分别替换运行中心、启动台、服务器、同步任务、Python 环境的关联名单，默认空名单 | `ProjectStore.save`，需确认。被移除的资源仍在原模块中，启动项须先取消一起启动 |
| `project.startupTasks`、`project.startupShortcuts` | 将已关联的任务或收藏列入一起启动清单，默认空名单 | `ProjectStore.save`，需确认。只保存清单，实际启动仍需在项目页核对 |
| `launchpad.name`、`launchpadGroup.name` | 修改收藏或文件夹的名称，保留目标、布局和原有授权 | `LaunchpadRepository.saveEdit` 立即保存，常规。拖动过程中拒绝写入 |
| `python.name`、`python.terminalTarget` | 环境名称、默认终端 `builtIn` 或 `system`，默认内置 | `PythonEnvironmentStore.save`，常规。校验已保存的目录结构，不启动解释器或终端 |

项目关联和启动清单均为完整名单，最长 1024 字符。用英文逗号分隔已有的唯一名称。保留项按原顺序填写，新增关联放在末尾。不会自动将新增关联加入启动清单。资源同名、名称包含英文逗号、有失效关联或需重新排序时，请在项目页操作。对话关联、收藏目标、图标、目录书签、环境路径与安装操作留在原页面。

## 服务器

服务器档案复用 `ServerManager.saveServer`。修改现有连接的显示信息时不改地址、认证方式、跳板机或凭据，不发起连接。密钥、口令、SSH 路由、服务器增删和新标签请用原页面。

| 字段 | 取值和效果 | 写入策略 |
| --- | --- | --- |
| `server.name`、`server.notes` | 显示名称与最长 512 字的单行备注。备注默认为空，多行内容请到原编辑器修改 | 常规，立即更新 |
| `server.favorite`、`server.group` | 收藏默认关闭，分组为已有唯一名称或默认「未分组」 | `setFavorite`、`saveServer`，常规 |
| `server.tags` | 已有标签完整名单，最长 1024 字符，英文逗号分隔，默认空名单 | 常规，只改变本台服务器的标签关联 |
| `server.connectionTimeout`、`server.keepAliveInterval` | 超时 1–120 秒，默认 8。心跳 0–3600 秒，默认 60，0 关闭 | 常规，下次发起连接时生效 |
| `serverGroup.name`、`serverGroup.exists` | 修改分组名，新建顶层分组或移除没有子分组和服务器的空组 | `saveGroupMetadata`，改名常规，增删需确认 |
| `server.periodicChecks` | 默认关闭。开启后每五分钟联网检测已保存的服务器 | `ServerManager.periodicChecksEnabled`，需确认，可能使用现有 SSH 凭据 |

## 自动归档

仅在已载入且本机目录授权有效的空闲工作区编辑。助手不会为修改偏好而初始化工作区、启动监听、执行整理或取得新的目录授权。已有监视保持原有行为。下列字段均需确认，自下一次整理起生效。

| 字段 | 取值和效果 | 保存入口 |
| --- | --- | --- |
| `archive.preference` | 最长 2000 字的非空单行偏好，支持恢复 `ArchiveConvention.defaultPreference` | `ArchiveViewModel.savePreference` |
| `archive.excludedExtensions` | 小写扩展名完整列表，如 `log,zip`，不带点号，默认空列表 | `ArchiveViewModel.updateExclusions` |
| `archive.excludedKeywords` | 排除文件名关键词完整列表，默认空列表 | 同上 |
| `archive.maxMB` | 大小上限为正整数 MB，默认 0 表示不限制，换算成字节后需在 `Int64` 范围内 | 同上 |

两类文本列表各最多 1024 字符，使用英文逗号分隔，单项最多 255 字节。按归档编辑器的规则校验，拒绝无效条目、重复词和路径，保留已选的排除目录。目录选择、归档服务授权和重新启用监听需在自动归档页面完成。
