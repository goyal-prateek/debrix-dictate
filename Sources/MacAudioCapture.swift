import AVFoundation

@MainActor
final class MacAudioCapture: AudioCapture {
    private let worker = DispatchQueue(label: "LocalDictation.microphone", qos: .userInitiated)
    private var session: CaptureSession?

    func start(
        limit: Int,
        onReady: @escaping @MainActor () -> Void,
        onEnd: @escaping @MainActor () -> Void,
        onLevel: @escaping @Sendable (CaptureLevel) -> Void
    ) async throws {
        guard session == nil else { throw CaptureError.alreadyRecording }

        let id = UUID()
        let capture = CaptureSession(id: id, limit: limit, queue: worker, onLevel: onLevel) { [weak self] event in
            Task { @MainActor in
                guard self?.session?.id == id else { return }
                switch event {
                case .ready: onReady()
                case .ended: onEnd()
                }
            }
        }
        session = capture

        do {
            let allowed: Bool
            switch AVCaptureDevice.authorizationStatus(for: .audio) {
            case .authorized: allowed = true
            case .notDetermined: allowed = await AVCaptureDevice.requestAccess(for: .audio)
            default: allowed = false
            }

            try Task.checkCancellation()
            guard session === capture else { throw CancellationError() }
            guard allowed else { throw CaptureError.microphonePermission }

            try await capture.start()
            try Task.checkCancellation()
            guard session === capture else { throw CancellationError() }
        } catch {
            if session === capture { session = nil }
            capture.cancel()
            throw error
        }
    }

    func stop() async throws -> [Float] {
        let capture = session
        session = nil
        return try await capture?.stop() ?? []
    }

    func cancel() {
        let capture = session
        session = nil
        capture?.cancel()
    }
}

private enum CaptureEvent { case ready, ended }

private enum CaptureError: LocalizedError {
    case alreadyRecording, microphonePermission, noInput, inputChanged, inputOverrun, conversion

    var errorDescription: String? {
        switch self {
        case .alreadyRecording: "A recording is already in progress."
        case .microphonePermission: "Allow microphone access for Local Dictation in System Settings."
        case .noInput: "The microphone isn’t sending audio. Check the input in System Settings."
        case .inputChanged: "The audio device changed. Start a new recording."
        case .inputOverrun: "The Mac couldn’t keep up with microphone audio. Try recording again."
        case .conversion: "Couldn’t convert the microphone audio."
        }
    }
}

private final class CaptureSession: @unchecked Sendable {
    let id: UUID
    private let limit: Int
    private let queue: DispatchQueue
    private let onLevel: @Sendable (CaptureLevel) -> Void
    private let notify: @Sendable (CaptureEvent) -> Void

    // The tap and UI share the admission lock. The worker owns the engine, converter, and samples.
    private let admission = NSLock()
    private var accepting = true
    private var pending = 0

    private var engine: AVAudioEngine?
    private var converter: AVAudioConverter?
    private var routeObserver: NSObjectProtocol?
    private var failure: (any Error)?
    private var samples: [Float] = []
    private var lastMeterSample = 0

    init(
        id: UUID,
        limit: Int,
        queue: DispatchQueue,
        onLevel: @escaping @Sendable (CaptureLevel) -> Void,
        notify: @escaping @Sendable (CaptureEvent) -> Void
    ) {
        self.id = id
        self.limit = limit
        self.queue = queue
        self.onLevel = onLevel
        self.notify = notify
    }

    func start() async throws {
        try await withCheckedThrowingContinuation { (completion: CheckedContinuation<Void, any Error>) in
            queue.async {
                completion.resume(with: Result { try self.startEngine() })
            }
        }
    }

    func stop() async throws -> [Float] {
        seal()
        return try await withCheckedThrowingContinuation { completion in
            queue.async {
                completion.resume(with: Result { try self.finishRecording() })
            }
        }
    }

    func cancel() {
        seal()
        queue.async {
            self.stopEngine()
            self.converter = nil
            self.samples = []
        }
    }

    private func startEngine() throws {
        guard admission.withLock({ accepting }) else { throw CancellationError() }
        let engine = AVAudioEngine()
        let input = engine.inputNode
        let format = input.outputFormat(forBus: 0)

        guard format.sampleRate > 0, format.channelCount > 0 else { throw CaptureError.noInput }
        guard let output = AVAudioFormat(
            commonFormat: .pcmFormatFloat32, sampleRate: 16_000, channels: 1, interleaved: false
        ), let converter = AVAudioConverter(from: format, to: output) else {
            throw CaptureError.conversion
        }
        converter.downmix = true
        self.converter = converter

        if #available(macOS 27.0, *) {
            let frames = AVAudioFrameCount(ceil(format.sampleRate / 10))
            try input.installAudioTap(onBus: 0, bufferSize: frames, format: nil) { [weak self] buffer, _ in
                guard buffer.frameLength > 0 else { return }
                self?.enqueue { AVAudioPCMBuffer(copying: buffer) }
            }
        } else {
            input.installTap(onBus: 0, bufferSize: 1_024, format: nil) { [weak self] buffer, _ in
                guard buffer.frameLength > 0 else { return }
                self?.enqueue { Self.copy(buffer) }
            }
        }

