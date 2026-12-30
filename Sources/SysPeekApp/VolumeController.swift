import AudioToolbox
import CDDC
import CoreAudio
import Foundation

/// Controls the volume of the active audio output.
///
/// Preference order:
/// 1. CoreAudio's virtual main volume — used for built-in speakers, AirPods, etc.
/// 2. DDC/CI volume on the external display — used for DisplayPort/HDMI monitors
///    that expose no CoreAudio volume controls (such as the PHL 279M1RV).
///
/// DDC calls take 100-300 ms over I2C, so all hardware access happens on a
/// private utility queue. Slider writes are coalesced before hitting the wire.
final class VolumeController {
    enum Backend: Equatable {
        case none
        case coreAudio
        case ddc
    }

    struct State: Equatable {
        var available: Bool = false
        var value: Double = 0
        var muted: Bool = false
        var backend: Backend = .none
        var deviceName: String = ""
    }

    /// Called on the main queue whenever the state changes.
    var onChange: ((State) -> Void)?

    private let queue = DispatchQueue(label: "com.syspeek.volume", qos: .utility)
    private var timer: DispatchSourceTimer?
    private var started = false

    private var lastState = State()
    private var coreDevice: AudioDeviceID = 0
    private var ddcMax = 100

    private var pendingVolume: Double?
    private var pendingMute: Bool?
    private var flushScheduled = false
    private var lastInteraction = Date.distantPast

    private var defaultDeviceListener: AudioObjectPropertyListenerBlock?
    private var listenedDevice: AudioDeviceID = 0
    private var deviceListenerBlock: AudioObjectPropertyListenerBlock?
    private var ddcFailures = 0
    private var ddcRetryAfter = Date.distantPast

    deinit {
        timer?.cancel()
    }

    func start() {
        queue.async { [weak self] in
            guard let self, !self.started else { return }
            self.started = true
            self.installDefaultDeviceListener()
            let timer = DispatchSource.makeTimerSource(queue: self.queue)
            timer.schedule(deadline: .now(), repeating: .seconds(3), leeway: .milliseconds(300))
            timer.setEventHandler { [weak self] in
                self?.poll()
            }
            self.timer = timer
            timer.resume()
        }
    }

    func stop() {
        // Keep `self` alive until the queued cleanup runs so the last coalesced
        // write is flushed to the device before shutdown.
        queue.async { [self] in
            flushWrites()
            timer?.cancel()
            timer = nil
            started = false
            removeDeviceListeners()
            removeDefaultDeviceListener()
        }
    }

    func setVolume(_ fraction: Double) {
        let clamped = min(1, max(0, fraction))
        queue.async { [weak self] in
            guard let self else { return }
            self.pendingVolume = clamped
            self.lastInteraction = Date()
            self.scheduleFlush()
        }
    }

    func setMuted(_ muted: Bool) {
        queue.async { [weak self] in
            guard let self else { return }
            self.pendingMute = muted
            self.lastInteraction = Date()
            self.scheduleFlush()
        }
    }

    // MARK: - Queue work

    private func scheduleFlush() {
        guard !flushScheduled else { return }
        flushScheduled = true
        queue.asyncAfter(deadline: .now() + .milliseconds(70)) { [weak self] in
            guard let self else { return }
            self.flushScheduled = false
            self.flushWrites()
        }
    }

    private func flushWrites() {
        if let volume = pendingVolume {
            pendingVolume = nil
            let ok: Bool
            switch lastState.backend {
            case .coreAudio:
                ok = setCoreAudioVolume(coreDevice, to: volume)
            case .ddc:
                let raw = Int32((volume * Double(ddcMax)).rounded())
                ok = ddc_volume_set(raw) == 0
            case .none:
                ok = false
            }
            if ok {
                var state = lastState
                state.value = volume
                publish(state, force: true)
            } else {
                // Let the UI fall back to the last confirmed hardware value.
                publish(lastState, force: true)
            }
        }

        if let muted = pendingMute {
            pendingMute = nil
            let ok: Bool
            switch lastState.backend {
            case .coreAudio:
                ok = setCoreAudioMuted(coreDevice, to: muted)
            case .ddc:
                ok = ddc_mute_set(muted ? 1 : 0) == 0
            case .none:
                ok = false
            }
            if ok {
                var state = lastState
                state.muted = muted
                publish(state, force: true)
            } else {
                publish(lastState, force: true)
            }
        }
    }

