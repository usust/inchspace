import CryptoKit
import Foundation
import Network

/// A fixed protocol for administering a single, user-selected relay. SSH passwords,
/// access keys and untrusted command output must never become UI text or log lines.
nonisolated enum MacRelayDeployment {
    enum Architecture: String { case amd64, arm64 }
    enum State: String { case empty, running, stopped, unhealthy }

    struct Settings: Equatable {
        let host: String
        let port: Int
        let turnPort: Int
        let mbps: Int

        init(host: String, port: Int, turnPort: Int = 3478, mbps: Int) throws {
            guard let ip = IPv4Address(host), host == ip.rawValue.map(String.init).joined(separator: "."),
                  MacRelayEndpoint.supported(ip) else { throw MacLinkError("请输入中继服务器的公网 IPv4 地址。") }
            guard (1024...65535).contains(port), port != 3478, port != turnPort,
                  (1024...65535).contains(turnPort), !(49160...49200).contains(turnPort) else {
                throw MacLinkError("请设置 1024 至 65535 之间的信令端口，避开 TURN 端口 3478。")
            }
            try validateRate(mbps)
            self.host = host
            self.port = port
            self.turnPort = turnPort
            self.mbps = mbps
        }
    }

    static func validateRate(_ value: Int) throws {
        guard (1...10000).contains(value) else { throw MacLinkError("限速需为 1 至 10000 之间的整数，单位为 Mbps。") }
    }

    struct Details: Decodable, Equatable {
        let host: String
        let port: Int
        let turnPort: Int
        let pin: String
        let mbps: Int
        let version: String
        let online: UInt64
        let allocations: UInt64
        let rx: UInt64
        let tx: UInt64
        let dropped: UInt64
        let uptime: UInt64
        let blocked: [String]?

        func matches(_ endpoint: MacRelayEndpoint?) -> Bool {
            guard let endpoint else { return false }
            return endpoint.pin == pin && endpoint.host == host && endpoint.port == port
        }
    }

    struct Inspection: Equatable {
        let arch: Architecture
        let systemd: Int
        let state: State
        let enabled: Bool
        let revision: String
        let details: Details?

        init(_ output: String) throws {
            let lines = output.split(whereSeparator: \.isNewline)
            guard output.utf8.count <= 8192, let line = lines.first else { throw invalidReply }
            let fields = line.split(separator: " ").map(String.init)
            guard fields.count == 6, fields[0] == "relay-v1", let arch = Architecture(rawValue: fields[1]),
                  let systemd = Int(fields[2]), systemd >= 247, let state = State(rawValue: fields[3]),
                  fields[4] == "yes" || fields[4] == "no" else { throw invalidReply }
            self.arch = arch
            self.systemd = systemd
            self.state = state
            enabled = fields[4] == "yes"
            revision = fields[5]
            if state == .empty {
                guard lines.count == 1, revision == "new", !enabled else { throw invalidReply }
                details = nil
                return
            }
            let decoder = JSONDecoder()
            decoder.keyDecodingStrategy = .convertFromSnakeCase
            guard lines.count == 2, isDigest(revision),
                  let value = try? decoder.decode(Details.self, from: Data(lines[1].utf8)),
                  isDigest(value.pin), value.version.wholeMatch(of: #/[0-9]{1,6}\.[0-9]{1,6}\.[0-9]{1,6}/#) != nil,
                  (value.blocked ?? []).count <= 64, (value.blocked ?? []).allSatisfy(isDigest),
                  (try? Settings(host: value.host, port: value.port, turnPort: value.turnPort, mbps: value.mbps)) != nil
            else { throw invalidReply }
            details = value
        }
    }

    enum Operation: Equatable {
        case inspect, install(Settings), update, start, restart, stop, rate(Int), uninstall, logs, info
        case access(deviceID: String, blocked: Bool)

        func arguments(after previous: Inspection?) throws -> [String] {
            if self == .inspect { return ["inspect"] }
            guard let previous else { throw stale }
            if case .install(let settings) = self {
                guard previous.state == .empty else { throw stale }
                return ["install", previous.revision, previous.arch.rawValue, settings.host, String(settings.port),
                        String(settings.turnPort), String(settings.mbps)]
            }
            guard previous.details != nil else { throw stale }
            switch self {
            case .update: return ["update", previous.revision, previous.arch.rawValue]
            case .start: return ["start", previous.revision]
            case .restart:
                guard previous.state == .running || previous.state == .unhealthy else { throw stale }
                return ["restart", previous.revision]
            case .stop: return ["stop", previous.revision]
            case .rate(let speed):
                try validateRate(speed)
                return ["rate", previous.revision, String(speed)]
            case .access(let deviceID, let blocked):
                guard isDigest(deviceID) else { throw MacLinkError("设备标识无效。") }
                return [blocked ? "block" : "unblock", previous.revision, deviceID]
            case .uninstall: return ["uninstall", previous.revision]
            case .logs: return ["logs", previous.revision]
            case .info: return ["info", previous.revision]
            case .inspect, .install: throw stale
            }
        }

        func response(_ result: ProcessResult, after previous: Inspection?) throws -> Response {
            guard result.status == 0 else { throw failure(result.status) }
            guard result.output.utf8.count <= 8192 else { throw invalidReply }
            switch self {
            case .info:
                guard let endpoint = try? JSONDecoder().decode(MacRelayEndpoint.self, from: Data(result.output.utf8)).validated(),
                      previous?.details?.matches(endpoint) == true else { throw invalidReply }
                return .endpoint(endpoint)
            case .logs:
                // Never display journal messages, even on an older or modified installation.
                let names = ["started": "服务启动", "stopped": "服务停止", "joined": "设备加入", "left": "设备离开", "error": "服务异常"]
                let events = result.output.split(whereSeparator: \.isNewline).suffix(30).compactMap { line -> String? in
                    guard let entry = try? JSONDecoder().decode([String: String].self, from: Data(line.utf8)),
                          entry.count == 1, let event = entry["event"] else { return nil }
                    return names[event]
                }
                return .logs(events)
            default:
                let value = try Inspection(result.output)
                if self != .inspect, value.arch != previous?.arch { throw stale }
                switch self {
                case .install(let settings):
                    guard value.state == .running, value.enabled, value.details?.host == settings.host,
                          value.details?.port == settings.port, value.details?.turnPort == settings.turnPort,
                          value.details?.mbps == settings.mbps else { throw invalidReply }
                case .uninstall:
                    guard value.state == .empty else { throw invalidReply }
                case .inspect: break
                default:
                    guard let old = previous?.details, let new = value.details, old.pin == new.pin,
                          old.host == new.host, old.port == new.port, old.turnPort == new.turnPort else { throw stale }
                    if case .rate(let speed) = self, new.mbps != speed { throw invalidReply }
                    if case .access(let device, let blocked) = self, (new.blocked ?? []).contains(device) != blocked { throw invalidReply }
                    if (self == .start || self == .restart || self == .update) && value.state != .running { throw invalidReply }
                    if self == .stop && value.state != .stopped { throw invalidReply }
                }
                return .inspection(value)
            }
        }
    }

    enum Response: Equatable {
        case inspection(Inspection), endpoint(MacRelayEndpoint), logs([String])
    }

    static let stale = MacLinkError("服务器或服务状态已改变，请重新检查环境再确认操作。")
    static let invalidReply = MacLinkError("无法验证中继服务返回的信息，请检查服务版本并重新检查环境。")
    static let missingPackage = MacLinkError("中继安装资源缺失或校验失败，请重新构建或安装寸空间。")

    private static func failure(_ status: Int32) -> MacLinkError {
        switch status {
        case 64: MacLinkError("安装参数无效，请检查公网地址、端口与限速。")
        case 65: MacLinkError("中继需要 Linux AMD64 或 ARM64 服务器。")
        case 66: MacLinkError("需要 systemd 247 或更高版本，及 journalctl、sha256sum、tar、gzip、flock 等系统工具。")
        case 67: MacLinkError("目标位置已有其他文件、权限异常或服务由外部管理。未覆盖现有内容。")
        case 68: stale
        case 1, 69: MacLinkError("操作未完成。请检查服务器是否允许 root 或免密 sudo，并重新检查环境。")
        case 70: MacLinkError("无法读取中继配置，请检查版本及配置文件权限。")
        case 71: MacLinkError("服务器未能验证安装包，请重新检查后重试。")
        case 72: MacLinkError("信令或 TURN 端口已被占用，请检查端口设置。")
        case 73: MacLinkError("变更未成功，已恢复原有服务和配置。请检查端口与系统日志。")
        case 74: MacLinkError("未能确认完整回滚或清理，请在服务器上检查服务与 /run/inchspace-relay-recovery.* 备份。")
        case 75: MacLinkError("服务启停失败，请检查中继状态和最近日志。")
        default: MacLinkError("SSH 会话中断或操作失败，请重新检查环境，确认中继状态。")
        }
    }

    private static func isDigest(_ value: String) -> Bool {
        value.utf8.count == 64 && value.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
    }

    struct Archive {
        let data: Data
        let digest: String

        init(data: Data, sidecar: String) throws {
            guard (1...64 * 1024 * 1024).contains(data.count), sidecar.utf8.count < 512,
                  sidecar.split(whereSeparator: \.isNewline).count == 1,
                  let hash = sidecar.split(whereSeparator: \.isWhitespace).first.map(String.init), isDigest(hash),
                  SHA256.hash(data: data).map({ String(format: "%02x", $0) }).joined() == hash else { throw missingPackage }
            self.data = data
            digest = hash
        }
    }

    struct Invocation {
        let command: String
        let input: Data

        @concurrent static func prepare(_ operation: Operation, after previous: Inspection?) async throws -> Self {
            let arguments = try operation.arguments(after: previous)
            switch operation {
            case .install, .update:
                guard let previous else { throw stale }
                let name = "inchspace-relay-linux-\(previous.arch.rawValue)"
                guard let url = Bundle.main.url(forResource: name, withExtension: "tar.gz"),
                      let checksum = Bundle.main.url(forResource: name, withExtension: "tar.gz.sha256")
                        ?? Bundle.main.url(forResource: name, withExtension: "sha256"),
                      let data = try? Data(contentsOf: url), let sidecar = try? String(contentsOf: checksum, encoding: .utf8)
                else { throw missingPackage }
                let archive = try Archive(data: data, sidecar: sidecar)
                return Self(arguments: ["-c", Self.unpack, "relay-package", archive.digest] + arguments, input: archive.data)
            default:
                guard let url = Bundle.main.url(forResource: "inchspace-relay-admin", withExtension: "sh"),
                      let script = try? Data(contentsOf: url), (1...128 * 1024).contains(script.count) else { throw missingPackage }
                return Self(arguments: ["-s", "--"] + arguments, input: script)
            }
        }

        private init(arguments: [String], input: Data) {
            // No password prompts on the data stream. Only fixed commands and validated,
            // quoted arguments are sent, and the archive is never written by the SSH user.
            let launch = """
            PATH=/usr/sbin:/usr/bin:/sbin:/bin
            export PATH
            if [ "$(id -u)" = 0 ]; then exec /bin/sh "$@"; fi
            command -v sudo >/dev/null || exit 69
            exec sudo -n /bin/sh "$@"
            """
            command = "exec /bin/sh -c " + ([launch, "relay-admin"] + arguments).map(FileSyncTask.shellQuote).joined(separator: " ")
            self.input = input
        }

        // Authenticate the complete compressed stream before tar sees any bytes. The
        // signed app supplies the expected digest independently of the inner manifest.
        static let unpack = #"""
        set -eu
        umask 077
        export LC_ALL=C PATH=/usr/sbin:/usr/bin:/sbin:/bin
        unset TAR_OPTIONS CDPATH GZIP
        stage=$(mktemp -d /tmp/inchspace-relay.XXXXXXXX) || exit 71
        trap 'rm -f -- "$stage/package" "$stage/install.sh" "$stage/SHA256SUMS" "$stage/inchspace-relay"; rmdir "$stage"' EXIT
        trap 'exit 71' HUP INT TERM
        cd "$stage"
        cat > package || exit 71
        printf '%s  package\n' "$1" | sha256sum --status -c - || exit 71
        shift
        [ "$(tar -tzf package | sort)" = "$(printf 'SHA256SUMS\ninchspace-relay\ninstall.sh')" ] || exit 71
        tar -tvzf package | awk 'substr($1,1,1)!="-" {exit 1} END {if (NR!=3) exit 1}' || exit 71
        tar --no-same-owner --no-same-permissions -xzf package || exit 71
        [ "$(sort SHA256SUMS)" = "$(sha256sum inchspace-relay install.sh | sort)" ] || exit 71
        /bin/sh ./install.sh "$@"
        """#
    }
}

extension MacRelayDeployment {
    /// An approval is specific to a saved login, the verified SSH key and one server snapshot.
    @MainActor struct Login: Equatable {
        let server: Server
        let credential: SSHCredential

        init(server: Server, credential: SSHCredential?) throws {
            guard server.jumpHostID == nil else { throw MacLinkError("部署需要直连服务器，请选择不使用跳板机的 SSH 登录。") }
            guard Server.isValidMacLoginUser(server.user), (1...65535).contains(server.port),
                  !server.host.hasPrefix("["), server.host == server.host.trimmingCharacters(in: .whitespacesAndNewlines),
                  MacLinkAddress.normalizedHost(server.host) != nil, let credential,
                  credential.serverID == server.id, credential.id == server.credentialID,
                  credential.authentication != .sshKey || !credential.keyPath.isEmpty else {
                throw MacLinkError("请检查服务器中的 SSH 用户名、地址、端口和登录凭据。")
            }
            self.server = server
            self.credential = credential
        }
    }

    @MainActor struct Check {
        let login: Login
        let hostID: String
        let inspection: Inspection

        func authorize(_ candidate: Login, verifiedHostID: String) throws {
            guard candidate == login, verifiedHostID == hostID else { throw stale }
        }

        func manages(_ endpoint: MacRelayEndpoint?, serverID: UUID?) -> Bool {
            serverID == login.server.id && inspection.details?.matches(endpoint) == true
        }
    }
}
