//
//  RemoteControl.swift
//  StikDebug
//
//  Lets a computer change this iPhone's simulated location from anywhere. The iPhone holds the
//  location by itself, so it stays when the computer is off.
//
//  The two sides leave each other messages on a relay (ntfy.sh). Both derive the same key from a
//  code the person copies once, and every message is encrypted with it, so the relay can't read
//  locations or make up commands. Nothing here is specific to iOS, so it can be tested on a Mac.
//

import Combine
import CryptoKit
import Foundation

// MARK: - Messages

struct RemoteCommand: Codable, Equatable {
    enum Action: String, Codable { case set, stop, ping }
    var v = 1
    /// Always goes up. An old message sent again by the relay is ignored because of it.
    var seq: Int64
    var action: Action
    var lat: Double?
    var lon: Double?
}

struct RemoteReport: Codable, Equatable {
    var v = 1
    var seq: Int64
    /// The last command this answers.
    var ack: Int64
    /// holding, trying, manual (changed on the iPhone) or real.
    var state: String
    var lat: Double?
    var lon: Double?
    var code: Int32?
}

/// Everything derived from the shared code.
struct RemoteChannel {
    enum Direction: String { case toPhone = "to-phone", fromPhone = "from-phone" }

    static let codeLength = 20
    private static let alphabet = Set("0123456789ABCDEFGHJKMNPQRSTVWXYZ")
    private static let salt = Data("location-changer-remote-v1".utf8)
    private static let paddedLength = 192

    let code: String
    private let key: SymmetricKey

    init?(code text: String) {
        guard let code = Self.normalized(text) else { return nil }
        self.code = code
        key = Self.derive(code, "key", 32)
    }

    /// Forgives lower case, dashes, spaces and letters that look like digits.
    static func normalized(_ text: String) -> String? {
        let look = ["O": "0", "I": "1", "L": "1"]
        let code = text.uppercased().filter { $0.isLetter || $0.isNumber }
            .map { look[String($0)] ?? String($0) }.joined()
        guard code.count == codeLength, code.allSatisfy(alphabet.contains) else { return nil }
        return code
    }

    private static func derive(_ code: String, _ purpose: String, _ length: Int) -> SymmetricKey {
        HKDF<SHA256>.deriveKey(inputKeyMaterial: SymmetricKey(data: Data(code.utf8)), salt: salt,
                               info: Data(purpose.utf8), outputByteCount: length)
    }

    func topic(_ direction: Direction) -> String {
        Self.derive(code, "topic " + direction.rawValue, 16).withUnsafeBytes { bytes in
            "lc" + bytes.map { String(format: "%02x", $0) }.joined()
        }
    }

    func seal<T: Encodable>(_ message: T, _ direction: Direction) throws -> String {
        var data = try JSONEncoder().encode(message)
        // Same length every time, so the size gives nothing away.
        data.append(Data(repeating: 0x20, count: max(0, Self.paddedLength - data.count)))
        return try ChaChaPoly.seal(data, using: key, authenticating: Data(direction.rawValue.utf8))
            .combined.base64EncodedString()
    }

    func open<T: Decodable>(_ type: T.Type, _ text: String, _ direction: Direction) -> T? {
        guard let data = Data(base64Encoded: text),
              let box = try? ChaChaPoly.SealedBox(combined: data),
              let plain = try? ChaChaPoly.open(box, using: key, authenticating: Data(direction.rawValue.utf8)) else { return nil }
        return try? JSONDecoder().decode(type, from: plain)
    }
}

// MARK: - Relay

struct RemoteRelay {
    struct Message: Decodable {
        let id: String
        let event: String
        let message: String?
    }

    enum Problem: Error { case refused(Int) }

    let server: URL
    private let session: URLSession

    init(server: URL) {
        self.server = server
        let configuration = URLSessionConfiguration.ephemeral
        // The relay sends a sign of life every 45 seconds, so 100 silent seconds means a dead link.
        configuration.timeoutIntervalForRequest = 100
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        session = URLSession(configuration: configuration)
    }

    private func url(_ topic: String, since: String, poll: Bool) -> URL {
        var parts = URLComponents(url: server.appendingPathComponent(topic).appendingPathComponent("json"),
                                  resolvingAgainstBaseURL: false)!
        parts.queryItems = [URLQueryItem(name: "since", value: since)] + (poll ? [URLQueryItem(name: "poll", value: "1")] : [])
        return parts.url!
    }

    private static func check(_ response: URLResponse) throws {
        if let status = (response as? HTTPURLResponse)?.statusCode, !(200..<300).contains(status) {
            throw Problem.refused(status)
        }
    }

    /// What was sent while nobody was listening.
    func waiting(on topic: String, since: String) async throws -> [Message] {
        let (data, response) = try await session.data(from: url(topic, since: since, poll: true))
        try Self.check(response)
        return data.split(separator: 0x0A).compactMap { try? JSONDecoder().decode(Message.self, from: Data($0)) }
    }