    private func poll() {
        // Don't overwrite the control while the user is dragging or a write is
        // still coalescing, and give a recent write time to settle.
        guard pendingVolume == nil, pendingMute == nil, !flushScheduled,
              Date().timeIntervalSince(lastInteraction) > 1.0
        else { return }

        let device = defaultOutputDevice()
        updateDeviceListeners(for: device)
        let deviceName = audioDeviceName(device) ?? ""

        if let core = readCoreAudioState(device) {
            coreDevice = device
            ddcFailures = 0
            ddcRetryAfter = .distantPast
            publish(
                State(
                    available: true,
                    value: core.value,
                    muted: core.muted,
                    backend: .coreAudio,
                    deviceName: deviceName
                )
            )
            return
        }

        // A display that does not answer DDC is expensive to probe (full
        // IORegistry walk per display); back off exponentially instead of
        // retrying every poll.
        if Date() < ddcRetryAfter {
            publish(
                State(
                    available: false,
                    value: 0,
                    muted: false,
                    backend: .none,
                    deviceName: deviceName
                )
            )
            return
        }

        var value: Int32 = 0
        var maximum: Int32 = 0
        var muted: Int32 = 0
        var nameBuffer = [CChar](repeating: 0, count: 128)
        let status = deviceName.withCString { preferred -> Int32 in
            nameBuffer.withUnsafeMutableBufferPointer { buffer in
                ddc_volume_read(
                    preferred,
                    &value,
                    &maximum,
                    &muted,
                    buffer.baseAddress,
                    buffer.count
                )
            }
        }

        if status == 0, maximum > 0 {
            ddcMax = Int(maximum)
            ddcFailures = 0
            ddcRetryAfter = .distantPast
            let rawName = String(cString: nameBuffer)
            let name = rawName.isEmpty ? deviceName : rawName
            publish(
                State(
                    available: true,
                    value: Double(value) / Double(maximum),
                    muted: muted != 0,
                    backend: .ddc,
                    deviceName: name
                )
            )
        } else {
            ddcFailures = min(ddcFailures + 1, 5)
            let delay = min(30.0, 3.0 * pow(2.0, Double(ddcFailures - 1)))
            ddcRetryAfter = Date().addingTimeInterval(delay)
            publish(
                State(
                    available: false,
                    value: 0,
                    muted: false,
                    backend: .none,
                    deviceName: deviceName
                )
            )
        }
    }

    private func publish(_ state: State, force: Bool = false) {
        guard force || state != lastState else { return }
        lastState = state
        DispatchQueue.main.async { [weak self] in
            self?.onChange?(state)
        }
    }

    // MARK: - CoreAudio listeners

