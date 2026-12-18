import GameController
import UIKit

/// Game controllers attached to the iPad or iPhone, forwarded as host pads 0..3 through the
/// core's input helper (ControllerInput.kt). State is sent on change and every 500 ms while held.
final class ControllerBridge {
    private weak var owner: SessionViewController?
    private var slots: [GCController?] = Array(repeating: nil, count: InputPackets.pads)
    private var sent: [[UInt8]?] = Array(repeating: nil, count: InputPackets.pads)
    private var opened: Int64 = 0
    private var closed = false
    private var told = false
    private var heartbeat: Timer?

    init(owner: SessionViewController) { self.owner = owner }

    func start() {
        NotificationCenter.default.addObserver(forName: .GCControllerDidConnect, object: nil, queue: .main) { [weak self] note in
            if let c = note.object as? GCController { self?.attach(c) }
        }
        NotificationCenter.default.addObserver(forName: .GCControllerDidDisconnect, object: nil, queue: .main) { [weak self] note in
            if let c = note.object as? GCController { self?.detach(c) }
        }
        GCController.controllers().forEach(attach)
        GCController.shouldMonitorBackgroundEvents = false
    }

    private func attach(_ controller: GCController) {
        guard controller.extendedGamepad != nil, !slots.contains(where: { $0 === controller }),
              let free = slots.firstIndex(where: { $0 == nil }) else { return }
        slots[free] = controller
        controller.playerIndex = GCControllerPlayerIndex(rawValue: free) ?? .indexUnset
        controller.extendedGamepad?.valueChangedHandler = { [weak self] _, _ in self?.publish(free) }
        if owner?.liveHandle ?? 0 != 0 { closed = false; publish(free) }
    }
    private func detach(_ controller: GCController) {
        guard let slot = slots.firstIndex(where: { $0 === controller }) else { return }
        slots[slot] = nil
        if sent[slot] != nil { send(InputPackets.padDisconnect(slot)) }
        sent[slot] = nil
    }

    private func state(_ slot: Int) -> [UInt8]? {
        guard let pad = slots[slot]?.extendedGamepad else { return nil }
        var buttons = 0
        func set(_ bit: Int, _ on: Bool) { if on { buttons |= bit } }
        set(PadButtons.a, pad.buttonA.isPressed); set(PadButtons.b, pad.buttonB.isPressed)
        set(PadButtons.x, pad.buttonX.isPressed); set(PadButtons.y, pad.buttonY.isPressed)
        set(PadButtons.lb, pad.leftShoulder.isPressed); set(PadButtons.rb, pad.rightShoulder.isPressed)
        set(PadButtons.back, pad.buttonOptions?.isPressed ?? false); set(PadButtons.start, pad.buttonMenu.isPressed)
        set(PadButtons.guide, pad.buttonHome?.isPressed ?? false)
        set(PadButtons.l3, pad.leftThumbstickButton?.isPressed ?? false); set(PadButtons.r3, pad.rightThumbstickButton?.isPressed ?? false)
        set(PadButtons.up, pad.dpad.up.isPressed); set(PadButtons.down, pad.dpad.down.isPressed)
        set(PadButtons.left, pad.dpad.left.isPressed); set(PadButtons.right, pad.dpad.right.isPressed)
        let l = PadMath.stick(pad.leftThumbstick.xAxis.value, pad.leftThumbstick.yAxis.value)
        let r = PadMath.stick(pad.rightThumbstick.xAxis.value, pad.rightThumbstick.yAxis.value)
        return InputPackets.padState(pad: slot, buttons: buttons, lx: l.0, ly: l.1, rx: r.0, ry: r.1,
                                     lt: PadMath.trigger(pad.leftTrigger.value), rt: PadMath.trigger(pad.rightTrigger.value))
    }

    private var forwarding: Bool {
        guard let owner else { return false }
        return owner.isForeground && owner.liveHandle != 0 && owner.presentedViewController == nil
    }

    private func publish(_ slot: Int, force: Bool = false) {
        guard forwarding, let packet = state(slot) else { return }
        if !force && sent[slot] == packet { return }
        if send(packet) == 0 { sent[slot] = packet }
        beat()
    }

    /// 0 queued, 1 full, 2 not open, 3 rejected (input::SendStatus).
    @discardableResult
    private func send(_ packet: [UInt8]) -> Int {
        guard let owner else { return 2 }
        let handle = owner.liveHandle
        guard handle != 0, !closed else { return 2 }
        if opened != handle {
            guard NativeCore.openInput(handle) else { refuse("Controller passthrough could not start on this host"); return 2 }
            opened = handle
        }
        let status = NativeCore.sendInput(handle, packet: packet)
        if status == 2 { closed = true }
        return status
    }

    private func beat() {
        guard heartbeat == nil else { return }
        heartbeat = Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { [weak self] _ in
            guard let self else { return }
            let active = self.slots.indices.filter { self.slots[$0] != nil }
            if !self.forwarding || active.isEmpty || self.closed { self.heartbeat?.invalidate(); self.heartbeat = nil; return }
            for slot in active { self.publish(slot, force: true) }
        }
    }

    func sessionReady() { closed = false; told = false; for slot in slots.indices where slots[slot] != nil { publish(slot) } }
    func sessionEnded() { opened = 0; closed = false; sent = Array(repeating: nil, count: InputPackets.pads); heartbeat?.invalidate(); heartbeat = nil }
    func releaseAll() {
        guard sent.contains(where: { $0 != nil }) else { return }
        send(InputPackets.releaseAll)
        for slot in sent.indices where sent[slot] != nil { sent[slot] = InputPackets.padState(pad: slot, buttons: 0, lx: 0, ly: 0, rx: 0, ry: 0, lt: 0, rt: 0) }
    }
    func hostStatus(ready: Bool, text: String) {
        if !ready { refuse("Controller passthrough unavailable: \(text.isEmpty ? "no reason given" : text)") }
    }
    private func refuse(_ text: String) {
        closed = true
        if !told { told = true; owner?.briefNotice(String(text.prefix(240))) }
    }
}
