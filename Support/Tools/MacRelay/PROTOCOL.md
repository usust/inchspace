# 寸空间私有中继协议 v1

Go 1.27，运行时版本 1.0.0。Mac 应用内置 `cmd/bridge`，用户选择部署的 Linux 服务器运行 `cmd/relay`。客户端只接收经 Swift 加密的业务信封。服务器处理认证、设备在线列表、WebRTC 协商和 TURN 中继，无法授权文件夹或开始屏幕协助。文件访问和控制授权仍由接收方的应用验证。本轮 Go 服务端未改动；下文的客户端调度、路由能力、操作查询和恢复机制均在 Swift 应用中完成，复用现有信令、TURN、子进程命令和 DataChannel。

## 进程和端口

| 用途 | 默认监听 | 访问方式 |
| --- | --- | --- |
| TLS 1.3 信令 | TCP 8443 | 证书固定、按设备令牌认证的 WebSocket |
| 私有 STUN 和 TURN | UDP 3478 | 仅允许具有活动信令会话的来源 IP |
| TURN 的 TCP 回退 | TCP 3478 | 仅允许具有活动信令会话的来源 IP |
| TURN 虚拟地址池 | 49160 至 49200 | 仅内存端口，无需开放公网防火墙 |
| 状态 | 同一 TLS 端口 | 仅本机 127.0.0.1 和部署密钥派生的管理令牌 |

服务器声明公网 IPv4，允许地址转换，外部与内部以上端口号须一致。只使用 `127.0.0.1` 初始化时，所有监听和客户端 ICE 候选地址限制在本机回环，供自动测试使用。线上运行要求两台 Mac 能同时访问该信令服务、已由应用互相允许连接。网络若对 WSS 与 TURN 采用不同出口地址，中继可能不可用。TLS 证书由本机首次部署时生成，有效期十年，客户端在发送令牌前校验完整 DER 的 SHA-256 指纹与有效期，拒绝重定向。

## 管理命令

所有命令默认读取 `/etc/inchspace-relay/config.json`。可在子命令后传 `-config <路径>`。配置文件包含密钥，只有文件所有者可读。部署程序使用 systemd 的 `LoadCredential` 将配置交给动态用户。服务端不需要独立的日志或状态目录。

```sh
inchspace-relay version
inchspace-relay init -host <公网IPv4> -port 8443 -turn-port 3478 -mbps 100
inchspace-relay -config /etc/inchspace-relay/config.json
inchspace-relay summary
inchspace-relay status
inchspace-relay info
inchspace-relay set-rate -mbps 100
inchspace-relay block -id <64位小写十六进制设备ID>
inchspace-relay unblock -id <64位小写十六进制设备ID>
```

- `init` 拒绝覆盖已有配置。`init` 和 `info` 仅向受信任的部署端输出单行 JSON，包含 `host`、`port`、`pin` 和 `token`。最后一个字段为随机生成的 32 字节部署密钥，以小写十六进制编码，禁止写入日志或发送给其他设备。
- `set-rate` 接受 1 至 10000 Mbps。`block` 与 `unblock` 按设备 ID 幂等更新最多 64 项的禁用列表。三者都原子保存配置并由安装程序重启服务后生效。重启清除已有 TLS 会话、TURN 票据及分配，已禁用设备无法重连。恢复允许后原有派生凭据有效。单独执行上述命令时也需要重启服务。
- `summary` 返回配置摘要和零统计，`status` 从运行中的服务读取同结构 JSON。字段有 `host`、`port`、`turn_port`、`version`、`pin`、`mbps`、`blocked`、`online`、`allocations`、`uptime`、`rx`、`tx`、`dropped`。`uptime` 按秒计。`rx` 和 `tx` 是服务启动以来虚拟 TURN 交换机接收及交付的加密数据报字节数。`dropped` 为限速、拥塞或撤权后丢弃的报文数。限速为双向合计，不含直接传输、TLS 信令和外层协议开销。ICE 探测也可创建 TURN 分配，分配数不等于中继中的文件数。
- 服务日志只向 stderr 输出 `{"event":"started"}` 等固定事件。事件值为 `started`、`stopped`、`joined`、`left`、`error`，不记录令牌、设备标识、SDP、网络地址或用户数据。

## 设备身份与信令

服务器和部署方采用同一派生方式。令牌字段、证书指纹和设备 ID 均为 64 位小写十六进制。

```text
deviceToken = lowercaseHex(HMAC-SHA256(hexDecode(masterToken), UTF8("inchspace-relay/1/" + deviceID)))
```

