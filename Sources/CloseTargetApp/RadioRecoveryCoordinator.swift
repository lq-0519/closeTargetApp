import AppKit
import CoreGraphics
import Foundation
import OSLog

/// 一次无线管理的明确来源；合盖恢复允许开盖或转入外接屏工作模式，均须正常亮屏唤醒。
enum RadioSleepTrigger: String, Codable, Sendable {
    /// 软件菜单的睡眠、关机或重启按钮。
    case software
    /// 系统确认由新合盖状态变化引起的睡眠。
    case lid
    /// 合盖工位拔线，恢复时须开盖或接回能亮屏工作的物理外屏。
    case undocked // 与真正的合盖睡眠区分，支持拔线后尚未睡眠就重新接入。
}

/// 断网前原子保存的恢复凭据；沿用旧文件与字段，兼容升级前仅管理 Wi-Fi 的记录。
struct RadioRecoveryRecord: Codable, Sendable {
    /// 区分连续动作，防止旧异步任务清除新记录。
    let id: UUID
    /// 软件电源动作；合盖也按 sleep 保存。
    let action: PowerAction
    /// 合盖来源需要开盖或系统允许外接屏合盖工作，软件来源保持原有正常亮屏恢复规则。
    var trigger: RadioSleepTrigger
    /// 本次 Wi-Fi 接口名，不假定接口始终为 en0。
    let interfaceName: String
    /// 旧版本字段名称保留；失败时恢复原有 Wi-Fi 状态。
    let originalPowerOn: Bool
    /// 旧记录为 nil，升级恢复时不会意外操作从未关闭的蓝牙。
    let originalBluetoothPowerOn: Bool?
    /// 已发出电源请求；合盖在系统即将睡眠时直接置为 true。
    var requestSent: Bool
    /// 明确失败后还原原状态，正常唤醒则按用户要求打开。
    var rollback: Bool
    /// 两个设备独立保存完成状态，一个失败不会使另一个的进度丢失。
    var wifiPending: Bool
    /// 蓝牙待恢复标记；旧 Wi-Fi 记录默认为 false。
    var bluetoothPending: Bool

    /// 使用原字段名序列化，旧版本未完成的任务也可直接解码。
    private enum CodingKeys: String, CodingKey {
        case id, action, trigger, interfaceName, originalPowerOn, originalBluetoothPowerOn
        case requestSent, rollback, wifiPending, bluetoothPending
    }

    /// 创建新的双无线恢复任务，在实际关闭设备前完成落盘。
    init(action: PowerAction, trigger: RadioSleepTrigger, wifi: WiFiPowerSnapshot, bluetooth: Bool) {
        id = UUID(); self.action = action; self.trigger = trigger
        interfaceName = wifi.interfaceName; originalPowerOn = wifi.powerOn
        originalBluetoothPowerOn = bluetooth; requestSent = trigger != .software; rollback = false // 只有本应用按钮还需主动发送系统电源命令。
        wifiPending = true; bluetoothPending = true
    }

    /// 对新增字段使用明确的旧版本默认值，保留原恢复意图且不新增蓝牙动作。
    init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        id = try values.decode(UUID.self, forKey: .id)
        action = try values.decode(PowerAction.self, forKey: .action)
        trigger = try values.decodeIfPresent(RadioSleepTrigger.self, forKey: .trigger) ?? .software
        interfaceName = try values.decode(String.self, forKey: .interfaceName)
        originalPowerOn = try values.decode(Bool.self, forKey: .originalPowerOn)
        originalBluetoothPowerOn = try values.decodeIfPresent(Bool.self, forKey: .originalBluetoothPowerOn)
        requestSent = try values.decode(Bool.self, forKey: .requestSent)
        rollback = try values.decode(Bool.self, forKey: .rollback)
        wifiPending = try values.decodeIfPresent(Bool.self, forKey: .wifiPending) ?? true
        bluetoothPending = try values.decodeIfPresent(Bool.self, forKey: .bluetoothPending) ?? (originalBluetoothPowerOn != nil)
    }

    /// 正常唤醒打开 Wi-Fi；失败或未发出请求时保持用户原来的状态。
    var wifiRestorationPower: Bool { requestSent && !rollback ? true : originalPowerOn }
    /// 正常唤醒打开蓝牙；旧记录的 nil 状态不会被调用方恢复。
    var bluetoothRestorationPower: Bool { requestSent && !rollback ? true : (originalBluetoothPowerOn ?? false) }
}

