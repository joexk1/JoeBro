// Connect an app to Trace Engine. Copy this one file into your app.
//
// The button, with everything handled (code, waiting, errors, connected):
//
//     TraceConnectButton(appName: "My App") { connection in
//         save(connection.baseURL, connection.key)   // use with any OpenAI client
//     }
//
// It looks like a standard macOS button. Restyle it with
// .traceConnectStyle(.filled | .outline | .compact), change
// its words with `title:`, or draw your own with the `label:` initialiser.
// Or skip the button and call the flow yourself:
//
//     let connection = try await TraceConnect.connect(appName: "My App") { code in
//         // Show `code` (for example "TULIP-42") until connect returns.
//     }
//
// The user sees a window from Trace Engine asking to approve "My App" with
// the same code. Store the key in the Keychain. If a request later answers
// 401, the user removed your app: clear the key and show the button again.
//
// No dependencies. macOS 14 or later. Apache-2.0.

import AppKit
import Foundation
import SwiftUI

public enum TraceConnect {
    public struct Connection: Sendable {
        public let baseURL: URL
        public let key: String
    }

    /// Connecting failed. `message` is fit to show the user.
    public struct Failure: Error, LocalizedError, Sendable {
        public let message: String
        public var errorDescription: String? { message }
    }

    static let deviceGrant = "urn:ietf:params:oauth:grant-type:device_code"

    static var stateDir: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("TraceEngine", isDirectory: true)
    }

    static func port() -> Int? {
        struct RunFile: Decodable { let port: Int }
        guard let data = try? Data(contentsOf: stateDir.appendingPathComponent("gateway.json")) else { return nil }
        return (try? JSONDecoder().decode(RunFile.self, from: data))?.port
    }

    static let downloadPage = URL(string: "https://www.yourtraceapp.com/engine/")!
    /// How long to wait while someone installs Trace Engine.
    static let installWait: Duration = .seconds(15 * 60)

    static func waitForPort(_ limit: Duration) async throws -> Int? {
        let deadline = ContinuousClock.now + limit
        while ContinuousClock.now < deadline {
            if let p = port() { return p }
            try await Task.sleep(for: .seconds(1))
        }
        return nil
    }

    /// Finds the running Trace Engine. Opens it if it is installed; if not,
    /// opens the download page and waits while the person installs it.
    static func findGateway(installing: @MainActor @Sendable () -> Void) async throws -> Int {
        if let p = port() { return p }
        let link = URL(string: "traceengine://connect")!
        let opened = await MainActor.run {
            NSWorkspace.shared.urlForApplication(toOpen: link) != nil && NSWorkspace.shared.open(link)
        }
        if opened, let p = try await waitForPort(.seconds(20)) { return p }
        await MainActor.run { _ = NSWorkspace.shared.open(downloadPage) }
        await installing()
        if let p = try await waitForPort(installWait) { return p }
        throw Failure(message: "Trace Engine isn't installed yet. Install it from yourtraceapp.com/engine, then try again.")
    }

    /// Refuses redirects, so the request never leaves this Mac.
    private final class StayLocal: NSObject, URLSessionTaskDelegate {
        func urlSession(_ session: URLSession, task: URLSessionTask,
                        willPerformHTTPRedirection response: HTTPURLResponse,
                        newRequest request: URLRequest) async -> URLRequest? { nil }
    }

    static func post(_ port: Int, _ path: String, _ body: [String: String]) async throws -> (Int, [String: Any]) {
        var req = URLRequest(url: URL(string: "http://127.0.0.1:\(port)\(path)")!)
        req.httpMethod = "POST"
        req.timeoutInterval = 30
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = try JSONSerialization.data(withJSONObject: body)
        do {
            let (data, resp) = try await URLSession.shared.data(for: req, delegate: StayLocal())
            let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] ?? [:]
            return ((resp as? HTTPURLResponse)?.statusCode ?? 0, json)
        } catch {
            throw Failure(message: "Could not reach Trace Engine. Check it is running.")
        }
    }

    /// Runs the whole flow and returns once the user approves. `onCode` is
    /// called once, on the main actor, with the code to show. If Trace Engine
    /// isn't installed, the download page opens, `onInstalling` is called,
    /// and this keeps waiting, then connects with no second click.
    public static func connect(appName: String,
                               onInstalling: @MainActor @Sendable () -> Void = {},
                               onCode: @MainActor @Sendable (String) -> Void) async throws -> Connection {
        let port = try await findGateway(installing: onInstalling)
        let (status, start) = try await post(port, "/oauth/device_authorization", ["client_name": appName])
        guard status == 200, let device = start["device_code"] as? String, let user = start["user_code"] as? String else {
            throw Failure(message: start["error_description"] as? String ?? "Trace Engine refused the request.")
        }
        await onCode(user)

        var interval = max(1, start["interval"] as? Int ?? 1)
        let deadline = Date().addingTimeInterval(TimeInterval(start["expires_in"] as? Int ?? 300))
        while Date() < deadline {
            try Task.checkCancellation()
            // The gateway holds this open until the user decides (up to 10 s).
            let (status, tok) = try await post(port, "/oauth/token",
                                               ["grant_type": deviceGrant, "device_code": device])
            if status == 200, let key = tok["access_token"] as? String,
               let base = tok["base_url"] as? String, let url = URL(string: base) {
                return Connection(baseURL: url, key: key)
            }
            switch tok["error"] as? String {
            case "authorization_pending":
                continue
            case "slow_down":
                interval += 1
                try await Task.sleep(for: .seconds(interval))
            case "access_denied":
                throw Failure(message: "The request was denied in Trace Engine.")
            case "expired_token":
                throw Failure(message: "Nobody approved the request in time. Try again.")
            default:
                throw Failure(message: tok["error_description"] as? String ?? "Connecting failed.")
            }
        }
        throw Failure(message: "Nobody approved the request in time. Try again.")
    }
}