部署者通过应用现有的端到端加密公告，仅向目标 Mac 下发该设备的派生令牌。信令连接使用 `GET /v1/connect`，设置 `X-Inchspace-ID` 和 `Authorization: Bearer <deviceToken>`。允许同一部署下最多 8 台设备同时登录。同设备新会话替换旧会话，旧 TURN 分配随之关闭。

私有 WSS 消息限 64 KiB。`turn` 下发随机的 TURN 用户名、密码和端口。凭据每 4 分钟更新，5 分钟后不可创建新分配。在线会话已有的分配可以续期。TURN 拒绝非本服务地址和任意外连，转发仅发生在互相允许的不同设备所持有的活动分配之间。每台设备至多有 16 个分配。数据报按共享令牌桶调速，队列超过 1 秒或 1024 个报文时丢弃，交付前再次检查授权。

`allow` 更新本机授权，`peers` 返回在线 ID 与双方已同意的 ID。双方都可发起连接，ID 字典序较小的一端负责创建 WebRTC offer，另一端按需发 `connect`。`offer` 和 `answer` 交换携带 ICE 候选地址的 SDP，`close` 关闭指定会话。服务端始终从当前 TLS 会话确定来源。信令服务器可见设备 ID、来源 IP 和 ICE 协商信息。文件数据始终经 WebRTC DataChannel 传送，先由应用端到端加密，再由 DTLS 保护。

## Mac 子进程协议

stdin 与 stdout 采用 UTF-8 NDJSON，每行一个对象，EOF 退出。下列省略号仅示意字段内容。第一行为 `start`，其中 `token` 必须是本机的派生令牌。`peers` 缺省为空，后续的 `allow` 全量替换。`connect` 可选，`send` 自动按需协商。`disconnect` 关闭当前连接，撤销授权需更新 `allow`。

```jsonl
{"op":"start","id":"…","host":"203.0.113.5","port":8443,"pin":"…","token":"…","forceRelay":false,"peers":["…"]}
{"op":"allow","peers":["…"]}
{"op":"connect","peer":"…"}
{"op":"send","peer":"…","tag":"UUID","data":"base64"}
{"op":"disconnect","peer":"…"}
```

输出事件如下。

```jsonl
{"op":"ready"}
{"op":"peers","peers":["…"]}
{"op":"route","peer":"…","route":"p2p"}
{"op":"data","peer":"…","data":"base64"}
{"op":"error","tag":"UUID","error":"设备连接中断或超时"}
{"op":"route","peer":"…","route":"closed"}
{"op":"offline"}
```

`ready` 表示信令认证成功，`peers` 不含本机。`route` 取 `p2p`、`relay` 或 `closed`，按实际选中的 ICE 候选类型报告。`forceRelay` 启用时只接受中继候选。默认按 ICE 优先级尝试直连和中继。心跳周期 10 秒，超时 8 秒，掉线后按 1、2、4、8、15 秒的间隔重连，上限 15 秒。恢复时重发当前授权。子进程不自动重放正在发送的命令，应用端负责请求标识、统一截止时间、幂等与业务回执。

可靠有序的二进制 DataChannel 标签为 `inchspace-files/1`。每帧最多 16 KiB，前 8 字节为两个网络字节序 UInt32，分别记录完整长度与本帧偏移量。完整数据最大 36 MiB 加 37 字节应用层请求头。发送队列限制为 32 项与两份最大报文的总大小，SCTP 缓冲超过 512 KiB 暂停写入。等待双方授权约 5 秒，首次协商约 15 秒，单包写入约 42 秒。

## Mac 应用层扩展（Go 服务未改）

以下内容均位于 Swift 客户端的签名公告、HPKE 信封或 iCloud 云盘文件中，经现有 `send`/`data` 通道或文件同步传递。Go 中继服务、TLS/TURN、NDJSON 命令、DataChannel 分帧和子进程重连参数均未变化。

### 定向路由能力与旧公告降级

设备公告的签名正文新增可选的 `routes` 字典：每个目标设备一项，其值是用该目标设备公钥单独 HPKE 加密的 `route` 信封。路由能力包含版本 `1`、允许的 `local`/`relay`/`cloud` 传输集合、当前模式、是否已配置中继、中继是否在线、是否支持操作查询，以及本机是否限制该目标使用中继。路由字段只影响选路，不代替文件夹权限。

