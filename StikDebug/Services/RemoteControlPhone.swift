//
//  RemoteControlPhone.swift
//  StikDebug
//
//  Connects RemoteControl to StikDebug's own location simulation.
//

import Combine
import CoreLocation
import Foundation

extension RemoteControl {
    static let shared: RemoteControl = {
        let phone = StikDebugLocationHolder()
        let control = RemoteControl(holder: phone)
        phone.watchForChangesByHand(control)
        return control
    }()
}

@MainActor
final class StikDebugLocationHolder: RemoteLocationHolder {
    /// One try at a time: a try can take longer than the 4 seconds between them.
    @MainActor
    private final class Turn {
        var isRunning = false
        var startedAt = Date.distantPast
    }

    /// Reported when a try gets no answer at all, so an old success isn't shown as if it still held.
    static let noAnswer: Int32 = 98
    private let patience: TimeInterval

    init(patience: TimeInterval = 15) {
        self.patience = patience
    }

    private var watchers: Set<AnyCancellable> = []

    func hold(latitude: Double, longitude: Double, onTry: @escaping @MainActor (Int32) -> Void) {
        let turn = Turn()
        let patience = patience
        let attempt = {
            guard !turn.isRunning else {
                if Date().timeIntervalSince(turn.startedAt) > patience { onTry(Self.noAnswer) }
                return
            }
            turn.isRunning = true
            turn.startedAt = Date()
            LocationSimulationCommandQueue.shared.async {
                let code = simulate_location(DeviceConnectionContext.targetIPAddress, latitude, longitude,
                                             PairingFileStore.prepareURL().path)
                DispatchQueue.main.async {
                    turn.isRunning = false
                    onTry(code)
                }
            }
        }
        // Keeps trying even if the first try fails, for example while the VPN reconnects.
        LocationSimulationSession.shared.clearRoute()
        LocationSimulationSession.shared.startResending(
            at: CLLocationCoordinate2D(latitude: latitude, longitude: longitude), attempt)
        attempt()
    }

    func release() async {
        LocationSimulationSession.shared.stop()
        await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in
            LocationSimulationCommandQueue.shared.async {
                // Fails when there's no link. Then iOS has already gone back to the real location.
                _ = clear_simulated_location()
                done.resume()
            }
        }
    }

    func stayAwake(_ on: Bool) {
        // Only the method chosen under Background Keep-Alive really runs.
        if on {
            BackgroundAudioManager.shared.requestStart()
            BackgroundLocationManager.shared.requestStart()
        } else {
            BackgroundAudioManager.shared.requestStop()
            BackgroundLocationManager.shared.requestStop()
        }
    }

    func watchForChangesByHand(_ control: RemoteControl) {
        let session = LocationSimulationSession.shared
        session.$coordinate.combineLatest(session.$isActive)
            .dropFirst()
            // After the change is complete: stopping sets the two values one after the other.
            .receive(on: DispatchQueue.main)
            .sink { [weak control] _ in
                MainActor.assumeIsolated {
                    let now = session.isActive ? session.coordinate : nil
                    control?.changedByHand(to: now.map { .init(lat: $0.latitude, lon: $0.longitude) })
                }
            }
            .store(in: &watchers)
    }
}

/// Answers one question for Shortcuts: should a location be held that the iPhone doesn't accept right now?
@MainActor
enum LocationLinkCheck {
    private final class OneAnswer: @unchecked Sendable {
        private let lock = NSLock()
        private var waiting: CheckedContinuation<Bool, Never>?

        init(_ waiting: CheckedContinuation<Bool, Never>) {
            self.waiting = waiting
        }

        func give(_ answer: Bool) {
            lock.lock()
            let waiting = waiting
            self.waiting = nil
            lock.unlock()
            waiting?.resume(returning: answer)
        }
    }

    static func needsReconnecting(_ control: RemoteControl, timeout: TimeInterval = 8) async -> Bool {
        // The Shortcut may have just started StikDebug in the background. This picks up the last location.
        control.resume()
        let session = LocationSimulationSession.shared
        guard session.isActive, let spot = session.coordinate else { return false }
        return await withCheckedContinuation { waiting in
            let answer = OneAnswer(waiting)
            LocationSimulationCommandQueue.shared.async {
                let code = simulate_location(DeviceConnectionContext.targetIPAddress, spot.latitude, spot.longitude,
                                             PairingFileStore.prepareURL().path)
                answer.give(code != 0)
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + timeout) { answer.give(true) }
        }
    }
}
