import SwiftUI
import AVFoundation

// MARK: - Living ASCII Orb (macOS)

private struct MacLivingAsciiOrbView: View {
    let inputLevel: Float
    let outputLevel: Float
    let phase: MacLiveController.Phase
    let inkColor: Color

    private static let chars = Array(" .·'`:-=+*x#%@")

    var body: some View {
        TimelineView(.animation(minimumInterval: 1.0 / 60.0)) { timeline in
            Canvas { ctx, size in
                let t = timeline.date.timeIntervalSinceReferenceDate
                let cols = 64
                let rows = 64
                let cellW = size.width / CGFloat(cols)
                let cellH = size.height / CGFloat(rows)
                let fontSize = max(5.5, min(cellW, cellH) * 1.08)
                let font = Font.system(size: fontSize, weight: .semibold, design: .monospaced)

                let energy = CGFloat(max(inputLevel, outputLevel))
                let speed: Double = switch phase {
                case .speaking: 2.3
                case .tool, .thinking: 1.85
                case .listening: 0.95 + Double(inputLevel) * 1.4
                case .connecting: 0.7
                }
                let baseRadius: CGFloat = 0.60 + energy * 0.22
                let n = Self.chars.count

                for r in 0..<rows {
                    let ny = (CGFloat(r) + 0.5) / CGFloat(rows) * 2 - 1
                    for c in 0..<cols {
                        let nx = (CGFloat(c) + 0.5) / CGFloat(cols) * 2 - 1
                        let dist = hypot(nx, ny)
                        let ang = atan2(ny, nx)

                        let ripple = sin(ang * 3.0 + t * speed) * 0.065
                            + cos(ang * 5.0 - t * speed * 1.35) * 0.045
                            + sin(dist * 7.5 - t * speed * 2.1) * (0.04 + energy * 0.14)
                        let edge = baseRadius + ripple * (0.45 + energy * 1.25)
                        if dist > edge + 0.08 { continue }

                        let core = max(0.0, 1.0 - Double(dist / max(0.01, edge)))
                        let waveY = cos(Double(ny) * 4.4 - t * speed * 0.7)
                        let flow = 0.5 + 0.5 * sin(Double(nx) * 4.8 + t * speed * 0.9 + waveY)
                        let intensity = min(1.0, max(0.0, core * (0.52 + 0.48 * flow) + Double(energy) * 0.22 * core))
                        let idx = min(n - 1, max(1, Int(intensity * Double(n - 1))))

                        let ch = String(Self.chars[idx])
                        let alpha = min(1.0, max(0.14, core * 0.95))
                        let resolved = ctx.resolve(Text(ch).font(font).foregroundStyle(inkColor.opacity(alpha)))
                        ctx.draw(resolved, at: CGPoint(x: (CGFloat(c) + 0.5) * cellW, y: (CGFloat(r) + 0.5) * cellH))
                    }
                }
            }
        }
    }
}

// MARK: - Live Audio + SSE Controller (macOS)

@MainActor @Observable
final class MacLiveController {
    enum Phase: Equatable { case connecting, listening, thinking, tool, speaking }

    var phase: Phase = .connecting
    var statusLabel = "connecting"
    var inputLevel: Float = 0
    var outputLevel: Float = 0
    var isMuted = false
    var errorMessage: String?

