import Foundation

/// 松果网络 iOS 自签版内嵌的 PiP 定位刷新文案。
/// 原版 Reloc 的 `LocationRefreshPresenter` 依赖 `L10n.tr/format`；
/// 这里只保留画中画刷新引导需要的简体中文文案，避免引入整套原版语言包。
enum L10n {
    static let resolvedLanguageCode = "zh-Hans"
    static let isRTL = false

    private static let strings: [String: String] = [
        "pip.header": "松果定位刷新",
        "pip.step_badge": "第 %d 步",
        "pip.countdown.seconds": "%d 秒",
        "pip.countdown.now": "现在打开",
        "pip.preparing.headline": "准备定位刷新",
        "pip.preparing.subtitle": "即将打开系统「定位服务」设置",
        "pip.step1.headline": "关闭定位服务",
        "pip.step1.distant_subtitle_seconds": "先开飞行模式并彻底关闭Wi‑Fi→隐私与安全性→定位服务：关闭等%d秒再开",
        "pip.step1.subtitle_seconds": "左上角返回→隐私与安全性→定位服务：关闭等%d秒再开",
        "pip.step1.restore.subtitle": "左上角返回→隐私与安全性→定位服务：关闭片刻再开",
        "pip.step2.headline": "保持关闭定位服务",
        "pip.step2.subtitle": "等待系统清理旧定位缓存…",
        "pip.step3.enable.headline": "现在重新打开定位服务",
        "pip.step3.enable.subtitle": "保持飞行模式，在设置中打开定位服务总开关，外设会自动接管",
        "pip.step3.reopened.headline": "定位服务已打开",
        "pip.step3.reopened.subtitle": "正在重新连接外设定位…",
        "pip.step3.restoring.headline": "正在恢复真实定位",
        "pip.step3.restoring.subtitle": "请稍候…",
        "pip.step3.subscribed.headline": "系统已重新订阅外设",
        "pip.step3.subscribed.subtitle": "正在等待定位生效…",
        "pip.step3.retry_longer.headline": "请再刷新一次定位服务",
        "pip.step3.retry_longer.subtitle": "先开飞行模式并彻底关闭Wi‑Fi→定位服务：再关闭等%d秒再开",
        "pip.finish.succeeded.headline": "外设定位已生效",
        "pip.finish.succeeded.message": "外设定位已生效 ✓",
        "pip.finish.succeeded.far.message": "外设定位已生效 ✓ 请保持飞行模式并关闭 Wi‑Fi，恢复网络会被系统拉回真实位置",
        "pip.finish.cancelled.headline": "已取消定位刷新"
    ]

    static func tr(_ key: String) -> String {
        strings[key] ?? key
    }

    static func format(_ key: String, _ args: CVarArg...) -> String {
        String(format: tr(key), arguments: args)
    }
}