接收方只采用版本受支持且由对应目标公钥正确解开的项目。缺少 `routes` 的旧公告，或版本未知而无法解析的路由项目，退化为旧规则：沿用 `live` 能力、双方模式和本机同步状态决定局域网、私有中继及云盘回退；同时因未声明操作查询而不预留核对阶段。任何公告仍须先验证发布者身份、目标 ID、签名及时间窗口。

### 统一截止时间、子预算与竞速

- 文件调用默认总期限为 90 秒，从发送方开始处理时统一起算；实时尝试、云盘回退和结果核对不能各自重新计时。加密调用中的 `issued` 只允许相对当前时间偏差 20 秒以内，且不得超过 100 秒有效期；协助调用使用调用方给定的实时期限（默认 24 秒），不使用云盘。
- 若对方支持操作查询，发送方从总期限中预留 `min(8, max(1, 总秒数 × 0.15))` 秒；其余为工作预算。若计划包含云盘回退，实时阶段最多使用 `min(工作预算, min(30, 总秒数 × 0.45))` 秒，其中局域网子预算最多为 `min(实时预算, min(12, 总秒数 × 0.30))` 秒，私有中继使用实时阶段预算；无云盘回退时实时阶段使用全部工作预算。
- 局域网与私有中继同时可用时并发启动，采用第一条能按目标公钥解开、方向与 UUID 完全匹配且请求类型一致的回复；成功后取消另一任务。各路径的失败、取消与超时分别收敛，不会因单路普通失败掩盖另一路正在进行的尝试。实时阶段未得到回复且符合条件时，云盘阶段使用剩余工作预算；相邻两次文件轮询最多间隔 0.5 秒。
- 结果核对同样受原总期限约束。应先核对的状态优先走已允许的实时路径，最长占剩余时间的 `min(60%, 8 秒)`；仍有云盘预算时，剩余时间用于 `.inchqry`/`.inchsts`。

### 结构化错误与诊断

错误码为 `general`、`peerOffline`、`localOnly`、`peerLocalOnly`、`forcedRelay`、`blockedByPeer`、`blockedLocally`、`relayUnavailable`、`syncIncomplete`、`cloudFallbackUnavailable`、`timeout`、`routeUnavailable`、`routeConflict`、`peerUnsupported`、`operationUnknown`、`operationNotExecuted` 和 `expiredAnnouncement`。界面按固定码显示本地简体中文；连接诊断只持久化固定码和固定原因，不保存对端提供的自由文本。读取旧诊断文件时，未知或缺失的错误码也会归并为 `general` 的固定原因。

### 公告缓存、事件刷新与同步健康

云盘中每份 `.inchpeer` 的读取快照绑定设备号、inode、mode、所有者、链接数、大小、修改时间、状态时间和未下载标记，并在打开前后各自核对一次。元数据缓存键复用完整快照：文件未变化时不重新读取或解密；同名原子替换、内容写入或元数据变化会使缓存失效。单轮最多发现 64 台设备，目录总项数上限为 2048。

客户端使用 FSEvents 监听目录，0.35 秒系统延迟后再合并 180 毫秒内的通知；停止时以 generation 使旧回调失效并释放 stream 与安全作用域。页面可见、应用激活、系统唤醒、网络路径变化和用户操作会立即唤醒调度。活跃时每 3 秒检查；空闲且事件监听正常时按 3、6、12、24、48、60 秒退避；监听启动失败时公开降级状态，并以 15 秒为定时检查上限。

快照中的同步健康包含公告上传状态、最近发布时间、待处理请求数、最近成功时间、最近固定错误及连续失败次数。桥接配置、公告发布和回复写入中的单轮错误才累计为一次连续失败，达到 3 次标记为持久失败；成功轮次更新时间并归零计数。单次轮询错误保留上一份成功快照和设备列表，不全局关闭服务。连接诊断最多保存最近 64 项。

### 云盘清理与公告过期

原子发布先写入按账户标识 SHA-256 前 8 字节（16 位十六进制）命名的 `.inchspace-tmp-<16位十六进制>-<UUID>`，再在同一目录原子重命名。清理只删除超过 10 分钟、名称符合该前缀和 canonical UUID、属于当前用户、单链接、未下载且删除前完整元数据仍与读取快照一致的普通文件；旧的无归属 `.UUID` 文件保留不动。

发给本机的 `.inchreq`、`.inchres`、`.inchqry`、`.inchsts` 仅在名称符合 `<本机ID>_<canonical UUID>.<后缀>` 且超过 10 分钟时尝试清理；其他设备文件、`.icloud` 占位文件、符号链接和多链接文件保留。超过 30 天的 `.inchpeer` 必须先通过完整签名、目标 ID、未来时间容差和公告发布时间检查，再以读取时的完整快照复核后删除；核对后发生替换则放弃删除。