    private let onTurnSaved: () -> Void
    private var engine = AVAudioEngine()
    private var player = AVAudioPlayerNode()
    private let playFormat = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 24000, channels: 1, interleaved: false)!
    private var running = false
    private var streamTask: Task<Void, Never>?

    private var captured = Data()
    private var speaking = false
    private var silenceStart: Date?
    private var speechStart: Date?
    private var lastPlaybackEnd: Date = .distantPast
    private var activeBuffers = 0
    private var pendingPCM = Data()
    private var bargeFrames = 0
    private let vadThreshold: Float = 0.018
    private let bargeThreshold: Float = 0.075
    private let silenceDuration: TimeInterval = 0.62

    init(onTurnSaved: @escaping () -> Void) {
        self.onTurnSaved = onTurnSaved
    }

    func start() async {
        guard !running else { return }
        if DemoMode.active {
            running = true
            phase = .listening
            statusLabel = "listening"
            inputLevel = 0.42
            return
        }
        let granted = await AVCaptureDevice.requestAccess(for: .audio)
        guard granted else {
            errorMessage = "Microphone permission is required for Live Voice."
            statusLabel = "mic blocked"
            return
        }
        do {
            engine = AVAudioEngine()
            player = AVAudioPlayerNode()
            engine.attach(player)
            engine.connect(player, to: engine.mainMixerNode, format: playFormat)

            let input = engine.inputNode
            let hwFormat = input.outputFormat(forBus: 0)
            guard hwFormat.sampleRate > 0 else { throw APIError.badResponse }
            let srcRate = hwFormat.sampleRate

            input.installTap(onBus: 0, bufferSize: 2048, format: hwFormat) { [weak self] buf, _ in
                guard let self, let ch = buf.floatChannelData?[0] else { return }
                let n = Int(buf.frameLength)
                guard n > 0 else { return }
                var sumSq: Float = 0
                for i in 0..<n { let v = ch[i]; sumSq += v * v }
                let rms = sqrt(sumSq / Float(n))

                let ratio = srcRate / 16000.0
                let outCount = max(1, Int(Double(n) / ratio))
                var pcm16 = Data(count: outCount * 2)
                pcm16.withUnsafeMutableBytes { dst in
                    let out = dst.bindMemory(to: Int16.self)
                    for i in 0..<outCount {
                        let pos = Double(i) * ratio
                        let i0 = min(n - 1, Int(pos))
                        let i1 = min(n - 1, i0 + 1)
                        let frac = Float(pos - Double(i0))
                        let sample = ch[i0] * (1 - frac) + ch[i1] * frac
                        out[i] = Int16(max(-1.0, min(1.0, sample)) * 32767.0)
                    }
                }
                Task { @MainActor in self.handleMicChunk(pcm16, rms: rms) }
            }

            engine.prepare()
            try engine.start()
            player.play()
            running = true
            phase = .listening
            statusLabel = "listening"
            await APIClient.shared.liveReset()
        } catch {
            errorMessage = error.localizedDescription
            statusLabel = "audio error"
        }
    }

    func stop() {
        running = false
        streamTask?.cancel()
        streamTask = nil
        player.stop()
        engine.inputNode.removeTap(onBus: 0)
        engine.stop()
        captured.removeAll()
        pendingPCM.removeAll()
        activeBuffers = 0
        outputLevel = 0
        inputLevel = 0
    }

    func toggleMute() {
        isMuted.toggle()
        if isMuted {
            inputLevel = 0
            speaking = false
            captured.removeAll()
            if phase == .listening { statusLabel = "muted" }
        } else if phase == .listening {
            statusLabel = "listening"
        }
    }

    private func handleMicChunk(_ pcm16: Data, rms: Float) {
        guard running, !isMuted else { return }
        inputLevel = min(1, rms * 10.0)
        let now = Date()

        // Barge-in if user speaks loudly while assistant is speaking
        if phase == .speaking {
            if rms > bargeThreshold {
                bargeFrames += 1
                if bargeFrames >= 3 {
                    bargeFrames = 0
                    interruptPlayback()
                    speaking = true
                    speechStart = now
                    silenceStart = nil
                    captured = pcm16
                }
            } else {
                bargeFrames = 0
            }
            return
        }

        guard phase == .listening else { return }
        if now.timeIntervalSince(lastPlaybackEnd) < 0.22 { return }

        if rms > vadThreshold {
            if !speaking {
                speaking = true
                speechStart = now
                captured.removeAll(keepingCapacity: true)
            }
            silenceStart = nil
            captured.append(pcm16)
        } else if speaking {
            captured.append(pcm16)
            if silenceStart == nil { silenceStart = now }
            if let s0 = silenceStart, now.timeIntervalSince(s0) >= silenceDuration {
                let dur = now.timeIntervalSince(speechStart ?? now)
                let payload = captured
                captured.removeAll()
                speaking = false
                silenceStart = nil
                if dur >= 0.35 && payload.count >= 6400 {
                    sendTurn(pcm16: payload)
                }
            }
        }
    }

    private func interruptPlayback() {
        streamTask?.cancel()
        streamTask = nil
        player.stop()
        player.play()
        pendingPCM.removeAll()
        activeBuffers = 0
        outputLevel = 0
        phase = .listening
        statusLabel = "listening"
    }

    private func sendTurn(pcm16: Data) {
        streamTask?.cancel()
        phase = .thinking
        statusLabel = "hearing you"
        errorMessage = nil
        pendingPCM.removeAll()

        streamTask = Task { [weak self] in
            guard let self else { return }
            do {
                let (req, session) = try APIClient.shared.liveStream("api/live/turn", body: ["audio_b64": pcm16.base64EncodedString()])
                let (bytes, response) = try await session.bytes(for: req)
                if let http = response as? HTTPURLResponse, http.statusCode >= 400 {
                    throw APIError.http(http.statusCode, "Live voice error")
                }
                var streamDone = false
                for try await line in bytes.lines {
                    if Task.isCancelled { break }
                    guard line.hasPrefix("data: ") else { continue }
                    let raw = String(line.dropFirst(6))
                    guard let data = raw.data(using: .utf8),
                          let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                          let type = obj["type"] as? String else { continue }
                    switch type {
                    case "status":
                        if let label = obj["label"] as? String { statusLabel = label }
                        if obj["tool"] != nil { phase = .tool }
                    case "filler_end":
                        flushPendingAudio()
                        phase = .tool
                    case "audio":
                        if let ab64 = obj["audio_b64"] as? String, let pcm = Data(base64Encoded: ab64) {
                            let isFiller = (obj["filler"] as? Bool) == true
                            if !isFiller && phase != .speaking {
                                phase = .speaking
                                if statusLabel == "thinking" || statusLabel == "hearing you" || statusLabel.hasPrefix("checking") {
                                    statusLabel = "speaking"
                                }
                            }
                            schedulePCM16(pcm)
                        }
                    case "error":
                        errorMessage = obj["detail"] as? String ?? "Live voice error"
                        statusLabel = "error"
                    case "done":
                        onTurnSaved()
                        streamDone = true
                    default:
                        break
                    }
                    if streamDone { break }
                }
                flushPendingAudio()
                if running && activeBuffers == 0 {
                    phase = .listening
                    statusLabel = isMuted ? "muted" : "listening"
                }
            } catch is CancellationError {
                return
            } catch {
                if !Task.isCancelled {
                    errorMessage = error.localizedDescription
                    statusLabel = "disconnected"
                    phase = .listening
                }
            }
        }
    }

    private func schedulePCM16(_ pcm: Data) {
        pendingPCM.append(pcm)
        if pendingPCM.count >= 7200 { flushPendingAudio() }
    }

    private func flushPendingAudio() {
        guard !pendingPCM.isEmpty else { return }
        let chunk = pendingPCM
        pendingPCM.removeAll(keepingCapacity: true)
        let samples = chunk.count / 2
        guard samples > 0, let buf = AVAudioPCMBuffer(pcmFormat: playFormat, frameCapacity: AVAudioFrameCount(samples)) else { return }
        buf.frameLength = AVAudioFrameCount(samples)
        var sumSq: Float = 0
        if let dst = buf.floatChannelData?[0] {
            chunk.withUnsafeBytes { raw in
                let src = raw.bindMemory(to: Int16.self)
                for i in 0..<samples {
                    let v = Float(src[i]) / 32768.0
                    dst[i] = v
                    sumSq += v * v
                }
            }
        }
        let rms = sqrt(sumSq / Float(samples))
        outputLevel = min(1, rms * 6.5)
        activeBuffers += 1
        if !player.isPlaying { player.play() }
        player.scheduleBuffer(buf) { [weak self] in
            Task { @MainActor in
                guard let self else { return }
                self.activeBuffers = max(0, self.activeBuffers - 1)
                if self.activeBuffers == 0 {
                    self.outputLevel = 0
                    self.lastPlaybackEnd = Date()
                    if self.running && self.phase == .speaking {
                        self.phase = .listening
                        self.statusLabel = self.isMuted ? "muted" : "listening"
                    }
                }
            }
        }
    }
}

