import Foundation

struct SigningInfo {
    struct Snapshot {
        let profileName: String?
        let teamName: String?
        let expirationDate: Date?

        var hasProvisioningProfile: Bool {
            expirationDate != nil
        }

        var isExpired: Bool {
            guard let expirationDate = expirationDate else { return false }
            return expirationDate.timeIntervalSinceNow <= 0
        }

        var daysRemaining: Int? {
            guard let expirationDate = expirationDate else { return nil }
            let seconds = expirationDate.timeIntervalSinceNow
            if seconds <= 0 { return 0 }
            return Int(ceil(seconds / 86400.0))
        }
    }

    static func load(bundle: Bundle = .main) -> Snapshot {
        guard let path = bundle.path(forResource: "embedded", ofType: "mobileprovision"),
              let raw = try? Data(contentsOf: URL(fileURLWithPath: path)),
              let text = String(data: raw, encoding: .isoLatin1),
              let start = text.range(of: "<plist"),
              let end = text.range(of: "</plist>", range: start.lowerBound..<text.endIndex),
              let plistData = String(text[start.lowerBound..<end.upperBound]).data(using: .utf8) else {
            return Snapshot(profileName: nil, teamName: nil, expirationDate: nil)
        }

        guard let parsed = try? PropertyListSerialization.propertyList(from: plistData, options: [], format: nil),
              let plist = parsed as? [String: Any] else {
            return Snapshot(profileName: nil, teamName: nil, expirationDate: nil)
        }

        return Snapshot(
            profileName: plist["Name"] as? String,
            teamName: plist["TeamName"] as? String,
            expirationDate: plist["ExpirationDate"] as? Date
        )
    }

    static let renewalGuide = """
自动续签（SideStore + 本地回环 VPN + 快捷指令）

1. 首次安装 SideStore
在 Windows 电脑下载 iloader，USB 连接 iPhone，解锁并在弹窗点「信任」；用和本 App 相同的 Apple ID 登录，按提示安装 SideStore 并写入配对文件（手机需先打开「设置 → 隐私与安全性 → 开发者模式」）。

2. 准备本地回环 VPN
LocalDevVPN 已在 2026-12 从 App Store 下架：之前装过可继续用，新装没有这个入口。
可用 Surge（5.23+，开增强模式）替代：新建模块并启用，加入下面的规则，然后连接 Surge：
[General]
ipv6-vif = disabled
tun-included-routes = %INSERT% 10.7.0.1/32
[IP Rewrite]
10.7.0.1 = reflect
注意：Surge 是付费 App，免费试用到期后需自行购买；Loon 也有人用同样规则，但未实测。

3. 用 SideStore 装本 App
SideStore 右上角登录同一 Apple ID；把「松果网络 iOS 自签版」未签名 IPA 用 SideStore 安装。SideStore 只能刷新由它安装的 App；如果和现在电脑签名的版本同时存在，确认 SideStore 版可用后再删除旧版，重新登录即可同步收藏。

4. 做一条续签快捷指令
打开「快捷指令」App → 新建快捷指令 → 依次添加：
• 设定 VPN → 连接（选择 LocalDevVPN 或 Surge）
• 等待 5 秒
• SideStore 提供的「刷新所有 App / Refresh All Apps」
• 设定 VPN → 断开
保存，先手动运行一次并允许所有权限，确认 SideStore 里剩余天数刷新为 7 天。

5. 定时自动跑
快捷指令底部「自动化」→ 右上角 + → 「特定时间」→ 选周一、周四 22:00（或你方便的时间）→ 关闭「运行前询问」→ 选择刚才的快捷指令。

注意
• 免费 Apple ID 的 7 天有效期规则不变；SideStore 只能刷新经它安装的 App，免费账号同时最多 3 个 App。
• 刷新时 App 会短暂退出；正在改定位时不要跑，刷新后重开 App 再点「改到此处」。
• iOS 大版本更新、还原手机或重置网络后，配对文件可能失效，需要用电脑重新跑一次 iloader。
• 在 SideStore 的「我的应用」里也可以手动点 7 DAYS 续签，效果和快捷指令相同。
"""

    static var renewalGuideText: String { renewalGuide }

    /// 云端重签后的自安装清单（HTTPS + itms-services）。
    static let webInstallManifestURL = "https://songguo.qd.je/cloud-gps/ota/manifest.plist"

    static var webInstallURL: URL? {
        let allowed = CharacterSet.alphanumerics
        guard let encoded = webInstallManifestURL.addingPercentEncoding(withAllowedCharacters: allowed) else {
            return nil
        }
        return URL(string: "itms-services://?action=download-manifest&url=\(encoded)")
    }
}