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
    }

    private var watchers: Set<AnyCancellable> = []

    func hold(latitude: Double, longitude: Double, onTry: @escaping @MainActor (Int32) -> Void) {
        let turn = Turn()
        let attempt = {
            guard !turn.isRunning else { return }
            turn.isRunning = true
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
