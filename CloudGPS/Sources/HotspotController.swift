import Darwin
import Foundation

/// 通过系统私有 Netrb.framework 控制个人热点。
/// Shortcuts 的「设定个人热点」动作最终就是调 NETRBClientCreate +
/// NETRBClientSetGlobalServiceState(1023/1022)。这里直接调用同一组符号，
/// 让松果 App 在纯 5G 下自己拉起 bridge100，再走本机 lockdownd 直连改定位。
enum HotspotController {
    private typealias CreateFn = @convention(c) (UnsafeRawPointer?, UnsafeRawPointer?, UnsafeRawPointer?) -> OpaquePointer?
    private typealias SetStateFn = @convention(c) (OpaquePointer?, UInt32) -> Bool
    private typealias GetStateFn = @convention(c) (OpaquePointer?, UnsafeMutablePointer<Int32>?, UnsafeMutablePointer<Int32>?) -> Bool
    private typealias DestroyFn = @convention(c) (OpaquePointer?) -> Void

    private static let lock = NSLock()
    private static var handle: UnsafeMutableRawPointer?
    private static var client: OpaquePointer?
    private static var createFn: CreateFn?
    private static var setStateFn: SetStateFn?
    private static var getStateFn: GetStateFn?
    private static var destroyFn: DestroyFn?

    private static let stateOn: UInt32 = 1023
    private static let stateOff: UInt32 = 1022

    private static func load() -> Bool {
        if client != nil { return true }
        let paths = [
            "/System/Library/PrivateFrameworks/Netrb.framework/Netrb",
            "/usr/lib/libnetrb.dylib"
        ]
        var h: UnsafeMutableRawPointer?
        for path in paths {
            h = dlopen(path, RTLD_NOW)
            if h != nil { break }
        }
        if h == nil {
            h = dlopen(nil, RTLD_NOW)
        }
        guard let h else {
            let message = dlerror().map { String(cString: $0) } ?? "unknown"
            NSLog("SONGGUO_HOTSPOT dlopen Netrb 失败：%@", message)
            return false
        }
        guard let createSym = dlsym(h, "NETRBClientCreate"),
              let setSym = dlsym(h, "NETRBClientSetGlobalServiceState") else {
            NSLog("SONGGUO_HOTSPOT 找不到 NETRBClientCreate / SetGlobalServiceState")
            return false
        }
        let create = unsafeBitCast(createSym, to: CreateFn.self)
        let setState = unsafeBitCast(setSym, to: SetStateFn.self)
        guard let newClient = create(nil, nil, nil) else {
            NSLog("SONGGUO_HOTSPOT NETRBClientCreate 返回空")
            return false
        }
        handle = h
        client = newClient
        createFn = create
        setStateFn = setState
        if let getSym = dlsym(h, "NETRBClientGetGlobalServiceState") {
            getStateFn = unsafeBitCast(getSym, to: GetStateFn.self)
        }
        if let destroySym = dlsym(h, "NETRBClientDestroy") {
            destroyFn = unsafeBitCast(destroySym, to: DestroyFn.self)
        }
        NSLog("SONGGUO_HOTSPOT NETRBClientCreate 成功")
        return true
    }

    @discardableResult
    static func setEnabled(_ enabled: Bool) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard load(), let client, let setStateFn else { return false }
        let state = enabled ? stateOn : stateOff
        let ok = setStateFn(client, state)
        var current: Int32 = 0
        var reason: Int32 = 0
        if let getStateFn {
            _ = getStateFn(client, &current, &reason)
        }
        NSLog("SONGGUO_HOTSPOT setEnabled(%d) state=%u -> ok=%d current=%d reason=%d",
              enabled ? 1 : 0, state, ok ? 1 : 0, current, reason)
        return ok
    }

    static func isEnabled() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard load(), let client, let getStateFn else { return false }
        var current: Int32 = 0
        var reason: Int32 = 0
        let ok = getStateFn(client, &current, &reason)
        NSLog("SONGGUO_HOTSPOT getState ok=%d current=%d reason=%d", ok ? 1 : 0, current, reason)
        return current == Int32(stateOn)
    }
}