### 分块幂等、操作查询与崩溃恢复

- 超过 32 MiB 的实时文件按 2 MiB 分块，最大 32 GiB。每块包含总长、偏移、源文件 SHA-256 摘要和块校验。接收端以“共享目录标识、目标名称、总长、源文件摘要”派生唯一的 `.inchspace-part-<64位十六进制>` 暂存文件，要求当前用户、单链接、`0600` 和同一 inode；扩展属性记录已提交偏移及文件元数据。重复到达且已提交的块只回读校验，不追加、不重复修改时间；缺口、错序、篡改、源文件变化或未检查点尾部都会拒绝或回退。最后一个块完成后以 `RENAME_EXCL` 原子发布，不覆盖已有名称；同一共享目录最多保留 64 个活动暂存文件。
- 每次修改携带 UUID 操作 ID。接收端在执行非分块修改或上传最后一块前，先将包含请求指纹、签发时间、请求身份及可选结果的回执原子写入 journal，再执行并补写结果。相同操作 ID 与相同请求在已有确定回执时只返回原回执；非分块修改没有结果时不会再次执行，编号相同但请求内容不同则拒绝。解析“请求身份”时忽略数据、块校验与具体块偏移，保留操作、权限范围、路径、目标名称、修订和源文件摘要，因此分块之间不能偷换目标。
- 最终块的暂存检查点达到总长后保留 `vip.lylab.inchspace.part` 五字段标记，再以 `RENAME_EXCL` 原子发布；标记随 inode 移到目标文件。journal 结果持久化成功后才以 no-follow 方式复核 inode 并移除标记。若改名已完成但结果或清理未落盘，保留的标记用于证明发布完成；暂存文件仍存在时则证明尚未发布，外部同名文件、inode/UID/mode/nlink/size/mtime/serial 任一不匹配都为冲突且绝不覆盖。
- 发送端在尝试过投递但没有收到有效回复时，若对方公告声明支持操作查询，会发送加密的 `MacOperationQuery`（云盘文件为 `<对方ID>_<UUID>.inchqry`），接收端返回 `MacOperationStatus`（`<发送方ID>_<UUID>.inchsts`）。状态检查顺序为持久回执及身份、已保存回复/结果、分块暂存与已发布目标标记、内存中的分块进度或只读操作本身，结果为 `executed`、`failed`、`inProgress`、`notExecuted` 或 `unknown`。
- 只有 `notExecuted` 才允许客户端自动重发一次同一操作；`executed`/`failed` 返回已保存结果，`inProgress` 返回已提交偏移供分块续传，`unknown` 不自动重放修改并提示先刷新目录。结果未知时界面清空目录列表，直到刷新证明最终状态。未声明操作查询的旧对端不会进入该阶段。
- 崩溃恢复保持保守：非分块修改的 journal 已有请求身份但没有结果/保存回复时，重放和查询均按 `unknown` 处理，绝不再次执行。上传最后一块无结果时，只读查询可依据五字段标记返回 `inProgress`（尚在暂存）、`notExecuted`（暂存已完整但尚未发布，可安全重试）或 `executed`（目标 inode 与标记一致，已原子发布）；只有相同指纹的最终块重放才允许继续完成 `RENAME_EXCL` 发布，不能借查询触发普通修改重放。分块请求即使没有 journal，也能从暂存文件检查点恢复提交偏移。journal 保留 30 分钟、上限 2048 项，加载文件大小受限；内存分块进度在 30 分钟后过期并在达到 512 项时收敛到最近 384 项，操作身份绑定同样有期限、数量上限和持久化限制。
- journal 的新 `identity` 与 `outcome` 字段均为可选，旧文件可继续解码。旧记录缺少请求身份时按既有指纹与已保存回复保守匹配；无法确认结果时返回未知。旧的无归属 `.UUID` 临时文件不自动删除，避免把来源不明的文件误当成本版本写入残留。

## 回环验证

```sh
go vet ./...
go test -race ./...
CGO_ENABLED=0 GOOS=darwin GOARCH=arm64 go build -o /dev/null ./cmd/bridge
CGO_ENABLED=0 GOOS=linux GOARCH=amd64 go build -o /dev/null ./cmd/relay
```

测试只使用内存身份、临时配置和回环套接字。实际公网的 NAT 类型、端口策略和吞吐量取决于两台设备及所部署的服务器网络。