// MARK: - Live Voice Overlay View (macOS)

struct MacLiveVoiceView: View {
    let onTurnSaved: () -> Void
    let onClose: () -> Void
    @State private var controller: MacLiveController

    init(onTurnSaved: @escaping () -> Void, onClose: @escaping () -> Void) {
        self.onTurnSaved = onTurnSaved
        self.onClose = onClose
        _controller = State(initialValue: MacLiveController(onTurnSaved: onTurnSaved))
    }

    var body: some View {
        ZStack {
            JB.panelFill.opacity(0.98)

            VStack(spacing: 24) {
                Spacer(minLength: 0)

                MacLivingAsciiOrbView(
                    inputLevel: controller.inputLevel,
                    outputLevel: controller.outputLevel,
                    phase: controller.phase,
                    inkColor: JB.ink
                )
                .frame(width: 280, height: 280)

                Text(controller.statusLabel)
                    .font(.jb(13, .medium))
                    .foregroundStyle(JB.ink2)
                    .tracking(0.3)

                if let err = controller.errorMessage {
                    Text(err)
                        .font(.jb(12))
                        .foregroundStyle(JB.danger)
                        .multilineTextAlignment(.center)
                        .frame(maxWidth: 360)
                }

                Spacer(minLength: 0)

                HStack(spacing: 14) {
                    Button {
                        controller.toggleMute()
                    } label: {
                        Label(controller.isMuted ? "Unmute" : "Mute",
                              systemImage: controller.isMuted ? "mic.slash.fill" : "mic.fill")
                            .font(.jb(13, .medium))
                            .padding(.horizontal, 14)
                            .padding(.vertical, 8)
                    }
                    .buttonStyle(.plain)
                    .background(Capsule().fill(JB.readFill).overlay(Capsule().strokeBorder(JB.line, lineWidth: 1)))

                    Button {
                        controller.stop()
                        onClose()
                    } label: {
                        Label("End live", systemImage: "xmark")
                            .font(.jb(13, .medium))
                            .foregroundStyle(.white)
                            .padding(.horizontal, 16)
                            .padding(.vertical, 8)
                    }
                    .buttonStyle(.plain)
                    .background(Capsule().fill(JB.danger))
                }
                .padding(.bottom, 28)
            }
            .padding(24)
        }
        .clipShape(RoundedRectangle(cornerRadius: JB.rPanel, style: .continuous))
        .task { await controller.start() }
        .onDisappear { controller.stop() }
    }
}
