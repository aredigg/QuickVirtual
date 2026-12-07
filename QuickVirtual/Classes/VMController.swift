//
//  VMController.swift
//  QuickVirtual
//
//  Created by Are Digranes on 25/10/2026.
//

import Foundation
import Observation
import Virtualization

@Observable
final class VMController: NSObject {
    enum State: Equatable {
        case needsInstall, installing, installed, running
    }
    
    enum ShutdownPhase: Equatable {
        case requesting, forcing
        
        var message: String {
            switch self {
            case .requesting: "Shutting down — waiting for guest…"
            case .forcing: "Guest not responding — forcing off…"
            }
        }
    }
    
    enum PowerAction: Equatable {
        case reboot, shutdown
        
        var title: String {
            switch self {
            case .reboot: "Reboot"
            case .shutdown: "Shutdown"
            }
        }
        
        var statusMessage: String {
            switch self {
            case .reboot: "Rebooting now…"
            case .shutdown: "Shutting down…"
            }
        }
    }
    
    /// §8a: stops faster than this with Secure Boot on are treated as SB
    /// failures.
    static let earlyStopWindow: Duration = .seconds(20)
    static let shutdownTimeout: Duration = .seconds(30)
    /// Graceful Reboot/Shutdown: offer Force after this long.
    static let powerRequestTimeout: Duration = .seconds(5)
    
    private(set) var state: State
    private(set) var vm: VZVirtualMachine?
    private(set) var notice: String?
    private(set) var shutdownPhase: ShutdownPhase?
    /// Between stop and start of a Reboot; Run/Install are disabled.
    private(set) var isRebooting = false
    /// Reboot/Shutdown in progress, for the status bar.
    private(set) var powerStatus: PowerAction?
    var alertMessage: String?
    /// Set when the guest hasn't stopped within `powerRequestTimeout`.
    var forcePrompt: PowerAction?
    
    @ObservationIgnored private weak let document: VMDocument?
    @ObservationIgnored private var isoURL: URL?
    @ObservationIgnored private var lock: PackageLock?
    @ObservationIgnored private var bootStart: ContinuousClock.Instant?
    @ObservationIgnored private var didAutoRetry = false
    @ObservationIgnored private var isClosed = false
    @ObservationIgnored private var stopWaiter: CheckedContinuation<Bool, Never>?
    @ObservationIgnored private var stopTimeoutTask: Task<Void, Never>?
    @ObservationIgnored private var pendingPower: PowerAction?
    @ObservationIgnored private var powerTimeoutTask: Task<Void, Never>?
    @ObservationIgnored private var isForcing = false
    
    var isActive: Bool { vm != nil }
    
    /// Reboot/Shutdown menu items are enabled.
    var canChangePower: Bool {
        isActive && shutdownPhase == nil && !isClosed && !isForcing
    }
    
    init(document: VMDocument) {
        self.document = document
        state = document.config?.installed == true ? .installed : .needsInstall
    }
    
    /// §8a.3 escape hatch: only after an aborted install with SB on.
    var showsSecureBootEscape: Bool {
        state == .needsInstall && document?.config?.secureBoot == true
    }
    
    // MARK: User actions
    
    func install(iso: URL) {
        guard state == .needsInstall, !isRebooting else { return }
        isoURL = iso
        didAutoRetry = false
        Task { await boot(.installing) }
    }
    
    func run() {
        guard state == .installed, !isRebooting else { return }
        didAutoRetry = false
        Task { await boot(.running) }
    }
    
    func turnOffSecureBoot() {
        do {
            try document?.updateConfig { $0.secureBoot = false }
        } catch {
            alertMessage = error.localizedDescription
        }
    }
    
    // MARK: Reboot / Shutdown
    
    /// Asks the guest to stop; reboots afterwards for `.reboot`. If the
    /// guest hasn't stopped within `powerRequestTimeout`, sets `forcePrompt`.
    func request(_ action: PowerAction) {
        guard canChangePower, let vm else { return }
        pendingPower = action
        powerStatus = action
        forcePrompt = nil
        powerTimeoutTask?.cancel()
        
        do {
            guard vm.canRequestStop else { throw CocoaError(.featureUnsupported) }
            try vm.requestStop()
        } catch {
            forcePrompt = action
            return
        }
        powerTimeoutTask = Task {
            do { try await Task.sleep(for: Self.powerRequestTimeout) } catch { return }
            guard self.vm === vm, pendingPower == action else { return }
            forcePrompt = action
        }
    }
    
    /// Stops the VM immediately; boots it again for `.reboot`.
    func force(_ action: PowerAction) {
        guard canChangePower, let vm else { return }
        clearPendingPower()
        isForcing = true
        powerStatus = action
        Task {
            defer { isForcing = false }
            do {
                try await vm.stop()
            } catch {
                powerStatus = nil
                alertMessage = error.localizedDescription
                return
            }
            guard self.vm === vm else { return }  // Already handled.
            let phase = state
            tearDown()
            state = restingState
            if action == .shutdown { powerStatus = nil }
            // Separate task, so this one doesn't keep the old VM alive.
            if action == .reboot { Task { await restart(phase) } }
        }
    }
    
    /// Dismisses the Force prompt; a pending Reboot still happens if the
    /// guest stops later.
    func cancelForce() {
        forcePrompt = nil
    }
    
