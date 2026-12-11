// SPDX-License-Identifier: MIT

/// Everything one scheduling pass looks at. Built fresh each tick.
public struct SchedulerInput: Sendable {
    public var now: Double
    public var queued: [Job]
    /// Admitted or running jobs (they hold exclusive slots and project slots).
    public var active: [Job]
    public var host: HostSnapshot
    public var swapGrowthBytesPerMinute: Double
    public var pool: PoolSnapshot
    public var control: QueueControl
    public var drain: DrainStatus
    public var restartBreaker: RestartBreakerStatus = .normal
    /// The previous pass's load-throttle decision (for hysteresis).
    public var loadThrottledPreviously: Bool
    /// False when a separate pool manager owns creation and booting. Counts remain real.
    public var allowNewBoots: Bool
    public var lastAdmissionAt: Double?
    public var defaultHostTemplate: String?
    public var templateCapacityKeys: [String: String]
    public var readySimsByTemplate: [String: Int]?
    public var storageFailure: String?
    public var cleanupJobIDs: Set<String>
    public var physicalDevices: [PhysicalDeviceInfo] = []
    /// The pool's configured `max_sims` limit when the simulator pool is active. Jobs whose
    /// `minSims` exceeds this cannot run and hold no reservation.
    public var poolMaxSims: Int? = nil
    /// The pool's current failures to prepare a sim, by `PoolBlock.key`. Waiters for a
    /// blocked template name it instead of `poolWarming` and hold no reservation, so jobs
    /// for other templates are admitted meanwhile.
    public var poolBlocks: [String: PoolBlock] = [:]

    public init(
        now: Double,
        queued: [Job],
        active: [Job],
        host: HostSnapshot,
        swapGrowthBytesPerMinute: Double = 0,
        pool: PoolSnapshot,
        control: QueueControl = QueueControl(),
        drain: DrainStatus = .normal,
        loadThrottledPreviously: Bool = false,
        allowNewBoots: Bool = true,
        lastAdmissionAt: Double? = nil,
        cleanupJobIDs: Set<String> = [],
        storageFailure: String? = nil,
        readySimsByTemplate: [String: Int]? = nil,
        defaultHostTemplate: String? = nil,
        templateCapacityKeys: [String: String] = [:]
    ) {
        self.now = now
        self.queued = queued
        self.active = active
        self.host = host
        self.swapGrowthBytesPerMinute = swapGrowthBytesPerMinute
        self.pool = pool
        self.control = control
        self.drain = drain
        self.loadThrottledPreviously = loadThrottledPreviously
        self.allowNewBoots = allowNewBoots
        self.lastAdmissionAt = lastAdmissionAt
        self.cleanupJobIDs = cleanupJobIDs
        self.storageFailure = storageFailure
        self.readySimsByTemplate = readySimsByTemplate
        self.defaultHostTemplate = defaultHostTemplate
        self.templateCapacityKeys = templateCapacityKeys
    }
}

/// A decision to admit one job, with where its simulators come from.
public struct Admission: Sendable, Equatable, Codable {
    public var jobID: String
    public var grantedSims: Int
    public var fromIdleRunning: Int
    public var fromParked: Int
    public var newBoots: Int
    /// Memory the pass charged for this admission.
    public var physicalUDID: String?
    public var chargedMemoryBytes: UInt64

    public init(
        jobID: String,
        grantedSims: Int,
        fromIdleRunning: Int,
        fromParked: Int,
        newBoots: Int,
        chargedMemoryBytes: UInt64
    ) {
        self.jobID = jobID
        self.grantedSims = grantedSims
        self.fromIdleRunning = fromIdleRunning
        self.fromParked = fromParked
        self.newBoots = newBoots
        self.chargedMemoryBytes = chargedMemoryBytes
    }
}

/// Where a queued job stands and why it's waiting.
public struct QueueExplanation: Sendable, Equatable, Codable {
    public var jobID: String
    /// 1-based position in dispatch order.
    public var position: Int
    public var effectiveScore: Double
    public var reasons: [WaitReason]

    public init(jobID: String, position: Int, effectiveScore: Double, reasons: [WaitReason]) {
        self.jobID = jobID
        self.position = position
        self.effectiveScore = effectiveScore
        self.reasons = reasons
    }
}

