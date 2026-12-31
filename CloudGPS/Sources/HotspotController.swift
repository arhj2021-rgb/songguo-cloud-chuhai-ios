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
            "/System/Library/PrivateFrameworks/Netrb.framework/Versions/A/Netrb",
            "/usr/lib/libnetrb.dylib"
        ]
        var h: UnsafeMutableRawPointer?
        for path in paths {
            dlerror()
            h = dlopen(path, RTLD_LAZY)
            if h != nil {
                NSLog("SONGGUO_HOTSPOT dlopen 成功：%@", path)
                break
            }
            let err = dlerror().map { String(cString: $0) } ?? "unknown"
            NSLog("SONGGUO_HOTSPOT dlopen 失败 %@：%@", path, err)
        }
        if h == nil {
            h = dlopen(nil, RTLD_LAZY)
            NSLog("SONGGUO_HOTSPOT 改用 dlopen(nil) -> %d", h != nil ? 1 : 0)
        }
        guard let h else {
            let message = dlerror().map { String(cString: $0) } ?? "unknown"
            NSLog("SONGGUO_HOTSPOT dlopen Netrb 失败：%@", message)
            return false
        }
        dlerror()
        let createSym = sym(h, "NETRBClientCreate")
        let setSym = sym(h, "NETRBClientSetGlobalServiceState")
        guard let createSym, let setSym else {
            let err = dlerror().map { String(cString: $0) } ?? "unknown"
            NSLog("SONGGUO_HOTSPOT 找不到 NETRBClientCreate / SetGlobalServiceState：%@", err)
            return false
        }
        NSLog("SONGGUO_HOTSPOT 已找到 Netrb 符号")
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
        if let getSym = sym(h, "NETRBClientGetGlobalServiceState") {
            getStateFn = unsafeBitCast(getSym, to: GetStateFn.self)
        }
        if let destroySym = sym(h, "NETRBClientDestroy") {
            destroyFn = unsafeBitCast(destroySym, to: DestroyFn.self)
        }
        NSLog("SONGGUO_HOTSPOT NETRBClientCreate 成功")
        return true
    }

    /// Netrb 导出符号是 Mach-O 名字（带下划线），Apple 自己的软链接代码也是传 "_NETRBClientCreate"。
    private static func rawSym(_ handle: UnsafeMutableRawPointer?, _ name: String) -> UnsafeMutableRawPointer? {
        guard let handle else { return nil }
        return name.withCString { dlsym(handle, $0) }
    }

    private static func sym(_ handle: UnsafeMutableRawPointer, _ name: String) -> UnsafeMutableRawPointer? {
        if let p = rawSym(handle, name) { return p }
        if let p = rawSym(handle, "_" + name) { return p }
        let fallback = UnsafeMutableRawPointer(bitPattern: -2)
        if let p = rawSym(fallback, name) { return p }
        if let p = rawSym(fallback, "_" + name) { return p }
        return nil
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
