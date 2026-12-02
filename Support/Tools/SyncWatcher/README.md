# inchspace 实时文件监听程序

目前提供 Linux AMD64（x86_64），静态编译，不依赖 glibc、Python、Node.js 或第三方 Go 包。

## 自动安装（推荐）

在 Mac 软件中新建或编辑实时同步任务，选择目标服务器并填写远程目录，然后点击「安装到服务器…」。弹窗显示服务器、目录和运行用户；点击「安装并启动服务」后自动上传、校验和部署。

目标必须是 Linux AMD64，运行 systemd 且已安装 rsync；SSH 账号需要 root 或免密 sudo。不会收集或提示输入 sudo 密码，权限不足会显示安装失败原因。安装完成后保存同步任务即可。

每个远程目录对应一个 systemd 服务，运行用户为当前 SSH 用户。支持立即启动、开机启动、异常退出后重启。监听通过私有 Unix socket 提供事件，Mac 经 SSH 订阅，无需开放新网络端口。Mac 断开后服务继续监听，但文件只能在 Mac 在线且软件运行时传回；重连时会补同步。

## 手动安装

也可以在「下载监听程序」导出安装包并上传到服务器：

```sh
tar -xzf inchspace-sync-watch-linux-amd64.tar.gz
sha256sum -c SHA256SUMS
sudo sh ./install.sh --path /data/project --user capture
```

将 `/data/project` 和 `capture` 换为监听目录和 Mac 任务使用的 SSH 用户。服务只读取该目录，目标目录需允许该用户访问。不应让不同用户共享此目录的服务：socket 仅允许运行用户及 root 访问。

管理服务（目录对应的服务名由安装输出显示）：

```sh
ID=$(./inchspace-sync-watch --service-id --path /data/project)
sudo systemctl status "inchspace-sync-$ID.service"
sudo journalctl -u "inchspace-sync-$ID.service" -f
sudo systemctl restart "inchspace-sync-$ID.service"
sudo systemctl stop "inchspace-sync-$ID.service"
sudo systemctl disable "inchspace-sync-$ID.service"
# 删除服务，保留共享程序和同步文件：
sudo sh ./install.sh uninstall --path /data/project
```

Mac 暂停任务仅停止订阅和传输，不会停止服务器上的 systemd 服务。再次点击安装会更新程序并重启同目录服务。

没有 systemd 或管理员权限时，仍可仅安装程序：

```sh
install -m 0755 inchspace-sync-watch /your/writable/bin/inchspace-sync-watch
```

在任务中填写程序绝对路径。Mac 的 `--connect-or-watch` 优先连接该目录的后台服务；未安装服务时使用原有 SSH 会话监听，连接结束后退出。如果存在服务 unit 或运行目录但服务不可用，会报告错误并重连，避免悄悄绕过已安装服务。

## 行为与限制

- 递归使用 Linux inotify 监听目录，包括启动后新建、移动进来的子目录；不跟随符号链接。
- 将连续变更合并 800 毫秒后发出通知；持续写入时最多每 2 秒通知一次。实际传输完成时间取决于文件数量、大小、网络速度及 rsync 校验耗时。
- Mac 在监听建立后做一次补同步；每分钟再次检查，并在断线重连后补同步。同步期间出现新事件会再补一次，不并发写入同一个任务目录。
- 实时模式使用 rsync checksum，避免同一秒内同大小的文件修改被时间戳比较漏掉。每批事件会校验目录，超大目录的 CPU/I/O 开销需按实际情况评估。
- 10 秒一次心跳；Mac 检测失联后自动重连，重试间隔 2～30 秒。监听不可用时明确显示原因，可以手动切换为定时同步。
- inotify 队列溢出时通知 Mac 补同步，并重建监听；目录监听数量不足或权限错误会报错。可由管理员按需调整 `fs.inotify.max_user_watches` / `max_user_instances`。
- 监听根目录被移动、删除或卸载会退出并由 Mac 重试。NFS、部分网络文件系统及内核未报告的变更可能没有事件，依靠每分钟补查恢复一致性。
- 定时同步与实时同步均默认保留本地多余文件；「跟随删除」仅适用于专用本地文件夹。
- 当前不支持跳板机、双向同步和版本历史。

## 源码构建

在仓库根目录执行：

```sh
Support/Scripts/build-sync-watcher.sh
```

只依赖 Go 标准库。构建脚本固定 `GOOS=linux GOARCH=amd64 CGO_ENABLED=0`，将安装包写入 App 的 Downloads 资源目录。修改监听源码后，需重新构建安装包再构建 App。

在 Linux 上执行测试：

```sh
cd Support/Tools/SyncWatcher
go test -race ./...
```

## 协议 v1

stdout 是逐行 JSON；每条消息包含 `protocol: 1`、`type`，可选 `message`。类型为 `ready`、`change`、`rescan`、`heartbeat`、`error`。会话/订阅模式在 stdin EOF 时退出；systemd daemon 模式忽略 stdin EOF，通过 SIGINT、SIGTERM、SIGHUP 停止。事件仅通过本机私有 Unix socket 和 SSH 传输，不向外部服务发送数据。