    private func installDefaultDeviceListener() {
        guard defaultDeviceListener == nil else { return }
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultOutputDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        let block: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
            self?.poll()
        }
        if AudioObjectAddPropertyListenerBlock(
            AudioObjectID(kAudioObjectSystemObject),
            &address,
            queue,
            block
        ) == noErr {
            defaultDeviceListener = block
        }
    }

    private func removeDefaultDeviceListener() {
        guard let block = defaultDeviceListener else { return }
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultOutputDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        AudioObjectRemovePropertyListenerBlock(
            AudioObjectID(kAudioObjectSystemObject),
            &address,
            queue,
            block
        )
        defaultDeviceListener = nil
    }

    private func updateDeviceListeners(for device: AudioDeviceID) {
        guard device != listenedDevice else { return }
        // A different output device deserves an immediate DDC attempt.
        ddcFailures = 0
        ddcRetryAfter = .distantPast
        removeDeviceListeners()
        listenedDevice = device
        guard device != 0 else { return }

        let block: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
            self?.poll()
        }
        var volumeAddress = AudioObjectPropertyAddress(
            mSelector: kAudioHardwareServiceDeviceProperty_VirtualMainVolume,
            mScope: kAudioDevicePropertyScopeOutput,
            mElement: kAudioObjectPropertyElementMain
        )
        var muteAddress = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyMute,
            mScope: kAudioDevicePropertyScopeOutput,
            mElement: kAudioObjectPropertyElementMain
        )
        let volumeStatus = AudioObjectAddPropertyListenerBlock(device, &volumeAddress, queue, block)
        let muteStatus = AudioObjectAddPropertyListenerBlock(device, &muteAddress, queue, block)
        if volumeStatus == noErr || muteStatus == noErr {
            deviceListenerBlock = block
        }
    }

    private func removeDeviceListeners() {
        guard listenedDevice != 0 else { return }
        if let block = deviceListenerBlock {
            var volumeAddress = AudioObjectPropertyAddress(
                mSelector: kAudioHardwareServiceDeviceProperty_VirtualMainVolume,
                mScope: kAudioDevicePropertyScopeOutput,
                mElement: kAudioObjectPropertyElementMain
            )
            var muteAddress = AudioObjectPropertyAddress(
                mSelector: kAudioDevicePropertyMute,
                mScope: kAudioDevicePropertyScopeOutput,
                mElement: kAudioObjectPropertyElementMain
            )
            AudioObjectRemovePropertyListenerBlock(listenedDevice, &volumeAddress, queue, block)
            AudioObjectRemovePropertyListenerBlock(listenedDevice, &muteAddress, queue, block)
        }
        listenedDevice = 0
        deviceListenerBlock = nil
    }

    // MARK: - CoreAudio

    private func defaultOutputDevice() -> AudioDeviceID {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultOutputDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var device = AudioDeviceID(0)
        var size = UInt32(MemoryLayout<AudioDeviceID>.size)
        let status = AudioObjectGetPropertyData(
            AudioObjectID(kAudioObjectSystemObject),
            &address,
            0,
            nil,
            &size,
            &device
        )
        return status == noErr ? device : 0
    }

    private func audioDeviceName(_ device: AudioDeviceID) -> String? {
        guard device != 0 else { return nil }
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioObjectPropertyName,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var name: CFString = "" as CFString
        var size = UInt32(MemoryLayout<CFString>.size)
        let status = withUnsafeMutablePointer(to: &name) { pointer in
            AudioObjectGetPropertyData(device, &address, 0, nil, &size, pointer)
        }
        guard status == noErr else { return nil }
        return name as String
    }

    private func readCoreAudioState(_ device: AudioDeviceID) -> (value: Double, muted: Bool)? {
        guard device != 0 else { return nil }
        var volumeAddress = AudioObjectPropertyAddress(
            mSelector: kAudioHardwareServiceDeviceProperty_VirtualMainVolume,
            mScope: kAudioDevicePropertyScopeOutput,
            mElement: kAudioObjectPropertyElementMain
        )
        var settable = DarwinBoolean(false)
        guard AudioObjectIsPropertySettable(device, &volumeAddress, &settable) == noErr,
              settable.boolValue
        else { return nil }

        var volume: Float32 = 0
        var volumeSize = UInt32(MemoryLayout<Float32>.size)
        guard AudioObjectGetPropertyData(device, &volumeAddress, 0, nil, &volumeSize, &volume) == noErr else {
            return nil
        }

        var muted = false
        var muteAddress = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyMute,
            mScope: kAudioDevicePropertyScopeOutput,
            mElement: kAudioObjectPropertyElementMain
        )
        var muteValue: UInt32 = 0
        var muteSize = UInt32(MemoryLayout<UInt32>.size)
        if AudioObjectGetPropertyData(device, &muteAddress, 0, nil, &muteSize, &muteValue) == noErr {
            muted = muteValue != 0
        }
        return (Double(volume), muted)
    }

    private func setCoreAudioVolume(_ device: AudioDeviceID, to value: Double) -> Bool {
        guard device != 0 else { return false }
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwareServiceDeviceProperty_VirtualMainVolume,
            mScope: kAudioDevicePropertyScopeOutput,
            mElement: kAudioObjectPropertyElementMain
        )
        var volume = Float32(min(1, max(0, value)))
        let status = AudioObjectSetPropertyData(
            device,
            &address,
            0,
            nil,
            UInt32(MemoryLayout<Float32>.size),
            &volume
        )
        return status == noErr
    }

    private func setCoreAudioMuted(_ device: AudioDeviceID, to muted: Bool) -> Bool {
        guard device != 0 else { return false }
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyMute,
            mScope: kAudioDevicePropertyScopeOutput,
            mElement: kAudioObjectPropertyElementMain
        )
        var value: UInt32 = muted ? 1 : 0
        let status = AudioObjectSetPropertyData(
            device,
            &address,
            0,
            nil,
            UInt32(MemoryLayout<UInt32>.size),
            &value
        )
        return status == noErr
    }
}
