import Foundation // 提供注册表筛选字典与主运行循环。
import IOKit // 监听物理显示设备的创建和移除。
import IOKit.ps // 读取供电来源并订阅电源切换。
import OSLog // 记录物理端口监听未能完整注册的情况。

/// 同一时刻的物理外屏数与供电来源，用于判断工位是否已经全部断开。
struct DockConnection: Equatable { // 保留快照供相邻回调比较。
    let externalDisplays: Int // 只统计物理外接显示设备，排除内屏和虚拟屏。
    let displayServices: Int // 保留显示服务数用于排查端口已拔出而驱动尚未注销的情况。
    let onBattery: Bool // 只有系统明确切换到内建电池时才为真。
    var isDetached: Bool { externalDisplays == 0 && onBattery } // 工位拔线必须同时满足物理外屏为零和使用电池。
} // 工位连接状态定义结束。

/// 在主线程接收硬件增减和供电变化，启动时建立基线，之后只在通知到达时读取状态。
@MainActor final class DockConnectionMonitor { // 生命周期由无线协调器管理。
    var onChange: ((String) -> Void)? // 标明触发读取的通知来源，供决策日志还原顺序。
    private var port: IONotificationPortRef? // 承载物理显示设备的接入与移除通知。
    private var iterators: [io_iterator_t] = [] // 持有两个通知迭代器直到停止监听。
    private var portObservers: [io_object_t] = [] // 接收内建视频端口状态变化，包括显示服务仍然存在时的 HDMI 拔线。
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
        #if arch(arm64) // Apple 芯片在进入睡眠时可能延后销毁外屏服务。
        guard let physicalCount = physicalDisplayCount(displayServices: count) else { return nil } // 硬件读取中断时等待下一次通知，不能猜测已经拔线。
        #else // Intel 的显示服务计数保持原有语义。
        let physicalCount = count // Intel 使用排除了内屏的显示驱动枚举结果。
        #endif // 以下使用同一组工位判定条件。
        return DockConnection(externalDisplays: physicalCount, displayServices: count, onBattery: source == kIOPSBatteryPowerValue) // 同时记录物理计数与驱动计数。
    } // 工位快照读取结束。

    #if arch(arm64) // 原生 HDMI 和 USB-C 端口可以在显示配置提交前直接报告拔线。
    /// 遍历内建视频端口；每个端口的引用仅在回调期间有效，查询中断会让整份快照失效。
    private static func visitVideoPorts(_ visit: (io_service_t, String) -> Bool) -> Bool { // 同时服务于端口计数和属性通知注册。
        var iterator: io_iterator_t = 0 // 接收物理端口迭代器。
        guard IOServiceGetMatchingServices(kIOMainPortDefault, IOServiceMatching("IOPort"), &iterator) == KERN_SUCCESS else { return false } // 无法枚举与没有设备含义不同。
        defer { IOObjectRelease(iterator) } // 归还内核端口列表。
        while case let port = IOIteratorNext(iterator), port != 0 { // 内建端口在拔线后仍然可以读取。
            defer { IOObjectRelease(port) } // 当前回调结束后释放端口。
            guard property(port, "BuiltIn") as? Bool == true, let type = property(port, "PortTypeDescription") as? String, ["HDMI", "USB-C"].contains(type) else { continue } // 排除充电专口、读卡器及下游重复节点。
            guard visit(port, type) else { return false } // 已知端口缺少关键信号时不把它算作空口。
        } // 已检查所有原生视频输出端口。
        return IOIteratorIsValid(iterator) != 0 // 枚举中连接拓扑变化时放弃本次结果。
    } // 物理端口遍历结束。

    /// 读取指定服务的实时硬件属性；属性缺失时交给调用方保留未知状态。
    private static func property(_ service: io_service_t, _ name: String) -> AnyObject? { // 只读指定属性，不扫描设备详情或序列号。
        IORegistryEntryCreateCFProperty(service, name as CFString, kCFAllocatorDefault, 0)?.takeRetainedValue() // 获取一次由注册表发布的属性快照。
    } // 单项硬件属性读取结束。

    /// 根据 HDMI 热插拔引脚和 USB-C 的实际线缆及显示链路计数，已拔掉的端口优先于残留显示服务。
    private static func physicalDisplayCount(displayServices: Int) -> Int? { // 不依赖 WindowServer 在熄屏前处理完显示移除。
        var count = 0 // 累加已确认的物理显示链路。
        var foundPort = false // 老机器没有对应端口接口时保留原有驱动计数。
        var unresolved = false // 雷雳隧道等未提供直接显示链路的连接需要参考显示服务。
        let valid = visitVideoPorts { port, type in // 每次决策重新读取端口的实时状态。
            foundPort = true // 已发现本机提供的原生视频端口。
            if type == "HDMI" { // 内建 HDMI 可直接读取显示器的热插拔引脚。
                guard let high = property(port, "HDMI_HPD") as? Bool else { return false } // 缺少电平时等待下一次有效快照。
                if high { count += 1 } // 即使显示驱动仍在，低电平端口也不再计数。
                return true // HDMI 已获得明确结果。
            } // 其他受支持的物理端口是 USB-C。
            guard let connected = property(port, "ConnectionActive") as? Bool else { return false } // 系统未报告线缆状态时保持未知。
            guard connected else { return true } // 空的 USB-C 口可能残留显示标志，以实际线缆为准。
            var links: io_iterator_t = 0 // 有线缆时再区分直接视频传输和其他 USB 用途。
            guard IORegistryEntryGetChildIterator(port, kIOServicePlane, &links) == KERN_SUCCESS else { return false } // 拓扑尚未就绪时不提前关闭无线。
            defer { IOObjectRelease(links) } // 归还此端口的传输对象迭代器。
            var hasDisplayLink = false // 记录是否有可核对的直接显示链路。
            while case let link = IOIteratorNext(links), link != 0 { // 读取该端口的显示传输子节点。
                defer { IOObjectRelease(link) } // 每次循环都归还子节点。
                guard IOObjectConformsTo(link, "IOPortTransportStateDisplayPort") != 0 else { continue } // USB 数据或充电服务不代表外屏。
                hasDisplayLink = true // 该 USB-C 端口提供原生视频链路。
                switch property(link, "HPD_StateDescription") as? String { // 区分屏幕在位、拔出及过渡状态。
                case "High": count += 1 // 显示器在位，即使系统准备睡眠也要保留无线。
                case "Low": break // 此链路的显示器已经断开。
                default: return false // 电平未就绪不能推断为零台。
                } // 当前视频链路分类结束。
            } // 完成本端口枚举。
            if !hasDisplayLink { unresolved = true } // 兼容通过其他传输方式连接的显示器。
            return IOIteratorIsValid(links) != 0 // USB-C 接口并发拔插时等待下个事件。
        } // 已核实所有可识别的物理连接。
        guard valid else { return nil } // 不完整快照不会触发关闭。
        return foundPort && !unresolved ? count : max(count, displayServices) // 直连端口的物理结果优先，其他拓扑至少保留已知在位的屏幕数。
    } // 物理显示链路计数结束。
    #endif // Intel 继续沿用原有显示服务查询。

    /// 注册前后均在主线程操作；排空初始迭代器只启用通知，已有设备不算一次拔线。
    func start() -> Bool { // 注册失败时撤销已建立的资源。
        guard let newPort = IONotificationPortCreate(kIOMainPortDefault) else { return false } // 创建显示设备事件端口。
        port = newPort // 保存端口用于停止监听。
        IONotificationPortSetDispatchQueue(newPort, .main) // 保证回调与无线状态机串行。
        let context = Unmanaged.passUnretained(self).toOpaque() // 监听器的生命周期覆盖通知注册期。
        #if arch(arm64) // HDMI 引脚变化不一定伴随显示服务创建或销毁。
        let observed = Self.visitVideoPorts { service, _ in // 对每个内建视频端口额外订阅硬件通知。
            var observer: io_object_t = 0 // 保存此端口的订阅句柄。
            let result = IOServiceAddInterestNotification(newPort, service, kIOGeneralInterest, { context, _, _, _ in // 端口驱动通知到达后读取当前电平。
                guard let context else { return } // 只投递给仍在监听的实例。
                MainActor.assumeIsolated { Unmanaged<DockConnectionMonitor>.fromOpaque(context).takeUnretainedValue().onChange?("物理视频端口变化") } // 与供电、显示及睡眠回调串行。
            }, context, &observer) // 复用主队列通知端口。
            guard result == KERN_SUCCESS else { return false } // 让注册方知道监听范围不完整。
            portObservers.append(observer) // 停止监听时释放订阅。
            return true // 继续注册其余物理端口。
        } // 已尝试订阅所有内建视频端口。
        if !observed { Logger(subsystem: "com.local.CloseTargetApp", category: "SleepMonitor").error("部分物理端口通知未注册，将通过外屏、供电及睡眠通知重新核对端口") } // 局部失败不影响已有的事件来源。
        #endif // 原有显示服务和供电通知也会继续提供唤起机会。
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
        for observer in portObservers { IOObjectRelease(observer) } // 停止端口属性变化通知。
        portObservers.removeAll() // 支持停止后的再次注册。
        if let port { IONotificationPortDestroy(port); self.port = nil } // 最后销毁显示通知端口。
    } // 工位监控停止结束。
} // 工位连接监听器定义结束。
