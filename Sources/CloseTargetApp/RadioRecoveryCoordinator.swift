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
    private let displayIsAwake: (_ externalOnly: Bool) -> Bool // 合盖时只接受外屏，开盖时任一实际亮屏均可。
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
    /// 区分清醒、一般睡眠通知和本轮系统明确确认的合盖睡眠，供关闭与恢复共用。
    private enum SleepPhase {
        case awake          // 初始或已收到唤醒，硬件状态未知时不能发起关闭。
        case goingToSleep   // 系统即将睡眠，但本轮没有明确的合盖睡眠原因。
        case clamshellSleep // 本轮 IOKit 明确报告 Clamshell Sleep，且应用尚未放行睡眠。
    }
    /// 系统睡眠回调开始睡前阶段；开盖或放行本轮睡眠后撤销合盖依据，唤醒结束整个睡前阶段。
    private var sleepPhase = SleepPhase.awake
    /// 睡前暂不恢复无线，只有系统已唤醒才继续检查实际显示输出。
    private var sleepInProgress: Bool { sleepPhase != .awake }
    /// 同一关闭任务可能被拔线与多次系统睡眠回调共用，系统回执统一按时放行。
    private var sleepCompletions: [() -> Void] = [] // 仅保存尚未确认的睡眠回调。
    /// 仅在两个无线开关都已确认关闭时记录任务号，部分失败在后续睡眠通知中可重试。
    private var closedRecordID: UUID? // 避免误把已落盘的恢复记录当成关闭成功。
    /// 一并保存通知中心和令牌，退出时从各自的中心注销唤醒、屏幕配置及解锁监听。
    private var observers: [(NotificationCenter, NSObjectProtocol)] = [] // 工作区、应用和分布式通知分别投递。
    /// 必须观察到真正睡眠或加载旧凭据，才能由正常唤醒恢复。
    private var recoveryArmed = false
    /// 亮屏、解锁或登录项加载待恢复记录后置位，每次系统即将睡眠都清除。
    private var screenWakeObserved = false // 普通系统唤醒本身不会置位。
    /// 合并正常唤醒通知，仅保留一个恢复任务。
    private var recoveryTask: Task<Void, Never>?
    /// 外屏协商或解锁通知可能早于驱动更新，每次事件只允许一组短期复核。
    private var wakeRecheckTask: Task<Void, Never>? // 新睡眠、成功启动恢复或退出时取消。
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
         displayIsAwake: @escaping (Bool) -> Bool = RadioRecoveryCoordinator.hasAwakeDisplay) { // 可按是否限定外屏注入亮屏查询。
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
        let workspace = NSWorkspace.shared.notificationCenter // 工作区投递系统唤醒及显示器亮屏事件。
        observe(NSWorkspace.didWakeNotification, in: workspace) { [weak self] in self?.didWake("工作区系统唤醒") } // 普通唤醒仍须核实显示器状态。
        observe(NSWorkspace.screensDidWakeNotification, in: workspace) { [weak self] in self?.didWake("屏幕亮起", userVisible: true) } // 亮屏是用户可见的唤醒证据。
        observe(Notification.Name("com.apple.screenIsUnlocked"), in: DistributedNotificationCenter.default()) { [weak self] in self?.didWake("会话解锁", userVisible: true) } // 登录窗口解锁提供独立于亮屏通知的恢复机会。
        observe(NSApplication.didChangeScreenParametersNotification, in: .default) { [weak self] in self?.restoreIfAwake("显示配置变化", recheck: true) } // 外屏开始实际输出时重新核实，配置变化本身不代表已唤醒。
        monitor.onLidChange = { [weak self] in self?.lidChanged(closed: $0, causesSleep: $1) }
        monitor.onWillSleep = { [weak self] reason, complete in // 由同一决策入口消费合盖通知和本轮系统睡眠原因。
            guard let self else { complete(); return }
            self.systemWillSleep(reason: reason, complete: complete) // 等待关闭任务结束后再确认睡眠。
        }
        monitor.onDidWake = { [weak self] in self?.didWake("系统电源唤醒") } // 驱动恢复后核实物理连接和亮屏状态。
        monitor.onError = { [weak self] in self?.report($0) }
        monitor.start()
        dockMonitor.onChange = { [weak self] event in self?.dockChanged(event) } // 硬件或供电任一变化都重读完整状态。
        if !dockMonitor.start() { logger.error("工位热插拔监听注册失败，仍保留系统睡眠监听") } // 注册异常可从统一日志定位。
        dockChanged("启动基线") // 识别已经在使用的工位，不把启动在电池上当成拔线。
        initializeIfEnabled()
        if let storageError { report(storageError) }
    }

    /// 将不同通知中心的回调统一交给主线程，并保留对应的注销位置。
    private func observe(_ name: Notification.Name, in center: NotificationCenter, perform: @escaping @MainActor () -> Void) { // 保证恢复记录与硬件回调串行更新。
        let token = center.addObserver(forName: name, object: nil, queue: .main) { _ in MainActor.assumeIsolated { perform() } } // 只消费通知，不持有系统传入的对象。
        observers.append((center, token)) // 停止监听时向原中心退订。
    } // 通知注册结束。

    /// 退出时保留凭据并放行任何未完成的睡眠通知，不在系统关机中重新打开设备。
    func stop() {
        observers.forEach { $0.0.removeObserver($0.1) } // 逐个撤销原通知中心的注册。
        wakeRecheckTask?.cancel(); wakeRecheckTask = nil // 停止后不再重试读取显示状态。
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
        if !closed && sleepPhase == .clamshellSleep { sleepPhase = .goingToSleep } // 即使唤醒通知晚到，开盖也立即撤销本轮合盖依据。
        logger.notice("合盖回调 合盖=\(closed) 合盖可睡眠=\(causesSleep) 待合盖标记=\(self.lidPolicy.pendingClose)") // 记录回调顺序和提前或迟到的合盖标记。
        dockChanged("合盖回调") // 开盖或快速拔线时也使用最新物理连接状态。
    }

    /// 通过工位历史和当前三项条件识别拔线，重复通知复用原任务，不对音频设备注册监听。
    private func dockChanged(_ event: String) { // 所有回调都在主线程串行处理。
        guard let state = DockConnectionMonitor.snapshot() else { // 读取失败时不能认定物理外屏已移除。
            dockState = nil // 开盖以外的恢复也需等待有效状态。
            logger.notice("工位回调 来源=\(event, privacy: .public) 跳过：硬件状态未知") // 记录缺失信号。
            restoreIfAwake(event, recheck: true) // 开盖解锁可以独立恢复，合盖时短暂等待外屏状态就绪。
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
        restoreIfAwake(event, recheck: !lidPolicy.closed || state.externalDisplays > 0) // 开盖或重新接屏时给显示链路留出就绪时间。
    } // 工位状态决策结束。

    /// 软件操作先保存两个设备原状态，再关闭；失败由调用方回滚并取消电源操作。
    func prepare(for action: PowerAction, trigger: RadioSleepTrigger = .software) async throws {
        guard pendingRecord == nil, storageError == nil, !isBusy else { throw WiFiPowerError.recoveryPending }
        isBusy = true
        defer { isBusy = false }
        let snapshot = try await wifi.snapshot()
        let originalBluetooth = try await bluetooth.powerOn()
        try Task.checkCancellation()
        try confirmCloseBeforeWrite(trigger) // 读取两个驱动期间可能已经开盖或重新接屏。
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
        if reason != nil || !sleepInProgress { // 重复通知不携带原因时，保留尚未结束的本轮确认。
            sleepPhase = closed && reason == "Clamshell Sleep" ? .clamshellSleep : .goingToSleep
        }
        var trigger: RadioSleepTrigger? // 只有已确认的合盖或工位拔线才新建关闭任务。
        if enabled && closed { // 外部普通睡眠继续沿用原有处理。
            if state == nil && sleepPhase == .clamshellSleep {
                trigger = .lid // 本轮系统确认合盖睡眠，独立于拔线判断，外屏暂不可读也能准备关闭。
            } else if wasDocked && (lidSleep || sleepPhase == .clamshellSleep || state?.isDetached == true) {
                trigger = .undocked // 准备时再复核最后一台屏和电池，两种拔线顺序都适用。
            } else if (lidSleep || sleepPhase == .clamshellSleep) && state?.externalDisplays == 0 {
                trigger = .lid // 延续已有的合盖睡眠行为。
            } // 其余睡眠不创建无线任务。
        } // 睡眠来源判断结束。
        logger.notice("睡眠决策 原因=\(reason ?? "未知或重复", privacy: .public) 合盖=\(closed) 原标记=\(hadEdge) 曾接工位=\(self.wasDocked) 外屏=\(state?.externalDisplays ?? -1) 供电=\(String(describing: state?.onBattery), privacy: .public) 管理=\(enabled) 来源=\(trigger?.rawValue ?? "无", privacy: .public) 已有记录=\(self.pendingRecord != nil)") // 保留按时间排序的完整决策依据。
        let interruptedSoftware = pendingRecord?.requestSent == true ? nil : onUnrequestedSleep?()
        requestWatchdog?.cancel(); screenWakeObserved = false; recoveryTask?.cancel()
        wakeRecheckTask?.cancel(); wakeRecheckTask = nil // 上一轮唤醒的延迟复核不能跨过新的睡眠。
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
                self.preparationTask = nil; self.finishSleepNotifications(); self.restoreIfAwake("睡前准备结束") // 放行睡眠并照顾快速重新接入。
            }
            await interruptedRecovery?.value
            await interruptedSoftware?.value
            do {
                try Task.checkCancellation()
                if trigger == .undocked || self.pendingRecord?.trigger == .undocked { // 新任务和中途重试都不能绕过实际外屏及供电状态。
                    var state = DockConnectionMonitor.snapshot() // 端口已断开时立即继续。
                    for _ in 0..<8 { // 仅在本轮准备阶段留出最多一点六秒让两根线和供电状态依次到达。
                        if self.allowsClose(for: .undocked, state: state) { break } // 拔线准备期间也可能收到系统确认的合盖睡眠。
                        try await Task.sleep(nanoseconds: 200_000_000) // 可取消的等待计入原有八秒睡眠预算。
                        state = DockConnectionMonitor.snapshot() // 直接核实物理热插拔状态，不等待显示服务销毁。
                    } // 确认窗口结束后采用最后的硬件读数。
                    let closed = SystemSleepMonitor.lidState()?.closed ?? (self.sleepPhase == .clamshellSleep && self.lidPolicy.closed) // 独立拔线仍须读到物理盖子已关闭。
                    guard self.isEnabled(), closed, self.allowsClose(for: .undocked, state: state) else {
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
        if !completions.isEmpty && sleepPhase == .clamshellSleep { sleepPhase = .goingToSleep } // 放行后不让下一轮后台睡眠沿用本轮系统确认。
        for complete in completions { complete() } // 每个系统通知恰好放行一次。
    } // 睡眠回执处理结束。

    /// 按关闭来源核对物理状态。独立拔线需要零外屏且使用电池，只有本轮系统确认的合盖睡眠可容许缺失读数。
    /// - Parameters:
    ///   - trigger: 当前关闭任务的来源，决定是否要求确认电池供电。
    ///   - state: 本次读取的外屏与供电快照；空值表示未取得完整读数。
    private func allowsClose(for trigger: RadioSleepTrigger, state: DockConnection?) -> Bool {
        switch trigger {
        case .lid:
            guard sleepInProgress else { return false }
            return state.map { $0.externalDisplays == 0 } ?? (sleepPhase == .clamshellSleep)
        case .undocked:
            return state?.isDetached ?? (sleepPhase == .clamshellSleep)
        case .software:
            return true // 软件菜单由用户主动触发，无需判断工位。
        }
    }

    /// 在恢复记录落盘及每个无线开关写入前重新读取盖子和端口，保护异步等待期间重新接回的工作外屏。
    /// - Parameter trigger: 当前任务的来源；软件菜单直接继续，合盖与拔线按各自的条件复核。
    private func confirmCloseBeforeWrite(_ trigger: RadioSleepTrigger) throws {
        guard trigger != .software else { return }
        let state = DockConnectionMonitor.snapshot()
        let closed = SystemSleepMonitor.lidState()?.closed ?? (sleepPhase == .clamshellSleep && lidPolicy.closed)
        guard isEnabled(), closed, allowsClose(for: trigger, state: state) else {
            logger.notice("停止本轮无线关闭：来源=\(trigger.rawValue, privacy: .public) 合盖=\(closed) 物理外屏=\(state?.externalDisplays ?? -1) 电池=\(String(describing: state?.onBattery), privacy: .public)")
            throw CancellationError()
        }
        if state == nil { logger.notice("外屏状态未知，按本轮系统确认的合盖睡眠继续关闭无线") }
    }

    /// 操作之间检查取消及拔线条件，避免窗口结束或外屏接回后继续关闭另一台设备。
    private func closeRadios(_ record: RadioRecoveryRecord) async throws {
        try Task.checkCancellation()
        try confirmCloseBeforeWrite(record.trigger)
        try await wifi.setPower(false, interfaceName: record.interfaceName)
        try Task.checkCancellation()
        try confirmCloseBeforeWrite(record.trigger)
        if record.originalBluetoothPowerOn != nil { try await bluetooth.setPower(false) }
        try Task.checkCancellation()
        closedRecordID = record.id // 只有两个关闭操作都返回成功后才能复用。
        if record.trigger == .undocked && dockState?.isDetached == true { wasDocked = false } // 两项关闭成功后才消费工位历史，快速重新接回的工位基线继续有效。
    }

    /// 每次按当前物理状态判定，返回首个阻止自动恢复的条件；启动恢复和两次设备写入使用相同规则。
    private func wakeBlocker(for record: RadioRecoveryRecord) -> String? { // 返回空值才允许自动操作无线。
        guard recoveryArmed else { return "尚未确认睡眠或拔线" } // 软件请求提交前仍可能撤销。
        guard !sleepInProgress else { return "系统即将睡眠，尚未收到唤醒" } // 防止用睡前的残留屏幕状态打开无线。
        if record.trigger == .software { // 软件菜单沿用正常亮屏或登录后恢复的语义。
            guard screenWakeObserved else { return "等待亮屏或会话解锁" } // 普通系统电源回调也可能来自后台唤醒。
            return displayIsAwake(false) ? nil : "显示器尚未亮起" // 保留实际可显示条件。
        } // 以下处理合盖睡眠和工位拔线。
        let closed = SystemSleepMonitor.lidState()?.closed ?? lidPolicy.closed // 开盖与解锁先后到达时使用实际盖子状态。
        if closed { // 合盖办公必须有实际已接入的外屏。
            guard let dock = DockConnectionMonitor.snapshot() else { return "合盖，物理外屏状态未知" } // 驱动协商期间稍后再读。
            guard dock.externalDisplays > 0 else { return "合盖，未连接物理外屏" } // 已装包时即便后台唤醒也保持无线关闭。
        } // 开盖后无需等待工位硬件就绪。
        guard displayIsAwake(closed) else { return closed ? "物理外屏已接入，外屏尚未亮起" : "已开盖，显示器尚未亮起" } // 合盖时内屏及残留的在线状态不能代替外屏亮起。
        guard screenWakeObserved || monitor.graphicsAvailable else { return "未收到亮屏或解锁，系统图形输出尚未就绪" } // 漏发亮屏通知时用正常图形供电和实际亮屏共同确认。
        return nil // 当前已经有用户可见的显示输出。
    } // 睡眠与显示条件复核结束。

    /// 记录工作区、电源服务或登录窗口送达的唤醒，只将明确亮屏或解锁视作用户可见事件。
    private func didWake(_ event: String, userVisible: Bool = false) { // 普通电源唤醒仍可能只是后台维护。
        sleepPhase = .awake // 唤醒立即清除上轮睡眠原因，合盖办公时不能沿用它关闭无线。
        if userVisible { screenWakeObserved = true } // 解锁也能独立解除对单个亮屏通知的依赖。
        guard pendingRecord != nil else { logger.notice("跳过无线恢复 来源=\(event, privacy: .public) 原因=无待恢复记录"); return } // 用户唤醒时即使没有凭据也能在持久日志中查到原因。
        restoreIfAwake(event, recheck: true) // 显示输出与登录窗口可能在此通知之后才就绪。
    } // 唤醒事件处理结束。

    /// 合并同一恢复记录的通知，持久记录有任务时的跳过原因，以及实际启动恢复的事件。
    private func restoreIfAwake(_ event: String, recheck: Bool = false) { // 只有外部事件可以启动一组延迟复核。
        guard let record = pendingRecord else { // 没有关闭记录时不读取硬件或启动复核。
            logger.debug("跳过无线恢复 来源=\(event, privacy: .public) 原因=无待恢复记录") // 普通工位通知只写调试级别。
            return // 没有需要恢复的设备。
        } // 从这里起按同一个记录号串联日志。
        let reason: String? // 区分正在执行的动作和显示条件。
        if preparationTask != nil { reason = "正在准备关闭无线" } // 准备完成后会主动复核。
        else if recoveryTask != nil { reason = "已有恢复任务正在执行" } // 多个通知只启动一次写入。
        else if isBusy { reason = "正在操作无线设备" } // 例如手动恢复或软件电源操作。
        else { reason = wakeBlocker(for: record) } // 没有其他任务时才读取硬件。
        if let reason { // 保留被拦截的具体条件和触发来源。
            logRecoverySkip(event, reason: reason, record: record) // 区分硬件未就绪和并发任务。
            if recheck && recoveryArmed && !sleepInProgress && recoveryTask == nil { scheduleWakeRecheck(for: record.id) } // 事件到得早时短暂等候驱动。
            return // 保留待恢复记录。
        } // 当前条件可以启动自动恢复。
        wakeRecheckTask?.cancel(); wakeRecheckTask = nil // 由实际恢复任务接管。
        logger.notice("开始自动恢复无线 来源=\(event, privacy: .public) 记录=\(record.id.uuidString, privacy: .public) 待恢复Wi-Fi=\(record.wifiPending) 待恢复蓝牙=\(record.bluetoothPending)") // 可与后续两项读回结果对应。
        recoveryTask = Task { [weak self] in // 主线程上一次只保留一个恢复任务。
            guard let self else { return } // 协调器已经退出时结束。
            await self.restore(automatic: true) // Wi-Fi 和蓝牙仍然各自保存恢复结果。
            self.recoveryTask = nil // 放行之后的唤醒事件。
            if Task.isCancelled && !self.observers.isEmpty { self.restoreIfAwake("上轮恢复取消后复核") } // 监听仍在运行时补查取消期间到达的唤醒。
        } // 恢复任务建立完成。
    } // 恢复触发判定结束。

    /// 屏幕通知可能先于物理连接或可绘制状态，按递增间隔短暂复核同一条记录，空闲期间不轮询。
    private func scheduleWakeRecheck(for id: UUID) { // 同一批显示和解锁事件共用计时任务。
        guard wakeRecheckTask == nil else { return } // 重复通知不推迟已有复核。
        wakeRecheckTask = Task { [weak self] in // 新睡眠可以取消剩余等待。
            for delay in [500, 1000, 2000, 4000, 8000] { // 从半秒到八秒逐步让出显示器协商时间。
                do { try await Task.sleep(for: .milliseconds(delay)) } catch { return } // 被取消的旧任务不清空新任务。
                guard let self else { return } // 协调器释放时结束等待。
                guard self.pendingRecord?.id == id else { break } // 上一条凭据的计时器不能发起下一条恢复。
                self.restoreIfAwake("唤醒后延迟复核") // 此入口不会再次安排下一组计时。
                if Task.isCancelled { return } // 恢复已经开始或新的睡眠已经接管。
            } // 有界复核完成。
            self?.wakeRecheckTask = nil // 之后的真实事件仍可发起新一轮复核。
        } // 延迟复核任务建立完成。
    } // 有界复核安排结束。

    /// 把触发源、当前设备进度与跳过原因一起写入系统日志，方便按记录号还原一次睡眠周期。
    private func logRecoverySkip(_ event: String, reason: String, record: RadioRecoveryRecord) { // 共用入口覆盖启动前以及写入途中的跳过。
        logger.notice("跳过无线恢复 来源=\(event, privacy: .public) 原因=\(reason, privacy: .public) 记录=\(record.id.uuidString, privacy: .public) 待恢复Wi-Fi=\(record.wifiPending) 待恢复蓝牙=\(record.bluetoothPending)") // 不记录网络名称及蓝牙设备信息。
    } // 跳过日志写入结束。

    /// 每次异步写入前后都检查自动任务是否被新睡眠打断，同时保留下次恢复所需的设备进度。
    private func canContinueRecovery(automatic: Bool, stage: String) -> Bool { // 手动恢复和错误回滚沿用原来的独立路径。
        guard automatic, let record = pendingRecord else { return true } // 手动恢复不受自动唤醒条件限制。
        if Task.isCancelled { logRecoverySkip(stage, reason: "本轮恢复已取消", record: record); return false } // 新睡眠已经接管，两项进度留待下次核实。
        if let reason = wakeBlocker(for: record) { // 执行期间显示器和盖子仍可能发生变化。
            logRecoverySkip(stage, reason: reason, record: record) // 保留实际停止的位置与原因。
            if !sleepInProgress { scheduleWakeRecheck(for: record.id) } // 显示状态临时变化时也可继续这条记录。
            return false // 暂停后续写入。
        } // 本次读写仍符合用户可见唤醒条件。
        return true // 可以继续当前设备的恢复。
    } // 执行中条件复核结束。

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
            guard canContinueRecovery(automatic: automatic, stage: "本轮设备恢复前") else { return } // 每轮先核实仍可恢复。
            var errors: [String] = []
            if let record = pendingRecord, record.wifiPending {
                do {
                    try await wifi.setPower(record.wifiRestorationPower, interfaceName: record.interfaceName)
                    guard canContinueRecovery(automatic: automatic, stage: "Wi-Fi 写入后") else { return } // 避免把已被新睡眠覆盖的状态落盘。
                    var updated = record; updated.wifiPending = false; try save(updated)
                    report("Wi-Fi 已恢复")
                } catch { errors.append("Wi-Fi：\(error.localizedDescription)") }
            }
            guard canContinueRecovery(automatic: automatic, stage: "蓝牙恢复前") else { return } // 两项设备之间再次确认。
            if let record = pendingRecord, record.bluetoothPending {
                do {
                    try await bluetooth.setPower(record.bluetoothRestorationPower)
                    guard canContinueRecovery(automatic: automatic, stage: "蓝牙写入后") else { return } // 只在条件仍成立时确认进度。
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
    nonisolated static func hasAwakeDisplay(externalOnly: Bool) -> Bool { // 合盖时排除系统暂时保留的内屏。
        var count: UInt32 = 0
        guard CGGetOnlineDisplayList(0, nil, &count) == .success, count > 0 else { return false }
        var displays = [CGDirectDisplayID](repeating: 0, count: Int(count))
        guard CGGetOnlineDisplayList(count, &displays, &count) == .success else { return false }
        return displays.prefix(Int(count)).contains { (!externalOnly || CGDisplayIsBuiltin($0) == 0) && CGDisplayIsActive($0) != 0 && CGDisplayIsAsleep($0) == 0 } // 只接受范围内已激活且可绘制的屏幕。
    }
}
