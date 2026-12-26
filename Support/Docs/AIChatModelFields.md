# 智能助手可管理的 AI 服务配置

可以说「把默认模型改为 `local-b`」或「启用我配置过的备用服务」。保存服务会同时启用它，影响新建的 AI 对话、终端助手与自动归档。请在本机确认卡核对服务、地址与模型。已有对话保留原先选择的模型。服务地址或类型改变后，输入区提供「选择模型」入口，原草稿保留。切换到其他接收方时可以选择是否携带历史。

## 字段和生效范围

下表的字段名供开发和测试使用。用户可直接用自然语言描述改动。前七项均需确认，保存后立即更新「设置 → AI」和共享默认服务，已有模型请求不会自动改发新地址。核实的是保存后的配置，服务能否联网和模型是否可用仍以实际请求为准。

| 字段 | 读写范围和合法值 | 保存入口 |
| --- | --- | --- |
| `ai.providerActive` | 读取指定服务是否启用。写 `true` 切换到已配置的服务商。多个同名服务需在本机选择 | `TerminalAISettings.activateProvider` |
| `ai.defaultModel` | 当前默认服务的模型 ID，1–256 字符。只作用于该服务 | `TerminalAISettings.saveProvider` |
| `ai.providerModel` | 指定服务的模型 ID，1–256 字符 | `saveProvider` |
| `ai.providerName` | 指定服务的名称，1–128 字符。保存前该服务需有有效地址和模型 | `saveProvider` |
| `ai.providerURL` | 指定服务的 API 根地址，最多 512 字符 | `saveProvider` |
| `ai.providerConfiguration` | 同时配置指定服务的地址和模型，包括尚未配置的预设服务。值依次为 API 根地址和模型 ID，以竖线分隔 | `saveProvider` |
| `ai.addProvider` | 读取当前服务组合配置，写入时新增并启用。值依次为名称、类型、API 根地址和模型 ID，以竖线分隔。新名称不能与已有名称重复。类型支持 `deepSeek`、`openAI`、`siliconFlow`、`openRouter`、`ollama`、`custom` | `saveProvider` |
| `ai.terminalContext` | 终端提问是否附带会话信息，布尔值，默认关闭。更改需确认，下次终端提问生效 | `TerminalAISettings.terminalContextEnabled` |
| `ai.recentOutput` | 终端提问是否附带最近输出，布尔值，默认关闭。更改需确认，开启需先启用终端上下文 | `TerminalAISettings.recentOutputEnabled` |
| `ai.sidebarWidth` | 终端助手默认宽度，320–520 整数点，默认 360。可重置和撤销。手动拖动分栏保存的宽度优先 | `TerminalAISettings.sidebarWidth` |

涉及数据去向的改动需单独核对，不支持直接撤销。需要恢复时，可再次指定原服务、原模型或原开关值。服务名称、地址和模型 ID 不会随工具摘要发给模型。两项终端数据附带开关默认关闭；旧版隐式开启值在升级后也会关闭并需用户重新开启。开启终端上下文会附带会话类型、工作目录、用户名、主机名、上次命令和退出码；最近输出另需开启，最多附带 200 行、20,000 字符。开启前需启用敏感信息遮盖，但遮盖无法保证识别任意秘密或文件内容。智能助手无法关闭敏感信息遮盖或变更终端命令执行权限。

## 地址和密钥

更改地址时，在本次问题中明确给出完整的 API 根地址，例如 `https://models.example.com/v1`。新增内置类型的服务时可使用其内置地址。智能助手接受 HTTPS 和本机回环 HTTP 地址。地址不能包含用户名、密码、查询参数、片段或末尾的 `/models`、`/chat/completions`。在聊天中输入的内容会随问题发给所选模型，务必省略密钥。需要配置密钥时，在「设置 → AI → 详情」中通过本机安全输入框操作。