    /// Stays open and calls back for every line, until the link breaks.
    func listen(on topic: String, since: String, opened: @MainActor () -> Void,
                _ receive: @MainActor (Message) async -> Void) async throws {
        let (bytes, response) = try await session.bytes(from: url(topic, since: since, poll: false))
        try Self.check(response)
        await opened()
        for try await line in bytes.lines {
            if let message = try? JSONDecoder().decode(Message.self, from: Data(line.utf8)) {
                await receive(message)
            }
        }
    }

    func send(_ text: String, to topic: String) async throws {
        var request = URLRequest(url: server.appendingPathComponent(topic))
        request.httpMethod = "POST"
        request.httpBody = Data(text.utf8)
        request.timeoutInterval = 20
        try Self.check(try await session.data(for: request).1)
    }
}

// MARK: - Control

/// The part that really sets the location.
@MainActor
protocol RemoteLocationHolder: AnyObject {
    /// Keep the iPhone at this spot, trying again and again. Reports the outcome of every try (0 = worked).
    func hold(latitude: Double, longitude: Double, onTry: @escaping @MainActor (Int32) -> Void)
    func release() async
    /// Stay awake in the background while waiting for commands.
    func stayAwake(_ on: Bool)
}

@MainActor
final class RemoteControl: ObservableObject {
    enum Link: Equatable { case off, connecting, listening, retrying }

    struct Spot: Codable, Equatable {
        var lat: Double
        var lon: Double
    }

    enum Holding: Equatable {
        case real
        case trying(Spot, code: Int32?)
        case holding(Spot)
        case manual(Spot?)
    }

    private enum Key {
        static let code = "remoteControlCode"
        static let isOn = "remoteControlOn"
        static let lastSeq = "remoteControlLastSeq"
        static let target = "remoteControlTarget"
    }

    @Published private(set) var link = Link.off
    @Published private(set) var holding = Holding.real
    @Published private(set) var lastCommand: Date?

    private let relay: RemoteRelay
    private let store: UserDefaults
    private let holder: RemoteLocationHolder
    /// Reports nobody asked for are spaced out: the relay allows 250 messages a day.
    private let quietGap: TimeInterval
    private let firstRetry: TimeInterval

    private var channel: RemoteChannel?
    private var listener: Task<Void, Never>?
    private var lastSeq: Int64 = 0
    private var lastID: String?
    private var lastSign = Date.distantPast
    private var target: Spot?
    private var owesAnswer = false
    private var reportedKind: String?
    private var lastReportSeq: Int64 = 0
    private var lastReportAt = Date.distantPast

    init(holder: RemoteLocationHolder, store: UserDefaults = .standard,
         server: URL = URL(string: "https://ntfy.sh")!, quietGap: TimeInterval = 300, firstRetry: TimeInterval = 2) {
        self.holder = holder
        self.store = store
        self.quietGap = quietGap
        self.firstRetry = firstRetry
        relay = RemoteRelay(server: server)
    }

    var isOn: Bool { listener != nil }
    var savedCode: String { store.string(forKey: Key.code) ?? "" }

    // MARK: Turning it on and off

    /// Returns false when the code isn't valid.
    @discardableResult
    func turnOn(code text: String) -> Bool {
        guard let new = RemoteChannel(code: text) else { return false }
        if new.code != savedCode {
            store.set(new.code, forKey: Key.code)
            store.set(0, forKey: Key.lastSeq)
        }
        store.set(true, forKey: Key.isOn)
        listener?.cancel()
        listener = nil
        resume()
        return true
    }

    /// Stops listening. A location that's being held stays until someone stops it.
    func turnOff() {
        store.set(false, forKey: Key.isOn)
        store.removeObject(forKey: Key.target)  // or an old location could come back when this is turned on again
        guard listener != nil else { return }
        listener?.cancel()
        listener = nil
        channel = nil
        link = .off
        holder.stayAwake(false)
    }

    /// Picks up where it left off: after the app starts, and when it comes back to the front.
    func resume() {
        guard store.bool(forKey: Key.isOn), let channel = RemoteChannel(code: savedCode) else { return }
        if listener != nil {
            // Coming back to the front. Start over if the link has gone quiet or is waiting to retry.
            guard link == .retrying || Date().timeIntervalSince(lastSign) > 60 else { return }
            listener?.cancel()
        } else {
            holder.stayAwake(true)
            lastSeq = (store.object(forKey: Key.lastSeq) as? NSNumber)?.int64Value ?? 0
            lastID = nil
            if let target {
                setTarget(target)
            } else if let data = store.data(forKey: Key.target), let spot = try? JSONDecoder().decode(Spot.self, from: data) {
                hold(spot)
            }
        }
        self.channel = channel
        lastSign = Date()
        link = .connecting
        listener = Task { [weak self] in await self?.listen(on: channel) }
    }

    // MARK: Listening