// MARK: - The button

/// Where the button is in the flow. Passed to custom labels.
public enum TraceConnectPhase: Equatable, Sendable {
    case idle
    /// Finding or opening Trace Engine.
    case opening
    /// Trace Engine isn't installed. The download page is open and the
    /// button connects by itself once it's installed.
    case installing
    /// Waiting for the user to approve; show this code.
    case waiting(code: String)
    case connected
    case failed(message: String)
}

/// The look of the standard button.
public enum TraceConnectStyle: Sendable {
    /// A standard macOS button with the Trace mark, so it sits naturally
    /// beside your other buttons. The default.
    case native
    /// Navy with cream text and the Trace mark, for a sign-in style screen.
    case filled
    /// A quiet outline for busy settings screens.
    case outline
    /// Mark and words only, for toolbars and tight rows.
    case compact
}

private struct TraceConnectStyleKey: EnvironmentKey {
    static let defaultValue: TraceConnectStyle = .native
}

extension EnvironmentValues {
    var traceConnectStyle: TraceConnectStyle {
        get { self[TraceConnectStyleKey.self] }
        set { self[TraceConnectStyleKey.self] = newValue }
    }
}

extension View {
    /// Chooses how TraceConnectButtons inside this view look.
    public func traceConnectStyle(_ style: TraceConnectStyle) -> some View {
        environment(\.traceConnectStyle, style)
    }
}

/// A Connect Trace button that runs the whole flow: it opens Trace Engine if
/// needed, shows the code while the user approves, and hands you the
/// connection. Pass `isConnected: true` if you already hold a key, and it
/// offers to reconnect instead.
public struct TraceConnectButton<Label: View>: View {
    let appName: String
    let title: String
    let isConnected: Bool
    let onConnect: @MainActor (TraceConnect.Connection) -> Void
    let label: ((TraceConnectPhase) -> Label)?

    @Environment(\.traceConnectStyle) private var style
    @State private var phase: TraceConnectPhase = .idle
    @State private var task: Task<Void, Never>?

    public var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            if label == nil && style == .native {
                Button(action: tapped) {
                    HStack(spacing: 6) {
                        if isBusy {
                            ProgressView().controlSize(.mini)
                        } else {
                            TraceMark()
                                .stroke(style: StrokeStyle(lineWidth: 1.6, lineCap: .round))
                                .frame(width: 14, height: 14)
                        }
                        Text(buttonTitle)
                    }
                }
                .disabled(isBusy)
                .accessibilityLabel(accessibilityText)
            } else {
                Button(action: tapped) {
                    if let label { label(shownPhase) } else { standardLabel }
                }
                .buttonStyle(.plain)
                .disabled(isBusy)
                .accessibilityLabel(accessibilityText)
            }