/// 管理软件电源操作和合盖睡眠的无线关闭与恢复；开盖空闲睡眠没有恢复凭据，因此无开关动作。
@MainActor
final class RadioRecoveryCoordinator {
    /// 状态文本供设置与菜单展示，仅在事件发生时更新。
    var onStatusChange: ((String) -> Void)?
    /// 忙碌状态或待恢复记录变化时刷新菜单可用性。
    var onStateChange: (() -> Void)?
    /// 两项无线均自动恢复并清除凭据后调用一次；手动恢复、回滚和旧 Wi-Fi 单项记录不调用。
    var onAutomaticRecoveryComplete: ((UUID) -> Void)?
    /// 系统抢先睡眠时取消尚未发送的软件电源动作；返回任务供合盖关闭等待其退出。
    var onUnrequestedSleep: (() -> Task<Void, Never>?)?
    /// 成功恢复两个设备后才移除持久化记录。
    private(set) var pendingRecord: RadioRecoveryRecord?
    /// 损坏凭据不能被新任务静默覆盖。
    private(set) var storageError: String?
    /// 状态切换期间禁止并发按钮操作。
    private(set) var isBusy = false { didSet { onStateChange?() } }
    /// 准备任务可能在等待驱动或供电通知，这段时间也须禁止菜单发起并行操作。
    var isHandlingRadios: Bool { isBusy || preparationTask != nil } // 覆盖睡前准备以及实际读写设备的阶段。
    /// Wi-Fi 与蓝牙分别在独立 actor 中调用驱动。
    private let wifi: any WiFiPowerControlling
    /// 蓝牙控制接口可注入离线验证替身。
    private let bluetooth: any BluetoothPowerControlling
    /// 总开关实时查询入口，关闭总开关不阻断已存在的恢复任务。
    private let isEnabled: () -> Bool
    /// 仅检查显示器是否正常亮起，不扫描网络。
    private let displayIsAwake: () -> Bool
    /// 原子保存到原有 Application Support 文件，保持升级兼容。
    private let recordURL: URL
    /// 消费物理合盖边沿，排除闲置睡眠与后台维护睡眠。
    private var lidPolicy: LidSleepPolicy
    /// IOKit 事件源与整个协调器同生命周期。
    private let monitor = SystemSleepMonitor()
    /// 订阅物理显示器与电源变化，监听持续时间与应用相同。
    private let dockMonitor = DockConnectionMonitor() // 两条线以任意顺序拔出都能重新判断。
    /// 最近一次成功读取的工位状态，用于变化日志和去重。
    private var dockState: DockConnection? // 无法读取硬件时保留未知。
    /// 见过接电且有物理外屏的工位后保持到拔线完成，跨越只拔了一根线的中间状态。
    private var wasDocked = false // 启动在裸机电池模式时不会触发关闭。
    /// 收到真正的睡眠通知后只允许正常亮屏解除限制，独立拔线不要求先睡一轮。
    private var awaitingScreenWake = false // 防止后台维护唤醒重新打开无线。
    /// 同一关闭任务可能被拔线与多次系统睡眠回调共用，系统回执统一按时放行。
    private var sleepCompletions: [() -> Void] = [] // 仅保存尚未确认的睡眠回调。
    /// 仅在两个无线开关都已确认关闭时记录任务号，部分失败在后续睡眠通知中可重试。
    private var closedRecordID: UUID? // 避免误把已落盘的恢复记录当成关闭成功。
    /// AppKit 屏幕和唤醒通知令牌。
    private var observers: [NSObjectProtocol] = []
    /// 必须观察到真正睡眠或加载旧凭据，才能由正常唤醒恢复。
    private var recoveryArmed = false
    /// 新睡眠清除该标记，后台唤醒即使显示状态滞后也不能恢复。
    private var screenWakeObserved = false
    /// 合并正常唤醒通知，仅保留一个恢复任务。
    private var recoveryTask: Task<Void, Never>?
    /// 合盖睡眠前的短期关闭任务，可因时间预算用尽取消。
    private var preparationTask: Task<Void, Never>? { didSet { onStateChange?() } } // 从创建准备任务起同步更新菜单可用性。
    /// 合盖关闭的处理预算，默认八秒；离线验证可注入短预算覆盖超时和迟到回调。
    private let preparationBudgetNanoseconds: UInt64
    /// 合盖关闭最多延迟睡眠八秒，绝不等待系统默认三十秒超时。
    private var preparationTimeout: Task<Void, Never>?
    /// 软件请求后没有实际睡眠时的一次性回滚保护。
    private var requestWatchdog: Task<Void, Never>?
    /// 开启功能时只初始化一次蓝牙接口，避免第一次合盖才等待新增的系统授权。
    private var initializationTask: Task<Void, Never>?
    /// 已完成初始化后设置其他选项不再读取控制器；不创建常驻轮询。
    private var bluetoothInitialized = false
    /// 用于记录动作来源、关闭失败与独立恢复结果。
    private let logger = Logger(subsystem: "com.local.CloseTargetApp", category: "RadioRecovery")