    private func listen(on channel: RemoteChannel) async {
        let topic = channel.topic(.toPhone)
        var wait = firstRetry
        while !Task.isCancelled {
            let started = Date()
            let asked = Int(started.timeIntervalSince1970) - 5
            // The relay needs a moment to store a message, so one sent just before the link opened shows
            // up in neither place. Look again soon, and now and then after that.
            let catchUp = Task { [weak self] in
                var pause: UInt64 = 4
                while (try? await Task.sleep(nanoseconds: pause * 1_000_000_000)) != nil {
                    guard let self else { return }
                    let since = self.lastID ?? String(asked)
                    if let missed = try? await self.relay.waiting(on: topic, since: since), !Task.isCancelled {
                        await self.handle(missed, on: channel)
                    }
                    pause = 600
                }
            }
            defer { catchUp.cancel() }
            do {
                // First everything that was missed, all at once, so only the newest location is used.
                await handle(try await relay.waiting(on: topic, since: lastID ?? "12h"), on: channel)
                guard !Task.isCancelled else { return }
                try await relay.listen(on: topic, since: lastID ?? String(asked), opened: { [weak self] in
                    guard let self, !Task.isCancelled else { return }
                    self.lastSign = Date()
                    self.link = .listening
                }, { [weak self] message in
                    guard let self, !Task.isCancelled else { return }
                    self.lastSign = Date()
                    await self.handle([message], on: channel)
                })
            } catch RemoteRelay.Problem.refused(429) {
                wait = max(wait, 60)
            } catch {}
            guard !Task.isCancelled else { return }
            link = .retrying
            if Date().timeIntervalSince(started) > 60 { wait = firstRetry }
            try? await Task.sleep(nanoseconds: UInt64(wait * 1_000_000_000))
            wait = min(wait * 2, 60)
        }
    }

    private func handle(_ messages: [RemoteRelay.Message], on channel: RemoteChannel) async {
        var newest: RemoteCommand?
        var asked = false
        for message in messages where message.event == "message" {
            lastID = message.id
            guard let text = message.message,
                  let command = channel.open(RemoteCommand.self, text, .toPhone),
                  command.v == 1, command.seq > lastSeq else { continue }
            lastSeq = command.seq
            asked = true
            if command.action != .ping { newest = command }
        }
        guard asked else { return }
        store.set(NSNumber(value: lastSeq), forKey: Key.lastSeq)
        lastCommand = Date()

        switch newest?.action {
        case .set:
            guard let lat = newest?.lat, let lon = newest?.lon,
                  (-90...90).contains(lat), (-180...180).contains(lon) else { return }
            owesAnswer = true  // answered after the first try, when the outcome is known
            hold(Spot(lat: lat, lon: lon))
        case .stop:
            setTarget(nil)
            await holder.release()
            holding = .real
            report()
        default:
            report()
        }
    }

    // MARK: Holding

    private func setTarget(_ spot: Spot?) {
        target = spot
        store.set(spot.flatMap { try? JSONEncoder().encode($0) }, forKey: Key.target)
    }

    private func hold(_ spot: Spot) {
        setTarget(spot)
        holding = .trying(spot, code: nil)
        holder.hold(latitude: spot.lat, longitude: spot.lon) { [weak self] code in
            guard let self, self.target == spot else { return }  // a newer command took over
            let now: Holding = code == 0 ? .holding(spot) : .trying(spot, code: code)
            if self.holding != now { self.holding = now }
            if self.owesAnswer || (self.kind != self.reportedKind && Date().timeIntervalSince(self.lastReportAt) > self.quietGap) {
                self.report()
            }
        }
    }

    /// The person changed or stopped the location on the iPhone itself. That wins over the computer.
    func changedByHand(to spot: Spot?) {
        guard let target, spot != target else { return }
        setTarget(nil)
        holding = spot == nil ? .real : .manual(spot)
        report()
    }

    // MARK: Reporting

    private var kind: String {
        switch holding {
        case .real: return "real"
        case .trying: return "trying"
        case .holding: return "holding"
        case .manual: return "manual"
        }
    }

    private func report() {
        guard let channel, isOn else { return }
        owesAnswer = false
        lastReportSeq = max(lastReportSeq + 1, Int64(Date().timeIntervalSince1970 * 1000))
        var report = RemoteReport(seq: lastReportSeq, ack: lastSeq, state: kind)
        switch holding {
        case .real: break
        case .trying(let spot, let code): (report.lat, report.lon, report.code) = (spot.lat, spot.lon, code)
        case .holding(let spot): (report.lat, report.lon) = (spot.lat, spot.lon)
        case .manual(let spot): (report.lat, report.lon) = (spot?.lat, spot?.lon)
        }
        reportedKind = kind
        lastReportAt = Date()
        guard let text = try? channel.seal(report, .fromPhone) else { return }
        let relay = relay, seq = report.seq
        Task { [weak self] in
            for delay in [0, 3, 10, 30] as [UInt64] {
                try? await Task.sleep(nanoseconds: delay * 1_000_000_000)
                guard self?.lastReportSeq == seq else { return }  // a newer report is on its way
                if (try? await relay.send(text, to: channel.topic(.fromPhone))) != nil { return }
            }
        }
    }
}