            if label == nil { statusLine }
        }
        .onDisappear { task?.cancel() }
    }

    private var shownPhase: TraceConnectPhase {
        if phase == .idle && isConnected { return .connected }
        return phase
    }

    private var isBusy: Bool {
        switch phase {
        case .opening, .installing, .waiting: true
        default: false
        }
    }

    private var buttonTitle: String {
        switch shownPhase {
        case .opening, .installing, .waiting: "Waiting for Trace…"
        case .connected: "Reconnect Trace"
        default: title
        }
    }

    private var accessibilityText: String {
        if case .waiting(let code) = phase { return "Waiting for approval in Trace Engine. Code \(code)" }
        return buttonTitle
    }

    private func tapped() {
        task?.cancel()
        phase = .opening
        task = Task { @MainActor in
            do {
                let c = try await TraceConnect.connect(appName: appName,
                                                      onInstalling: { phase = .installing },
                                                      onCode: { code in phase = .waiting(code: code) })
                phase = .connected
                onConnect(c)
            } catch is CancellationError {
                phase = .idle
            } catch {
                phase = .failed(message: error.localizedDescription)
            }
        }
    }

    // MARK: Standard look

    private static var navy: Color { Color(red: 0x0B / 255, green: 0x1F / 255, blue: 0x3A / 255) }
    private static var cream: Color { Color(red: 1, green: 0xF8 / 255, blue: 0xEA / 255) }
    private static var sage: Color { Color(red: 0x46 / 255, green: 0x60 / 255, blue: 0x3F / 255) }
    private static var rose: Color { Color(red: 0x9D / 255, green: 0x4A / 255, blue: 0x2E / 255) }

    @ViewBuilder private var standardLabel: some View {
        let mark = TraceMark()
            .stroke(style: StrokeStyle(lineWidth: 2.1, lineCap: .round))
            .frame(width: 18, height: 18)
        let content = HStack(spacing: 8) {
            if isBusy {
                ProgressView().controlSize(.small).frame(width: 18, height: 18)
            } else {
                mark
            }
            Text(buttonTitle).font(.system(size: style == .compact ? 12.5 : 13, weight: style == .compact ? .medium : .semibold))
        }
        switch style {
        case .native, .filled:
            content
                .foregroundStyle(Self.cream)
                .padding(.horizontal, 14)
                .frame(height: 34)
                .background(Self.navy.opacity(isBusy ? 0.75 : 1), in: RoundedRectangle(cornerRadius: 9, style: .continuous))
                .contentShape(Rectangle())
        case .outline:
            content
                .foregroundStyle(Self.navy)
                .padding(.horizontal, 14)
                .frame(height: 34)
                .overlay(RoundedRectangle(cornerRadius: 9, style: .continuous).strokeBorder(Self.navy.opacity(0.25)))
                .contentShape(Rectangle())
        case .compact:
            content
                .foregroundStyle(.primary)
                .contentShape(Rectangle())
        }
    }

    @ViewBuilder private var statusLine: some View {
        switch phase {
        case .installing:
            HStack(spacing: 6) {
                Text("Install Trace Engine from the page that opened. This connects when it's ready.")
                Button("Cancel") { task?.cancel() }.buttonStyle(.link)
            }
            .font(.caption)
            .foregroundStyle(.secondary)
        case .waiting(let code):
            (Text("Approve in Trace Engine. Code ") + Text(code).fontWeight(.semibold).monospaced())
                .font(.caption)
                .foregroundStyle(.secondary)
                .textSelection(.enabled)
        case .connected:
            SwiftUI.Label("Connected · the AI runs on this Mac", systemImage: "checkmark.circle.fill")
                .font(.caption)
                .foregroundStyle(.green)
        case .failed(let message):
            Text(message).font(.caption).foregroundStyle(.red)
        default:
            EmptyView()
        }
    }
}

extension TraceConnectButton where Label == Never {
    /// The standard button.
    public init(appName: String, title: String = "Connect Trace", isConnected: Bool = false,
                onConnect: @escaping @MainActor (TraceConnect.Connection) -> Void) {
        self.appName = appName
        self.title = title
        self.isConnected = isConnected
        self.onConnect = onConnect
        self.label = nil
    }
}

extension TraceConnectButton {
    /// Your own label, drawn for each phase. The flow is still handled for you.
    public init(appName: String, isConnected: Bool = false,
                onConnect: @escaping @MainActor (TraceConnect.Connection) -> Void,
                @ViewBuilder label: @escaping (TraceConnectPhase) -> Label) {
        self.appName = appName
        self.title = "Connect Trace"
        self.isConnected = isConnected
        self.onConnect = onConnect
        self.label = label
    }
}

/// The Trace loop, the brand mark, as a shape. Stroke it with round caps.
public struct TraceMark: Shape {
    public init() {}

    public func path(in rect: CGRect) -> Path {
        // Drawn on the official artwork's 1024 grid, then fitted to rect.
        let box = CGRect(x: 150, y: 245, width: 725, height: 525)
        let s = min(rect.width / box.width, rect.height / box.height)
        let ox = rect.midX - box.midX * s, oy = rect.midY - box.midY * s
        func p(_ x: CGFloat, _ y: CGFloat) -> CGPoint { CGPoint(x: ox + x * s, y: oy + y * s) }
        var path = Path()
        path.move(to: p(326, 768))
        path.addCurve(to: p(158, 560), control1: p(220, 750), control2: p(150, 670))
        path.addCurve(to: p(612, 253), control1: p(170, 410), control2: p(400, 262))
        path.addCurve(to: p(866, 460), control1: p(790, 246), control2: p(872, 340))
        path.addCurve(to: p(596, 694), control1: p(858, 600), control2: p(740, 700))
        path.addCurve(to: p(411, 615), control1: p(520, 691), control2: p(455, 662))
        return path
    }
}