/// Result of one pass.
public struct SchedulerPlan: Sendable, Equatable {
    public var admissions: [Admission]
    public var waiting: [QueueExplanation]
    /// The highest-ranked job that didn't fit and now holds a reservation, if any.
    public var reservedFor: String?
    /// How many more ready sims the reserved job needs; a pool manager can warm them.
    public var warmupHint: Int
    /// This pass's load-throttle decision; feed it back as `loadThrottledPreviously`.
    public var loadThrottled: Bool

    public init(
        admissions: [Admission], waiting: [QueueExplanation], reservedFor: String?, warmupHint: Int, loadThrottled: Bool
    ) {
        self.admissions = admissions
        self.waiting = waiting
        self.reservedFor = reservedFor
        self.warmupHint = warmupHint
        self.loadThrottled = loadThrottled
    }
}

/// Admission control (spec section 5d). Pure: same input, same plan.
public struct Scheduler: Sendable {
    public var config: SchedulerConfig

    public init(config: SchedulerConfig = SchedulerConfig()) {
        self.config = config
    }

    /// Host-wide gates that stop all admissions, in a stable order.
    public func globalWaitReasons(_ input: SchedulerInput) -> [WaitReason] {
        var reasons: [WaitReason] = []
        if let detail = input.storageFailure { reasons.append(.storageUnavailable(detail: detail)) }
        if input.control.paused {
            reasons.append(.paused)
        }
        if case .draining(let count) = input.drain {
            reasons.append(.draining(recentInfraFailures: count))
        }
        if case .tripped(let restarts, let window) = input.restartBreaker {
            reasons.append(.restartLoop(restarts: restarts, windowSeconds: window))
        }
        let host = input.host
        if let reason = config.admissionCPUWaitReason(
            host: host, now: input.now,
            wasThrottled: input.loadThrottledPreviously)
        {
            reasons.append(reason)
        }
        if input.host.memoryPressure >= config.pressureStop {
            reasons.append(.memoryPressure(level: input.host.memoryPressure, stopAt: config.pressureStop))
        }
        if input.swapGrowthBytesPerMinute > config.swapGrowthLimitBytesPerMinute {
            reasons.append(
                .swapGrowing(
                    bytesPerMinute: input.swapGrowthBytesPerMinute,
                    limitBytesPerMinute: config.swapGrowthLimitBytesPerMinute
                )
            )
        }
        if input.host.thermalState >= config.thermalStop {
            reasons.append(.thermal(state: input.host.thermalState, stopAt: config.thermalStop))
        }
        if input.host.freeDiskBytes < config.minFreeDiskBytes {
            reasons.append(.diskLow(freeBytes: input.host.freeDiskBytes, minBytes: config.minFreeDiskBytes))
        }
        return reasons
    }