    private func clearPendingPower() {
        powerTimeoutTask?.cancel()
        powerTimeoutTask = nil
        pendingPower = nil
        forcePrompt = nil
    }
    
    // MARK: Boot
    
    @discardableResult
    private func boot(_ phase: State, reportsErrors: Bool = true) async -> Bool {
        guard !isClosed, let document, let layout = document.layout,
              let config = document.config
                else { return false }
        
        do {
            lock = try PackageLock(root: layout.root)
            try SecureBoot.sync(enabled: config.secureBoot, layout: layout)
            let configuration = try VMConfigurationBuilder.make(
                layout: layout, isoURL: phase == .installing ? isoURL : nil)
            
            let vm = VZVirtualMachine(configuration: configuration)
            vm.delegate = self
            self.vm = vm
            state = phase
            bootStart = .now
            try await vm.start()
            return true
        } catch {
            tearDown()
            state = restingState
            if reportsErrors { alertMessage = error.localizedDescription }
            return false
        }
    }
    
    /// Boots again after Reboot. The stopped VM releases its disk and EFI
    /// store asynchronously, so an immediate start can fail with an internal
    /// error; retry quietly and only report the last failure.
    private func restart(_ phase: State) async {
        isRebooting = true
        powerStatus = .reboot
        defer {
            isRebooting = false
            powerStatus = nil
        }
        let delays: [Duration] = [
            .milliseconds(500), .seconds(1), .seconds(2), .seconds(4),
        ]
        for (index, delay) in delays.enumerated() {
            try? await Task.sleep(for: delay)
            guard !isClosed else { return }
            if await boot(phase, reportsErrors: index == delays.count - 1) {
                return
            }
        }
    }
    
    private var restingState: State {
        document?.config?.installed == true ? .installed : .needsInstall
    }
    
    private func tearDown() {
        vm = nil
        lock = nil
        bootStart = nil
    }
    
    // MARK: Stop handling (§8, §8a)
    
    fileprivate func handleStop(error: (any Error)?) {
        // Closing/quitting: no SB retry, no "installed" marking.
        let action = pendingPower
        clearPendingPower()
        powerStatus = nil
        if isClosed {
            tearDown()
            state = restingState
            resumeStopWaiter(stopped: true)
            return
        }
        
        let phase = state
        let elapsed = bootStart.map { ContinuousClock.now - $0 }
        tearDown()
        
        if action == nil, let elapsed, elapsed < Self.earlyStopWindow,
           document?.config?.secureBoot == true, !didAutoRetry
        {
            do {
                try document?.updateConfig { $0.secureBoot = false }
                didAutoRetry = true
                show(notice: "Secure Boot unsupported by guest — retrying without it.")
                Task { await boot(phase) }
                return
            } catch {
                alertMessage = error.localizedDescription
                state = restingState
                return
            }
        }
        
        if let error {
            alertMessage = error.localizedDescription
            state = restingState
            return
        }
        
        if phase == .installing {
            do {
                try document?.updateConfig { $0.installed = true }
                isoURL = nil
            } catch {
                alertMessage = error.localizedDescription
            }
        }
        state = restingState
        if action == .reboot {
            powerStatus = .reboot  // Kept through the restart.
            let phase: State = state == .installed ? .running : .installing
            Task { await restart(phase) }
        }
    }
    
    private func show(notice text: String) {
        notice = text
        Task {
            try? await Task.sleep(for: .seconds(6))
            if notice == text { notice = nil }
        }
    }
    
    // MARK: Shutdown (§10.1)
    
    /// Graceful stop, then force after timeout. The controller is closed
    /// afterwards: no further boots or auto-retries.
    func shutdown() async {
        isClosed = true
        clearPendingPower()
        powerStatus = nil
        guard let vm else { return }
        defer { shutdownPhase = nil }
        
        if vm.canRequestStop {
            shutdownPhase = .requesting
            do {
                try vm.requestStop()
                if await waitForStop(timeout: Self.shutdownTimeout) { return }
            } catch {
                // Guest refused the request; fall through to force stop.
            }
        }
        
        guard self.vm === vm else { return }  // Stopped while waiting.
        shutdownPhase = .forcing
        do {
            try await vm.stop()
        } catch {
            alertMessage = error.localizedDescription
        }
        tearDown()
        state = restingState
    }
    
    private func waitForStop(timeout: Duration) async -> Bool {
        await withCheckedContinuation { continuation in
            stopWaiter = continuation
            stopTimeoutTask = Task {
                do { try await Task.sleep(for: timeout) } catch { return }
                resumeStopWaiter(stopped: false)
            }
        }
    }
    
    private func resumeStopWaiter(stopped: Bool) {
        stopTimeoutTask?.cancel()
        stopTimeoutTask = nil
        stopWaiter?.resume(returning: stopped)
        stopWaiter = nil
    }
}

extension VMController: VZVirtualMachineDelegate {
    // The VM is created on the main queue, so callbacks arrive there.
    nonisolated func guestDidStop(_ virtualMachine: VZVirtualMachine) {
        MainActor.assumeIsolated { handleStop(error: nil) }
    }
    
    nonisolated func virtualMachine(
        _ virtualMachine: VZVirtualMachine, didStopWithError error: any Error
    ) {
        MainActor.assumeIsolated { handleStop(error: error) }
    }
}