        self.engine = engine
        do {
            try engine.start()
        } catch {
            stopEngine()
            throw error
        }

        routeObserver = NotificationCenter.default.addObserver(
            forName: .AVAudioEngineConfigurationChange, object: engine, queue: nil
        ) { [weak self] _ in
            guard let self else { return }
            self.queue.async { self.fail(CaptureError.inputChanged) }
        }

        queue.asyncAfter(deadline: .now() + 2) { [weak self] in
            guard let self, self.samples.isEmpty else { return }
            self.fail(CaptureError.noInput)
        }
    }

    private func enqueue(_ makeCopy: () -> AVAudioPCMBuffer?) {
        let reserved = admission.withLock {
            guard accepting else { return false }
            guard pending < 8 else {
                accepting = false
                queue.async { self.fail(CaptureError.inputOverrun) }
                return false
            }
            pending += 1
            return true
        }
        guard reserved else { return }

        let audio = makeCopy().map(OwnedBuffer.init)
        admission.withLock {
            guard accepting else {
                pending -= 1
                return
            }
            queue.async {
                defer { self.admission.withLock { self.pending -= 1 } }
                guard self.engine != nil, let converter = self.converter else { return }
                guard let audio else {
                    self.fail(CaptureError.conversion)
                    return
                }

                do {
                    let previousCount = self.samples.count
                    try self.appendConverted(audio.value, using: converter)
                    let count = self.samples.count
                    if count > previousCount {
                        if previousCount == 0 { self.notify(.ready) }
                        if self.lastMeterSample == 0 || count - self.lastMeterSample >= dictationSampleRate / 12 {
                            let peak = self.samples[self.lastMeterSample..<count].reduce(Float.zero) { max($0, abs($1)) }
                            self.lastMeterSample = count
                            self.onLevel(CaptureLevel(sampleCount: count, amplitude: min(1, peak * 3)))
                        }
                    }
                    if self.samples.count == self.limit {
                        self.seal()
                        self.stopEngine()
                        self.notify(.ended)
                    }
                } catch {
                    self.fail(error)
                }
            }
        }
    }

    private func finishRecording() throws -> [Float] {
        stopEngine()
        defer {
            converter = nil
            samples = []
        }
        if let failure { throw failure }
        if samples.count < limit, let converter {
            try appendConverted(nil, using: converter)
        }
        return samples
    }

    private func appendConverted(_ input: AVAudioPCMBuffer?, using converter: AVAudioConverter) throws {
        let rateRatio = converter.outputFormat.sampleRate / converter.inputFormat.sampleRate
        let capacity = AVAudioFrameCount(ceil(Double(input?.frameLength ?? 0) * rateRatio) + 512)
        guard let output = AVAudioPCMBuffer(pcmFormat: converter.outputFormat, frameCapacity: capacity) else {
            throw CaptureError.conversion
        }

        var next = input
        while samples.count < limit {
            var error: NSError?
            let status = converter.convert(to: output, error: &error) { _, inputStatus in
                if let buffer = next {
                    next = nil
                    inputStatus.pointee = .haveData
                    return buffer
                }
                inputStatus.pointee = input == nil ? .endOfStream : .noDataNow
                return nil
            }
            if let error { throw error }
            guard status != .error, let channel = output.floatChannelData?[0] else {
                throw CaptureError.conversion
            }
            let remaining = min(limit - samples.count, Int(output.frameLength))
            samples.append(contentsOf: UnsafeBufferPointer(start: channel, count: remaining))
            if status != .haveData || remaining == 0 { break }
        }
    }

    private func fail(_ error: any Error) {
        guard engine != nil else { return }
        seal()
        failure = error
        stopEngine()
        notify(.ended)
    }

    private func seal() {
        admission.withLock { accepting = false }
    }

    private func stopEngine() {
        guard let engine else { return }
        if let routeObserver { NotificationCenter.default.removeObserver(routeObserver) }
        routeObserver = nil
        engine.inputNode.removeTap(onBus: 0)
        engine.stop()
        self.engine = nil
    }

    private struct OwnedBuffer: @unchecked Sendable {
        let value: AVAudioPCMBuffer
    }

    private static func copy(_ source: AVAudioPCMBuffer) -> AVAudioPCMBuffer? {
        guard let copy = AVAudioPCMBuffer(pcmFormat: source.format, frameCapacity: source.frameLength) else {
            return nil
        }
        copy.frameLength = source.frameLength
        let sources = UnsafeMutableAudioBufferListPointer(source.mutableAudioBufferList)
        let destinations = UnsafeMutableAudioBufferListPointer(copy.mutableAudioBufferList)

        guard sources.count == destinations.count else { return nil }
        for (source, destination) in zip(sources, destinations) {
            guard source.mDataByteSize <= destination.mDataByteSize,
                  let from = source.mData, let to = destination.mData else { return nil }
            memcpy(to, from, Int(source.mDataByteSize))
        }
        return copy
    }
}
