# AI 模型服务配置

## 使用方式

在设置的「AI 服务」中打开提供商的「详情」，或点击「新增提供商」。填写名称、Base URL 和需要的 API Key，点击「获取模型」后选择模型，也可以手动填写模型 ID。编辑期间查询使用草稿地址。点击「添加并启用」或「保存配置」后，后续请求使用该提供商。在列表中点击已配置的提供商即可切换。

各服务类型的默认地址均可编辑。

| 服务商 | 默认 Base URL |
| --- | --- |
| DeepSeek | `https://api.deepseek.com` |
| OpenAI | `https://api.openai.com/v1` |
| 硅基流动 | `https://api.siliconflow.cn/v1` |
| OpenRouter | `https://openrouter.ai/api/v1` |
| Ollama | `http://localhost:11434/v1` |
| 自定义 | 服务商提供的 OpenAI 兼容 API 根地址 |

Base URL 使用 HTTP 或 HTTPS，保留服务商指定的 `/v1`、`/api/v1` 或代理路径。内嵌账号密码、查询参数、片段和完整接口路径会被拒绝。如果服务地址为 `https://example.com/gateway/v1/`，模型列表请求为 `https://example.com/gateway/v1/models`，聊天请求为 `https://example.com/gateway/v1/chat/completions`。

服务需支持 OpenAI 风格的 Chat Completions 流式响应。模型列表不可用时可以手动填写模型 ID。列表可能包含不支持聊天的模型，请选择能够进行流式文本对话的模型。使用其他原生协议的服务可通过 OpenAI 兼容网关接入。

## 密钥与配置兼容性

API Key 保存在本机 macOS 钥匙串，以规范化后的完整 API 根地址区分。留空时沿用该地址已保存的 Key，无 Key 时发送无鉴权请求。「移除密钥」会清除共用该地址的提供商所用的密钥。

旧版 DeepSeek 配置和钥匙串条目仍可使用。终端 AI 在请求开始时固定配置，并按当前设置处理上下文脱敏和命令授权。`TerminalAIConfigurationTests` 覆盖地址拼接、模型解析、旧配置迁移、密钥隔离及保存失败时保留原配置。