    public func plan(_ input: SchedulerInput) -> SchedulerPlan {
        let ordered = config.priority.order(input.queued, now: input.now)
        var state = CapacityState(
            input: input, settleSeconds: config.admissionSettleSeconds, minimumMemory: config.minimumJobMemoryBytes)
        var readyByTemplate = input.readySimsByTemplate
        var admissions: [Admission] = []
        var waiting: [QueueExplanation] = []
        var reservedFor: String?
        var warmupHint = 0
        let global = globalWaitReasons(input)
        var deviceHolders = Set(input.physicalDevices.filter { $0.jobID != nil }.map { $0.device.udid })

        for (index, job) in ordered.enumerated() {
            let score = config.priority.effectiveScore(of: job, now: input.now)
            func wait(_ reasons: [WaitReason]) {
                waiting.append(
                    QueueExplanation(jobID: job.id, position: index + 1, effectiveScore: score, reasons: reasons))
            }

            if !global.isEmpty {
                wait(global)
                continue
            }

            if input.cleanupJobIDs.contains(job.id) {
                wait([.cleanupPending(jobID: job.id)])
                continue
            }
            var physicalUDID: String?
            if let request = job.command?.device {
                let candidates = input.physicalDevices.filter { $0.device.matches(request) }
                if let available = candidates.first(where: {
                    $0.health.ready && !deviceHolders.contains($0.device.udid)
                }) {
                    physicalUDID = available.device.udid
                } else {
                    let health = candidates.first(where: { !$0.health.ready })?.health
                    let code = candidates.isEmpty ? "device_unavailable" : health?.state ?? "device_busy"
                    wait([
                        .device(state: code, detail: health?.detail ?? "no available configured device for \(request)")
                    ])
                    continue
                }
            }
            let minimumMemory = job.resources.memoryCost(
                sims: job.resources.minSims, minimum: config.minimumJobMemoryBytes)
            let maximumHeadroom = input.host.totalMemoryBytes - min(input.host.totalMemoryBytes, config.reserveBytes)
            if minimumMemory > maximumHeadroom {
                wait([
                    .neverFits(
                        detail:
                            "minimum memory hint exceeds total host RAM minus the configured reserve; lower the hint or move this job to a larger Mac"
                    )
                ])
                continue
            }

            let concurrent = input.active.count + admissions.count
            let latest = max(
                input.lastAdmissionAt ?? -.infinity, input.active.compactMap(\.admittedAt).max() ?? -.infinity)
            let recent =
                input.now - latest
                < max(
                    config.minAdmissionIntervalSeconds,
                    CPUAdmission.utilization(input.host, now: input.now) == nil
                        ? 0 : CPUAdmission.admissionIntervalSeconds)
            if concurrent >= max(1, input.host.cpuCount) || admissions.count >= config.maxAdmissionsPerPass || recent {
                wait([
                    .admissionPacing(active: concurrent, limit: max(1, input.host.cpuCount))
                ])
                continue
            }
            let projectRunning = state.runningByProject[job.project, default: 0]
            if config.maxRunningPerProject > 0, projectRunning >= config.maxRunningPerProject {
                wait([.projectCap(project: job.project, running: projectRunning, max: config.maxRunningPerProject)])
                continue
            }

            var allocationState = state
            let label = job.command?.template ?? input.defaultHostTemplate ?? ""
            let templateKey = input.templateCapacityKeys[label] ?? label
            if let readyByTemplate {
                allocationState.idleRunning = min(state.idleRunning, readyByTemplate[templateKey, default: 0])
                allocationState.idleParked = 0
            }
            switch allocate(
                job, state: allocationState,
                bootReason: config.bootWaitReason(host: input.host, now: input.now))
            {
            case .success(let allocation):
                state.apply(allocation, job: job)
                if readyByTemplate != nil { readyByTemplate?[templateKey, default: 0] -= allocation.fromIdle }
                admissions.append(
                    Admission(
                        jobID: job.id,
                        grantedSims: allocation.sims,
                        fromIdleRunning: allocation.fromIdle,
                        fromParked: allocation.fromParked,
                        newBoots: allocation.boots,
                        chargedMemoryBytes: allocation.memory
                    )
                )
                if let physicalUDID {
                    admissions[admissions.count - 1].physicalUDID = physicalUDID
                    deviceHolders.insert(physicalUDID)
                }
            case .failure(let failure):
                let reasons = Self.namingPoolBlock(failure.reasons, block: input.poolBlocks[label])
                wait(reasons)
                if reservedFor == nil, !reasons.allSatisfy(\.isSelfLimited) {
                    reservedFor = job.id
                    let ready = state.idleRunning + state.idleParked
                    warmupHint = max(0, job.resources.minSims - ready)
                    // Reserve the waiter's real memory and simulator needs. Builds can use
                    // the remainder; a memory-bound waiter retains headroom until it fits.
                    let memory = job.resources.memoryCost(
                        sims: job.resources.minSims,
                        minimum: config.minimumJobMemoryBytes, boots: warmupHint, bootCost: config.simBootCostBytes)
                    let free =
                        state.availableMemory > config.reserveBytes ? state.availableMemory - config.reserveBytes : 0
                    // Hold memory only when the waiter would fit once SimQueue's own running
                    // work hands its memory back. If it can't fit even then, holding the
                    // headroom just idles the Mac (2:20 PM: one 6 GiB waiter kept 30 small
                    // jobs queued with 0-1 running); it still goes first whenever it fits.
                    let releasable =
                        (input.active.map { job in
                            job.resources.memoryCost(sims: job.grantedSims, minimum: config.minimumJobMemoryBytes)
                        } + admissions.map(\.chargedMemoryBytes)).reduce(UInt64(0)) {
                            $0.addingReportingOverflow($1).overflow ? .max : $0 + $1
                        }
                    let reachable = free.addingReportingOverflow(releasable)
                    // Smaller jobs may backfill until the waiter has been queued for the
                    // grace period (3:48 PM: a 6 GiB waiter behind a running 6 GiB job kept
                    // ~20 0.5 GiB builds queued with 8.5 GiB available). After that the hold
                    // applies, so the big job still gets its turn.
                    let held = input.now - job.queueTime >= config.memoryHoldGraceSeconds
                    if held, reachable.overflow || reachable.partialValue >= memory {
                        state.availableMemory -= min(memory, free)
                    }
                    let reservedIdle = min(state.idleRunning, job.resources.minSims)
                    state.idleRunning -= reservedIdle
                    let remaining = max(0, job.resources.minSims - reservedIdle)
                    state.idleParked -= min(state.idleParked, remaining)
                    state.reservedRunningSlots += remaining
                }
            }
        }

        let loadThrottled =
            config.admissionCPUWaitReason(
                host: input.host, now: input.now,
                wasThrottled: input.loadThrottledPreviously) != nil
        return SchedulerPlan(
            admissions: admissions,
            waiting: waiting,
            reservedFor: reservedFor,
            warmupHint: warmupHint,
            loadThrottled: loadThrottled
        )
    }

