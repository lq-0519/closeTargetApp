import Foundation // 提供注册表筛选字典与主运行循环。
import IOKit // 监听物理显示设备的创建和移除。
import IOKit.ps // 读取供电来源并订阅电源切换。

/// 同一时刻的物理外屏数与供电来源，用于判断工位是否已经全部断开。
struct DockConnection: Equatable { // 保留快照供相邻回调比较。
    let externalDisplays: Int // 只统计物理外接显示设备，排除内屏和虚拟屏。
    let onBattery: Bool // 只有系统明确切换到内建电池时才为真。
} // 工位连接状态定义结束。

/// 在主线程接收硬件增减和供电变化，启动时建立基线，之后只在通知到达时读取状态。
@MainActor final class DockConnectionMonitor { // 生命周期由无线协调器管理。
    var onChange: ((String) -> Void)? // 标明触发读取的通知来源，供决策日志还原顺序。
    private var port: IONotificationPortRef? // 承载物理显示设备的接入与移除通知。
    private var iterators: [io_iterator_t] = [] // 持有两个通知迭代器直到停止监听。
    private var powerSource: CFRunLoopSource? // 只监听供电类型变化，不监听电量百分比。

    /// 按本机显示驱动选择硬件服务，Apple 芯片按外接端口匹配，Intel 内屏在枚举时排除。
    private static func displays() -> CFMutableDictionary? { // 每次创建新字典交给会消费它的 IOKit 接口。
        #if arch(arm64) // Apple 芯片的内外屏均由显示协处理器管理。
        guard let match = IOServiceMatching("DCPAVServiceProxy") as NSMutableDictionary? else { return nil } // 查找硬件显示端口。
        match[kIOPropertyMatchKey] = ["Location": "External"] // 只匹配实际接入外部端口的显示服务。
        return match as CFMutableDictionary // 返回带端口位置条件的匹配字典。
        #else // Intel 显示驱动通过 AppleDisplay 发布显示器。
        return IOServiceMatching("AppleDisplay") // 子类内建背光显示器在计数时跳过。
        #endif // 两类机器统一使用同一套通知和计数逻辑。
    } // 物理显示匹配条件构造结束。

    /// 每次从注册表和电源服务重新读取，查询失败返回未知，避免把读取失败当成拔线。
    static func snapshot() -> DockConnection? { // 同一入口也用于即将睡眠时的同步复核。
        guard let info = IOPSCopyPowerSourcesInfo()?.takeRetainedValue(), let match = displays() else { return nil } // 获取供电快照及外屏条件。
        let source = IOPSGetProvidingPowerSourceType(info).takeUnretainedValue() as String // 读取此快照实际使用的电源。
        guard source == kIOPSBatteryPowerValue || source == kIOPSACPowerValue else { return nil } // 未知供电和 UPS 都不认作电池拔线。
        var iterator: io_iterator_t = 0 // 接收这次枚举的硬件服务。
        guard IOServiceGetMatchingServices(kIOMainPortDefault, match, &iterator) == KERN_SUCCESS else { return nil } // 枚举失败时保留未知状态。
        defer { IOObjectRelease(iterator) } // 无论结果如何都归还枚举句柄。
        var count = 0 // 统计当前仍注册的物理外屏。
        while case let service = IOIteratorNext(iterator), service != 0 { // 遍历真实显示驱动服务。
            if IOObjectConformsTo(service, "AppleBacklightDisplay") == 0 { count += 1 } // 排除 Intel 内建屏幕。
            IOObjectRelease(service) // 归还当前硬件服务的引用。
        } // 所有外屏均已计数。
        guard IOIteratorIsValid(iterator) != 0 else { return nil } // 拓扑并发变化时等待下一次通知复核。
        return DockConnection(externalDisplays: count, onBattery: source == kIOPSBatteryPowerValue) // 返回完整工位状态。
    } // 工位快照读取结束。

    /// 注册前后均在主线程操作；排空初始迭代器只启用通知，已有设备不算一次拔线。
    func start() -> Bool { // 注册失败时撤销已建立的资源。
        guard let newPort = IONotificationPortCreate(kIOMainPortDefault) else { return false } // 创建显示设备事件端口。
        port = newPort // 保存端口用于停止监听。
        IONotificationPortSetDispatchQueue(newPort, .main) // 保证回调与无线状态机串行。
        let context = Unmanaged.passUnretained(self).toOpaque() // 监听器的生命周期覆盖通知注册期。
        for name in [kIOFirstMatchNotification, kIOTerminatedNotification] { // 分别监听物理接入和拔出。
            guard let match = Self.displays() else { stop(); return false } // 为每个订阅独立构造匹配条件。
            var iterator: io_iterator_t = 0 // 接收对应事件的通知句柄。
            let result = IOServiceAddMatchingNotification(newPort, name, match, { context, iterator in // 硬件状态变化时排空通知队列。
                MainActor.assumeIsolated { // IOKit 将此回调分派到主队列。
                    DockConnectionMonitor.drain(iterator) // 重新启用同一迭代器的后续通知。
                    guard let context else { return } // 只向有效监听器投递。
                    Unmanaged<DockConnectionMonitor>.fromOpaque(context).takeUnretainedValue().onChange?("外屏热插拔") // 通知协调器读取最新硬件状态。
                } // 主线程硬件回调结束。
            }, context, &iterator) // 绑定当前监听器。
            guard result == KERN_SUCCESS else { stop(); return false } // 不留下半注册的显示监听。
            iterators.append(iterator) // 保存迭代器以便取消订阅。
            Self.drain(iterator) // 激活通知，忽略注册前已有的事件。
        } // 两类热插拔通知均已注册。
        guard let source = IOPSCreateLimitedPowerNotification({ context in // 只在电池与外部供电切换时回调。
            guard let context else { return } // 确认监听器仍有效。
            MainActor.assumeIsolated { Unmanaged<DockConnectionMonitor>.fromOpaque(context).takeUnretainedValue().onChange?("供电变化") } // 在主运行循环重读两项条件。
        }, context)?.takeRetainedValue() else { stop(); return false } // 初始化失败时释放显示监听。
        powerSource = source // 保存运行循环事件源。
        CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes) // 菜单展开时也接收供电变化。
        return true // 两种事件来源均已就绪。
    } // 工位监控启动结束。

    /// IOKit 要求取完每个匹配事件才能继续通知，事件对象不跨回调保存。
    private static func drain(_ iterator: io_iterator_t) { // 同时用于启用和重新启用通知。
        while case let service = IOIteratorNext(iterator), service != 0 { IOObjectRelease(service) } // 逐一取出并释放驱动对象。
    } // 队列排空结束。

    /// 撤销两个事件源及其内核引用，可安全处理部分注册成功的情况。
    func stop() { // 资源释放顺序与注册顺序相反。
        if let powerSource { CFRunLoopSourceInvalidate(powerSource); self.powerSource = nil } // 移除供电事件源。
        for iterator in iterators { IOObjectRelease(iterator) } // 停止所有硬件匹配通知。
        iterators.removeAll() // 防止重复释放。
        if let port { IONotificationPortDestroy(port); self.port = nil } // 最后销毁显示通知端口。
    } // 工位监控停止结束。
} // 工位连接监听器定义结束。
