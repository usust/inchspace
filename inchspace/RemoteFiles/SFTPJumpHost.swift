import Foundation

struct SFTPJumpHost: Equatable, Sendable {
    let server: Server
    let credential: SSHCredential?

    static func validate(_ jump: SFTPJumpHost?, for target: Server) throws {
        guard target.jumpHostID == jump?.server.id else {
            throw RemoteFileError.processFailed("跳板机已移除或配置已更改，请重新选择跳板机。")
        }
        guard let jump else { return }
        guard jump.server.id != target.id, jump.server.jumpHostID == nil else {
            throw RemoteFileError.processFailed("SFTP 仅支持单层跳板机，请检查是否存在循环或多层跳转。")
        }
        // OpenSSH expands the destination host in a shell command for stdio forwarding.
        let hostCharacters = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: ".-:_"))
        for server in [jump.server, target] {
            guard !server.host.isEmpty, !server.host.hasPrefix("-"), server.host.unicodeScalars.allSatisfy(hostCharacters.contains),
                  !server.user.isEmpty, !server.user.hasPrefix("-"), !server.user.contains(where: { $0.isWhitespace || "\0:/".contains($0) }),
                  (1...65535).contains(server.port) else {
                throw RemoteFileError.processFailed("请检查目标服务器和跳板机的地址、用户名及端口。")
            }
        }
    }
}

extension ServerManager {
    func sftpJumpHost(for server: Server) throws -> SFTPJumpHost? {
        guard let id = server.jumpHostID else { return nil }
        let jump = servers.first { $0.id == id }.map {
            SFTPJumpHost(server: $0, credential: credential(for: $0))
        }
        try SFTPJumpHost.validate(jump, for: server)
        return jump
    }
}
