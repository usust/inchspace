import Foundation

/// Manual addresses are independent of the automatically paired Macs.
struct MacLinkForm: Equatable {
    enum Route: String, CaseIterable {
        case local = "局域网", publicSSH = "公网 SSH"
    }

    let id: UUID
    var route: Route = .local
    var name: String
    var share: String
    var localHost = ""
    var publicHost = ""
    var port = "22"
    let requiresMigration: Bool

    init(_ device: MacLinkDevice, internet: Bool = false) {
        id = device.id
        name = device.name
        share = device.share
        requiresMigration = device.requiresMigration
        if let savedPort = device.publicSSHPort {
            route = .publicSSH
            publicHost = device.host
            port = String(savedPort)
        } else {
            if !requiresMigration { localHost = device.host }
            if internet { route = .publicSSH }
        }
    }

    var host: String {
        switch route {
        case .local: localHost
        case .publicSSH: publicHost
        }
    }

    func device() throws -> MacLinkDevice {
        var result = MacLinkDevice(id: id, name: name, host: host)
        switch route {
        case .local:
            result.share = share
        case .publicSSH:
            guard (1...5).contains(port.utf8.count), port.utf8.allSatisfy({ (48...57).contains($0) }),
                  let number = Int(port), (1...65535).contains(number) else {
                throw MacLinkError("请填写 1 到 65535 之间的 SSH 端口。")
            }
            result.publicSSHPort = number
        }
        let device = try result.validated()
        if route == .local && !device.allowsSystemSharing {
            throw MacLinkError("请填写内网地址，或在「我的 Mac」中自动发现设备。已有公网 SSH 入口时可选「公网 SSH」。")
        }
        return device
    }
}