    // MARK: - Allocation

    struct Allocation {
        var sims: Int
        var fromIdle: Int
        var fromParked: Int
        var boots: Int
        var memory: UInt64
    }

    struct AllocationFailure: Error {
        var reasons: [WaitReason]
    }

    /// Grants the largest sim count in the job's range that fits. On failure, reports the
    /// reasons for the minimum count (the most permissive request).
    func allocate(_ job: Job, state: CapacityState, bootReason: WaitReason?)
        -> Result<
            Allocation, AllocationFailure
        >
    {
        if let poolMax = state.poolMaxSims, job.resources.minSims > poolMax {
            return .failure(
                AllocationFailure(reasons: [
                    .neverFits(
                        detail: "needs \(job.resources.minSims) sims; pool.max_sims is \(poolMax)")
                ])
            )
        }
        if job.resources.minSims > config.maxRunningSims {
            return .failure(
                AllocationFailure(reasons: [
                    .neverFits(
                        detail: "needs \(job.resources.minSims) sims; max_running_sims is \(config.maxRunningSims)")
                ])
            )
        }
        if job.exclusive, state.exclusiveRunning >= config.maxConcurrentExclusive {
            return .failure(
                AllocationFailure(reasons: [
                    .exclusiveSlot(running: state.exclusiveRunning, max: config.maxConcurrentExclusive)
                ])
            )
        }
        let simLimit = state.poolMaxSims.map { min(config.maxRunningSims, $0) } ?? config.maxRunningSims
        var minimumFailure: [WaitReason] = []
        for count in stride(
            from: min(job.resources.maxSims, simLimit), through: job.resources.minSims, by: -1)
        {
            let attempt = tryAllocate(
                job, sims: count, state: state, bootReason: bootReason)
            switch attempt {
            case .success:
                return attempt
            case .failure(let failure):
                if count == job.resources.minSims {
                    minimumFailure = failure.reasons
                }
            }
        }
        return .failure(AllocationFailure(reasons: minimumFailure))
    }

    /// Replaces the generic pool-warming reason with the pool's recorded failure for the
    /// job's own template. Such a job reserves nothing (`poolBlocked` is self-limited), so
    /// a waiter whose template can't be prepared doesn't hold capacity other jobs could use.
    static func namingPoolBlock(_ reasons: [WaitReason], block: PoolBlock?) -> [WaitReason] {
        guard let block else { return reasons }
        return reasons.map { reason in
            guard case .poolWarming = reason else { return reason }
            return .poolBlocked(template: block.template, detail: block.detail)
        }
    }