    /// 默认使用真实控制器；状态和文件可注入，验证流程不需要实际睡眠或断网。
    init(wifi: any WiFiPowerControlling = WiFiPowerController(),
         bluetooth: any BluetoothPowerControlling = BluetoothPowerController(),
         recordURL: URL? = nil, isEnabled: @escaping () -> Bool = { true },
         initialLidState: (closed: Bool, causesSleep: Bool)? = nil,
         preparationBudgetNanoseconds: UInt64 = 8_000_000_000,
         displayIsAwake: @escaping () -> Bool = RadioRecoveryCoordinator.hasAwakeDisplay) {
        self.wifi = wifi; self.bluetooth = bluetooth; self.isEnabled = isEnabled
        self.recordURL = recordURL ?? FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("CloseTargetApp/wifi-recovery.json")
        self.displayIsAwake = displayIsAwake
        self.preparationBudgetNanoseconds = preparationBudgetNanoseconds
        let state = initialLidState ?? SystemSleepMonitor.lidState() ?? (false, false)
        lidPolicy = LidSleepPolicy(closed: state.closed, causesSleep: state.causesSleep)
        do {
            if FileManager.default.fileExists(atPath: self.recordURL.path) {
                pendingRecord = try JSONDecoder().decode(RadioRecoveryRecord.self, from: Data(contentsOf: self.recordURL))
                recoveryArmed = true; screenWakeObserved = true
            }
        } catch { storageError = "读取无线恢复记录失败：\(error.localizedDescription)" }
    }

