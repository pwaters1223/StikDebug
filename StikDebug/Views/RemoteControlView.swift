//
//  RemoteControlView.swift
//  StikDebug
//

import SwiftUI

struct RemoteControlView: View {
    @ObservedObject private var control = RemoteControl.shared
    @State private var code = RemoteControl.shared.savedCode
    @State private var isShowingBadCode = false

    var body: some View {
        Form {
            Section {
                TextField("Code from your computer", text: $code)
                    .font(.body.monospaced())
                    .textInputAutocapitalization(.characters)
                    .autocorrectionDisabled()
                    .disabled(control.isOn)
                Toggle("Remote Control", isOn: Binding(
                    get: { control.isOn },
                    set: { wantsOn in
                        if !wantsOn {
                            control.turnOff()
                        } else if !control.turnOn(code: code) {
                            isShowingBadCode = true
                        }
                    }
                ))
            } footer: {
                Text("Copy the code from Location Changer on your computer. Anyone with this code can change this iPhone's location.")
            }

            if control.isOn {
                Section("Status") {
                    LabeledContent("Computer link", value: linkText)
                    LabeledContent("This iPhone shows", value: holdingText)
                    if let lastCommand = control.lastCommand {
                        LabeledContent("Last message") {
                            Text(lastCommand, format: .dateTime.month().day().hour().minute())
                        }
                    }
                }

                if case .trying(_, .some) = control.holding {
                    Section {
                    } footer: {
                        Text("Check that the VPN is on. On cellular, turn cellular data off for 20 seconds, then on again. iOS lets StikDebug connect only while it's off.")
                    }
                }

                Section {
                } footer: {
                    Text("The iPhone keeps the location by itself, even when the computer is off. Leave StikDebug open in the background and the VPN on. If you close StikDebug or restart the iPhone, the real location comes back until you open StikDebug again.")
                }
            }
        }
        .navigationTitle("Remote Control")
        .navigationBarTitleDisplayMode(.inline)
        .alert("That code isn't right", isPresented: $isShowingBadCode) {
            Button("OK", role: .cancel) { }
        } message: {
            Text("It has 20 letters and digits. Copy it again from Location Changer.")
        }
    }

    private var linkText: String {
        switch control.link {
        case .off: return "Off"
        case .connecting: return "Connecting…"
        case .listening: return "Ready"
        case .retrying: return "No internet, retrying…"
        }
    }

    private var holdingText: String {
        func text(_ spot: RemoteControl.Spot) -> String { String(format: "%.5f, %.5f", spot.lat, spot.lon) }
        switch control.holding {
        case .real: return "Real location"
        case .holding(let spot): return text(spot)
        case .trying(_, nil): return "Setting…"
        case .trying(_, let code?): return "Couldn't set it (error \(code)), retrying…"
        case .manual(let spot): return spot.map(text) ?? "Changed here"
        }
    }
}