    func tryAllocate(
        _ job: Job, sims: Int, state: CapacityState, bootReason: WaitReason?
    ) -> Result<
        Allocation, AllocationFailure
    > {
        var reasons: [WaitReason] = []
        let fromIdle = min(sims, state.idleRunning)
        let fromParked = min(sims - fromIdle, state.idleParked)
        let boots = sims - fromIdle - fromParked
        let runningAfter = state.runningTotal + fromParked + boots
        if sims > 0 && runningAfter + state.reservedRunningSlots > config.maxRunningSims {
            reasons.append(
                .simCapacity(
                    needed: sims, runningAfter: runningAfter + state.reservedRunningSlots,
                    maxRunning: config.maxRunningSims))
        }
        if boots > 0 && !state.allowNewBoots {
            reasons.append(.poolWarming(needed: sims, ready: state.idleRunning))
        }
        if boots > 0 {
            // Boots run one after another (at most `maxConcurrentBoots` at a time), so a
            // job may be admitted whenever a boot slot is free; its remaining boots queue
            // behind it and keep the slots busy until done. Requiring every boot to start
            // at once would make any job needing more boots than slots unschedulable.
            if state.bootsInProgress >= config.maxConcurrentBoots {
                reasons.append(
                    .bootCapacity(bootsNeeded: boots, inProgress: state.bootsInProgress, max: config.maxConcurrentBoots)
                )
            }
            if let bootReason { reasons.append(bootReason) }
        }
        let needed = job.resources.memoryCost(
            sims: sims, minimum: config.minimumJobMemoryBytes,
            boots: boots, bootCost: config.simBootCostBytes)
        let available = state.availableMemory
        if available < config.reserveBytes || available - config.reserveBytes < needed {
            reasons.append(
                .insufficientMemory(availableBytes: available, neededBytes: needed, reserveBytes: config.reserveBytes))
        }
        if !reasons.isEmpty {
            return .failure(AllocationFailure(reasons: reasons))
        }
        return .success(
            Allocation(sims: sims, fromIdle: fromIdle, fromParked: fromParked, boots: boots, memory: needed))
    }
}

/// Capacity left during one pass; each admission draws it down.
struct CapacityState {
    var availableMemory: UInt64
    var allowNewBoots: Bool
    var poolMaxSims: Int?
    var idleRunning: Int
    var idleParked: Int
    var runningTotal: Int
    var reservedRunningSlots: Int = 0
    var bootsInProgress: Int
    var exclusiveRunning: Int
    var runningByProject: [String: Int]

    /// Starts from the probe and pool snapshots, then corrects for lag: sims granted to
    /// active jobs that the pool doesn't yet show as busy are taken from idle, then parked,
    /// then counted as pending boots; memory for jobs admitted within the settle window is
    /// charged again, because the host probe may not reflect it yet. Both corrections only
    /// make the pass more conservative, never less.
    init(input: SchedulerInput, settleSeconds: Double = 0, minimumMemory: UInt64 = 512 * ByteSize.mebibyte) {
        availableMemory = input.host.availableMemoryBytes
        allowNewBoots = input.allowNewBoots
        poolMaxSims = input.poolMaxSims
        idleRunning = input.pool.idleRunning
        idleParked = input.pool.idleParked
        runningTotal = input.pool.runningTotal
        bootsInProgress = input.pool.bootsInProgress

        let committed = input.active.reduce(0) { $0 + $1.grantedSims }
        var unattached = max(0, committed - input.pool.busyRunning)
        let fromIdle = min(unattached, idleRunning)
        idleRunning -= fromIdle
        unattached -= fromIdle
        let fromParked = min(unattached, idleParked)
        idleParked -= fromParked
        unattached -= fromParked
        runningTotal += fromParked + unattached
        bootsInProgress += unattached

        for job in input.active {
            guard let admittedAt = job.admittedAt, input.now - admittedAt < settleSeconds else {
                continue
            }
            let charge = job.resources.memoryCost(sims: job.grantedSims, minimum: minimumMemory)
            availableMemory -= min(availableMemory, charge)
        }
        exclusiveRunning = input.active.filter(\.exclusive).count
        runningByProject = Dictionary(grouping: input.active, by: \.project).mapValues(\.count)
    }

    mutating func apply(_ allocation: Scheduler.Allocation, job: Job) {
        availableMemory -= min(availableMemory, allocation.memory)
        idleRunning -= allocation.fromIdle
        idleParked -= allocation.fromParked
        runningTotal += allocation.fromParked + allocation.boots
        bootsInProgress += allocation.boots
        if job.exclusive {
            exclusiveRunning += 1
        }
        runningByProject[job.project, default: 0] += 1
    }
}