    /// 注册事件而非常驻计时器；普通启动没有待恢复记录时不会操作无线设备。
    func start() {
        guard observers.isEmpty else { return }
        let center = NSWorkspace.shared.notificationCenter
        observers.append(center.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.restoreIfAwake() }
        })
        observers.append(center.addObserver(forName: NSWorkspace.screensDidWakeNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.screensDidWake() }
        })
        monitor.onLidChange = { [weak self] in self?.lidChanged(closed: $0, causesSleep: $1) }
        monitor.onWillSleep = { [weak self] reason, complete in // 由同一决策入口消费合盖通知和本轮系统睡眠原因。
            guard let self else { complete(); return }
            self.systemWillSleep(reason: reason, complete: complete) // 等待关闭任务结束后再确认睡眠。
        }
        monitor.onDidWake = { [weak self] in self?.restoreIfAwake() }
        monitor.onError = { [weak self] in self?.report($0) }
        monitor.start()
        dockMonitor.onChange = { [weak self] event in self?.dockChanged(event) } // 硬件或供电任一变化都重读完整状态。
        if !dockMonitor.start() { logger.error("工位热插拔监听注册失败，仍保留系统睡眠监听") } // 注册异常可从统一日志定位。
        dockChanged("启动基线") // 识别已经在使用的工位，不把启动在电池上当成拔线。
        initializeIfEnabled()
        if let storageError { report(storageError) }
        restoreIfAwake()
    }

    /// 退出时保留凭据并放行任何未完成的睡眠通知，不在系统关机中重新打开设备。
    func stop() {
        observers.forEach { NSWorkspace.shared.notificationCenter.removeObserver($0) }
        observers.removeAll(); monitor.stop()
        dockMonitor.stop() // 在释放协调器前停止物理显示和供电通知。
        finishSleepNotifications() // 清除已由监听器放行的回执。
        recoveryTask?.cancel(); preparationTask?.cancel(); preparationTimeout?.cancel(); requestWatchdog?.cancel()
        initializationTask?.cancel()
    }

    /// 软件启动或总开关打开时，在亮屏阶段完成接口初始化及首次授权，不改变无线开关。
    func initializeIfEnabled() {
        guard isEnabled(), !bluetoothInitialized, initializationTask == nil else { return }
        initializationTask = Task { [weak self] in
            guard let self else { return }
            defer { self.initializationTask = nil }
            do {
                _ = try await self.bluetooth.powerOn()
                self.bluetoothInitialized = true
                self.logger.info("Bluetooth interface initialized while awake")
            } catch {
                if !Task.isCancelled { self.report("蓝牙初始化失败：\(error.localizedDescription)") }
            }
        }
    }

    /// 更新盖子策略并复核工位；单独合盖且仍有外屏时不会启动拔线关闭。
    func lidChanged(closed: Bool, causesSleep: Bool) {
        lidPolicy.update(closed: closed, causesSleep: causesSleep)
        logger.notice("合盖回调 合盖=\(closed) 合盖可睡眠=\(causesSleep) 待合盖标记=\(self.lidPolicy.pendingClose)") // 记录回调顺序和提前或迟到的合盖标记。
        dockChanged("合盖回调") // 开盖或快速拔线时也使用最新物理连接状态。
        // 接入外接屏后可能保持合盖；策略变化与亮屏通知无论先后到达，都应重新检查恢复。
        if lidPolicy.permitsUserWake { restoreIfAwake() }
    }

    /// 通过工位历史和当前三项条件识别拔线，重复通知复用原任务，不对音频设备注册监听。
    private func dockChanged(_ event: String) { // 所有回调都在主线程串行处理。
        guard let state = DockConnectionMonitor.snapshot() else { // 读取失败时不能认定物理外屏已移除。
            dockState = nil // 开盖以外的恢复也需等待有效状态。
            logger.notice("工位回调 来源=\(event, privacy: .public) 跳过：硬件状态未知") // 记录缺失信号。
            return // 保留上次工位历史供下一次事件复核。
        } // 已获取电源与真实外屏数量。
        let changed = dockState != state // 同一批硬件重复通知只记录一次快照变化。
        dockState = state // 在唤醒或睡眠判断之前发布最新状态。
        if !lidPolicy.closed { wasDocked = false } // 开盖退出上一轮工位，避免下次合盖消费旧拔线。
        if lidPolicy.closed && state.externalDisplays > 0 && !state.onBattery { wasDocked = true } // 建立合盖、接电、外接屏工作的基线。
        if changed || event == "合盖回调" { // 保存可排查决策的状态，同时避免重复硬件日志。
            logger.notice("工位回调 来源=\(event, privacy: .public) 合盖=\(self.lidPolicy.closed) 物理外屏=\(state.externalDisplays) 显示服务=\(state.displayServices) 电池供电=\(state.onBattery) 曾接工位=\(self.wasDocked) 无线管理=\(self.isEnabled())") // 对照物理状态和滞后的驱动数量可以定位拔线误判。
        } // 完成本次决策快照记录。
        if wasDocked && state.isDetached { // 工位切换必须满足和睡前复核相同的两个条件。
            if lidPolicy.closed && isEnabled() { // 合盖且无线管理打开时才能新建任务。
                let interrupted = pendingRecord?.requestSent == true ? nil : onUnrequestedSleep?() // 等待尚未发出的软件动作退出，避免两边同时写开关。
                beginPreparation(trigger: .undocked, interruptedSoftware: interrupted) // 与即将睡眠事件共用同一份恢复记录和关闭任务。
            } else { // 开盖拔线或关闭总开关只更新基线。
                wasDocked = false // 不把旧拔线留给下次开盖或设置变化。
                logger.notice("跳过工位关闭：已开盖或未开启无线管理") // 便于区分状态变化和执行关闭。
            } // 拔线条件已经完成判断。
        } // 即使当前不触发关闭，也可能刚接回了外屏。
        restoreIfAwake() // 接回物理外屏时重新检查正常恢复条件。
    } // 工位状态决策结束。

    /// 软件操作先保存两个设备原状态，再关闭；失败由调用方回滚并取消电源操作。
    func prepare(for action: PowerAction, trigger: RadioSleepTrigger = .software) async throws {
        guard pendingRecord == nil, storageError == nil, !isBusy else { throw WiFiPowerError.recoveryPending }
        isBusy = true
        defer { isBusy = false }
        let snapshot = try await wifi.snapshot()
        let originalBluetooth = try await bluetooth.powerOn()
        try Task.checkCancellation()
        if trigger == .undocked { try confirmUndockedBeforeWrite() } // 两个驱动读回期间可能接回屏幕，落盘前再核实条件。
        let record = RadioRecoveryRecord(action: action, trigger: trigger, wifi: snapshot, bluetooth: originalBluetooth)
        try save(record)
        recoveryArmed = trigger != .software // 拔线和系统合盖均由外部事件直接建立恢复意图。
        if trigger == .software { screenWakeObserved = false }
        report("正在关闭 Wi-Fi 和蓝牙")
        try await closeRadios(record)
        report("Wi-Fi 和蓝牙已关闭")
    }

    /// 保存正常恢复意图，软件电源请求未进入睡眠时只创建一次三十秒回滚保护。
    func markRequestSent() throws {
        guard var record = pendingRecord else { return }
        record.requestSent = true; try save(record)
        let identifier = record.id
        requestWatchdog?.cancel()
        requestWatchdog = Task { [weak self] in
            do { try await Task.sleep(nanoseconds: 30_000_000_000) } catch { return }
            guard let self, self.pendingRecord?.id == identifier, !self.recoveryArmed else { return }
            self.report("电源请求未进入睡眠，正在还原无线状态")
            await self.rollbackAfterFailure()
        }
    }

    /// 明确的软件操作失败恢复原状态，不把用户原本关闭的设备打开。
    func rollbackAfterFailure() async {
        requestWatchdog?.cancel()
        guard var record = pendingRecord else { return }
        record.rollback = true
        do { try save(record) } catch { pendingRecord = record; report("保存回滚记录失败：\(error.localizedDescription)") }
        recoveryArmed = true
        await restore(automatic: false)
    }

    /// 真正进入睡眠时结合本轮原因与物理工位状态选取关闭来源，允许电源通知略晚于睡眠回调。
    func systemWillSleep(reason: String? = nil, complete: @escaping () -> Void = {}) { // 回执由同一关闭任务集中确认。
        let enabled = isEnabled() // 固定本次回调看到的总开关。
        let hadEdge = lidPolicy.pendingClose // 记录消费前的标记，便于核对通知顺序。
        let lidSleep = lidPolicy.consumeSleep(enabled: enabled) // 继续支持原有的物理合盖路径。
        let closed = SystemSleepMonitor.lidState()?.closed ?? lidPolicy.closed // 即使合盖回调晚到，也能识别系统确认的合盖睡眠。
        let state = DockConnectionMonitor.snapshot() // 在睡前直接读取硬件，不等待热插拔回调排队。
        var trigger: RadioSleepTrigger? // 只有已确认的合盖或工位拔线才新建关闭任务。
        if enabled && closed { // 外部普通睡眠继续沿用原有处理。
            if wasDocked && (lidSleep || reason == "Clamshell Sleep" || state?.isDetached == true) { // 即将睡眠只提前启动复核，不能替代电池和端口条件。
                trigger = .undocked // 准备时再复核最后一台屏和电池，两种拔线顺序都适用。
            } else if (lidSleep || reason == "Clamshell Sleep") && state?.externalDisplays == 0 { // 普通合盖同样须明确没有物理外屏，未知状态不执行关闭。
                trigger = .lid // 延续已有的合盖睡眠行为。
            } // 其余睡眠不创建无线任务。
        } // 睡眠来源判断结束。
        logger.notice("睡眠决策 原因=\(reason ?? "未知或重复", privacy: .public) 合盖=\(closed) 原标记=\(hadEdge) 曾接工位=\(self.wasDocked) 外屏=\(state?.externalDisplays ?? -1) 供电=\(String(describing: state?.onBattery), privacy: .public) 管理=\(enabled) 来源=\(trigger?.rawValue ?? "无", privacy: .public) 已有记录=\(self.pendingRecord != nil)") // 保留按时间排序的完整决策依据。
        let interruptedSoftware = pendingRecord?.requestSent == true ? nil : onUnrequestedSleep?()
        requestWatchdog?.cancel(); screenWakeObserved = false; recoveryTask?.cancel()
        awaitingScreenWake = true // 从这一刻起，只有正常亮屏才能自动恢复。
        sleepCompletions.append(complete) // 即便拔线任务先开始，系统也要等该任务完成。
        beginPreparation(trigger: trigger, interruptedSoftware: interruptedSoftware) // 合盖睡眠和拔线通知统一执行工位复核。
    } // 真正睡眠的事件处理结束。

    /// 把拔线和睡眠合并为一次有时间上限的操作；已有准备任务接管所有后续系统回执。
    private func beginPreparation(trigger: RadioSleepTrigger?, interruptedSoftware: Task<Void, Never>? = nil) { // 没有来源时只处理已有记录。
        if let preparationTask { // 处理通知倒序或同一批重复通知。
            logger.notice("合并关闭请求：已有准备任务，待确认睡眠通知=\(self.sleepCompletions.count)") // 日志中可区分复用与跳过。
            if preparationTask.isCancelled { finishSleepNotifications() } // 超时后的迟到通知不再等待驱动。
            return // 同一时刻只启动一次关闭。
        } // 当前没有正在执行的关闭操作。
        guard trigger != nil || pendingRecord != nil else { // 原因未命中且没有遗留无线记录。
            logger.notice("跳过关闭：未命中合盖或工位拔线条件且无待恢复记录") // 明确记录系统睡眠被放行的原因。
            finishSleepNotifications(); return // 普通睡眠立即确认。
        } // 继续准备新的或已存在的恢复任务。
        recoveryArmed = true // 外部睡眠请求已经确认，拔线也需要后续自动恢复。
        if let record = pendingRecord, record.requestSent, closedRecordID == record.id, recoveryTask == nil, interruptedSoftware == nil, !isBusy { // 只复用已确认关闭且软件请求已经提交的任务。
            logger.notice("跳过重复关闭：记录=\(record.id.uuidString, privacy: .public) 两项无线已关闭") // 区分真正关闭与仅落盘。
            finishSleepNotifications(); return // 立即确认已经准备好的睡眠。
        } // 未完成或中断过的任务可以重试。
        let interruptedRecovery = recoveryTask
        interruptedRecovery?.cancel() // 正在恢复时先停止旧方向的操作。
        preparationTask = Task { [weak self] in
            guard let self else { return } // 停止监听时会统一放行剩余回执。
            defer {
                self.preparationTimeout?.cancel(); self.preparationTimeout = nil
                self.preparationTask = nil; self.finishSleepNotifications(); self.restoreIfAwake() // 放行睡眠并照顾快速重新接入。
            }
            await interruptedRecovery?.value
            await interruptedSoftware?.value
            do {
                try Task.checkCancellation()
                if trigger == .undocked || self.pendingRecord?.trigger == .undocked { // 新任务和中途重试都不能绕过实际外屏及供电状态。
                    var state = DockConnectionMonitor.snapshot() // 端口已断开时立即继续。
                    for _ in 0..<8 { // 仅在本轮准备阶段留出最多一点六秒让两根线和供电状态依次到达。
                        if state?.isDetached == true { break } // 任一轮确认两项条件便结束等待。
                        try await Task.sleep(nanoseconds: 200_000_000) // 可取消的等待计入原有八秒睡眠预算。
                        state = DockConnectionMonitor.snapshot() // 直接核实物理热插拔状态，不等待显示服务销毁。
                    } // 确认窗口结束后采用最后的硬件读数。
                    let closed = SystemSleepMonitor.lidState()?.closed == true // 在异步等待结束后再次确认没有开盖。
                    guard self.isEnabled(), closed, state?.isDetached == true else { // 有一台外屏、仍在接电或数据未知时均放行睡眠并保留无线。
                        self.logger.notice("跳过工位关闭：复核合盖=\(closed) 管理=\(self.isEnabled()) 物理外屏=\(state?.externalDisplays ?? -1) 显示服务=\(state?.displayServices ?? -1) 电池=\(String(describing: state?.onBattery), privacy: .public)") // 记录跳过时的物理和驱动计数。
                        return // 由统一出口放行系统睡眠。
                    } // 确认用户已经合盖离开工位。
                } // 普通合盖无需等待供电变化。
                if let existing = self.pendingRecord {
                    if self.isEnabled() || !existing.requestSent {
                        self.isBusy = true
                        defer { self.isBusy = false }
                        var reset = existing
                        if let trigger, reset.trigger != .undocked { reset.trigger = trigger } // 重试拔线记录时保留端口和电池限制。
                        reset.requestSent = true
                        reset.wifiPending = true; reset.bluetoothPending = reset.originalBluetoothPowerOn != nil
                        try self.save(reset)
                        try await self.closeRadios(reset)
                    }
                } else if let trigger, self.isEnabled() { // 复用软件操作的持久化和关闭流程。
                    self.logger.notice("开始关闭无线 来源=\(trigger.rawValue, privacy: .public)") // 记录通过哪条通知路径启动。
                    try await self.prepare(for: .sleep, trigger: trigger) // 使用确认过的实际来源建立凭据。
                }
            } catch {
                // 强制合盖睡眠必须继续；部分关闭保留凭据，正常唤醒后再独立恢复。
                self.report("睡前无线关闭未全部完成：\(error.localizedDescription)") // 与超时区分，保留驱动或存储错误。
            }
        }
        let budget = preparationBudgetNanoseconds
        preparationTimeout = Task { [weak self] in
            do { try await Task.sleep(nanoseconds: budget) } catch { return }
            guard let self, self.preparationTask != nil else { return }
            self.preparationTask?.cancel()
            self.report("无线关闭处理超时，继续系统睡眠并保留恢复任务")
            self.finishSleepNotifications() // 即使底层调用尚未返回也要按期确认。
        }
    }

    /// 取走并清空整批系统回执，正常结束、退出和超时均可安全调用。
    private func finishSleepNotifications() { // 先清空再调用，防止回调重入重复确认。
        let completions = sleepCompletions // 暂存当前批次。
        sleepCompletions.removeAll() // 后续通知加入新的批次。
        for complete in completions { complete() } // 每个系统通知恰好放行一次。
    } // 睡眠回执处理结束。

    /// 在异步驱动操作之间同步复核工位；重新插线时停止后续关闭，已产生的记录交由恢复流程处理。
    private func confirmUndockedBeforeWrite() throws { // 与硬件通知使用同一物理计数和电池判定。
        let state = DockConnectionMonitor.snapshot() // 只在即将写入设备或恢复记录时读取最新值。
        guard isEnabled(), SystemSleepMonitor.lidState()?.closed == true, state?.isDetached == true else { // 未知、接电、开盖及剩余外屏都阻止写入。
            logger.notice("停止本轮拔线关闭：物理外屏=\(state?.externalDisplays ?? -1) 显示服务=\(state?.displayServices ?? -1) 电池=\(String(describing: state?.onBattery), privacy: .public)") // 记录两次驱动调用之间发生的变化。
            throw CancellationError() // 上层统一处理已有凭据并确认系统睡眠。
        } // 仍然处于合盖、电池和零外屏状态。
    } // 工位写前复核结束。

    /// 操作之间检查取消及拔线条件，避免窗口结束或外屏接回后继续关闭另一台设备。
    private func closeRadios(_ record: RadioRecoveryRecord) async throws {
        try Task.checkCancellation()
        if record.trigger == .undocked { try confirmUndockedBeforeWrite() } // 也覆盖已有记录被系统睡眠接管的分支。
        try await wifi.setPower(false, interfaceName: record.interfaceName)
        try Task.checkCancellation()
        if record.trigger == .undocked { try confirmUndockedBeforeWrite() } // 等待 Wi-Fi 关闭期间哪怕只接回一台屏也不再关闭蓝牙。
        if record.originalBluetoothPowerOn != nil { try await bluetooth.setPower(false) }
        try Task.checkCancellation()
        closedRecordID = record.id // 只有两个关闭操作都返回成功后才能复用。
        if record.trigger == .undocked && dockState?.isDetached == true { wasDocked = false } // 两项关闭成功后才消费工位历史，快速重新接回的工位基线继续有效。
    }

    /// 正常恢复必须有亮屏事件和实时亮屏；合盖来源允许开盖或转入系统认可的合盖工作模式。
    private var canRestoreNormally: Bool {
        if pendingRecord?.trigger == .undocked { // 独立拔线也可能尚未真正睡眠就重新回到工位。
            let userDisplay = !lidPolicy.closed || ((dockState?.externalDisplays ?? 0) > 0 && lidPolicy.permitsUserWake) // 排除无物理外屏时的占位显示。
            return recoveryArmed && !awaitingScreenWake && userDisplay && displayIsAwake() // 真正睡过时必须先收到亮屏事件。
        } // 历史记录和普通合盖沿用既有恢复条件。
        return recoveryArmed && screenWakeObserved && displayIsAwake() && (pendingRecord?.trigger != .lid || lidPolicy.permitsUserWake) // 软件菜单与原有合盖行为保持兼容。
    }

    /// 合并重复唤醒事件，后台 DarkWake 不建立恢复任务；关闭总开关也允许完成旧恢复。
    func restoreIfAwake() {
        guard pendingRecord != nil, canRestoreNormally, !isBusy, preparationTask == nil, recoveryTask == nil else { return }
        recoveryTask = Task { [weak self] in
            guard let self else { return }
            await self.restore(automatic: true)
            self.recoveryTask = nil
            // 取消的旧任务完成期间可能收到新的开盖事件，重新检查以免漏掉恢复。
            if Task.isCancelled { self.restoreIfAwake() }
        }
    }

    /// 只有屏幕唤醒才满足恢复门禁，锁屏亮起也可恢复而无需解锁。
    func screensDidWake() { // 正常亮屏而非后台唤醒才能解除睡眠限制。
        screenWakeObserved = true; awaitingScreenWake = false // 记录用户可见的唤醒。
        restoreIfAwake() // 同时再检查实际显示器与盖子。
    } // 正常亮屏回调结束。

    /// 菜单中的手动恢复可处理部分失败，不需要再次睡眠或切换总开关。
    func restoreManually() async {
        requestWatchdog?.cancel(); recoveryArmed = true
        await restore(automatic: false)
    }

    /// 独立持久化每项恢复结果；最多三轮重试，失败后等待新唤醒或显式重试。
    private func restore(automatic: Bool) async {
        guard pendingRecord != nil, !isBusy else { return }
        closedRecordID = nil // 一旦开始恢复，后续睡眠须重新关闭已恢复的设备。
        isBusy = true
        defer { isBusy = false }
        for attempt in 0..<3 {
            if automatic && (Task.isCancelled || !canRestoreNormally) { return }
            var errors: [String] = []
            if let record = pendingRecord, record.wifiPending {
                do {
                    try await wifi.setPower(record.wifiRestorationPower, interfaceName: record.interfaceName)
                    if automatic && (Task.isCancelled || !canRestoreNormally) { return }
                    var updated = record; updated.wifiPending = false; try save(updated)
                    report("Wi-Fi 已恢复")
                } catch { errors.append("Wi-Fi：\(error.localizedDescription)") }
            }
            if automatic && (Task.isCancelled || !canRestoreNormally) { return }
            if let record = pendingRecord, record.bluetoothPending {
                do {
                    try await bluetooth.setPower(record.bluetoothRestorationPower)
                    if automatic && (Task.isCancelled || !canRestoreNormally) { return }
                    var updated = record; updated.bluetoothPending = false; try save(updated)
                    report("蓝牙已恢复")
                } catch { errors.append("蓝牙：\(error.localizedDescription)") }
            }
            if let record = pendingRecord, !record.wifiPending && !record.bluetoothPending {
                do {
                    try FileManager.default.removeItem(at: recordURL)
                    pendingRecord = nil; storageError = nil; recoveryArmed = false; requestWatchdog?.cancel()
                    report("Wi-Fi 和蓝牙恢复完成")
                    if automatic && record.requestSent && !record.rollback && record.originalBluetoothPowerOn != nil {
                        onAutomaticRecoveryComplete?(record.id)
                    }
                    return
                } catch { errors.append("清理恢复记录：\(error.localizedDescription)") }
            }
            report("无线恢复失败（\(attempt + 1)/3）：\(errors.joined(separator: "；"))")
            if attempt < 2 {
                do { try await Task.sleep(nanoseconds: UInt64(attempt + 1) * 1_000_000_000) } catch { return }
            }
        }
    }

    /// 先原子写入再更新内存；任何持久化失败都不能继续首次关闭设备。
    private func save(_ record: RadioRecoveryRecord) throws {
        try FileManager.default.createDirectory(at: recordURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        try JSONEncoder().encode(record).write(to: recordURL, options: .atomic)
        pendingRecord = record; onStateChange?()
    }

    /// 日志与菜单文本共同更新，不做周期性状态查询。
    private func report(_ message: String) { logger.notice("\(message, privacy: .public)"); onStatusChange?(message) } // 用默认持久级别保存实际开关结果与错误，便于事后排查。

    /// 检查在线显示器状态；纯后台唤醒没有可绘制的亮屏，因此不能恢复无线。
    nonisolated static func hasAwakeDisplay() -> Bool {
        var count: UInt32 = 0
        guard CGGetOnlineDisplayList(0, nil, &count) == .success, count > 0 else { return false }
        var displays = [CGDirectDisplayID](repeating: 0, count: Int(count))
        guard CGGetOnlineDisplayList(count, &displays, &count) == .success else { return false }
        return displays.prefix(Int(count)).contains { CGDisplayIsActive($0) != 0 && CGDisplayIsAsleep($0) == 0 }
    }
}
