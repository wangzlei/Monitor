import SwiftUI

struct SettingsView: View {
    @ObservedObject var camera: CameraModel
    @ObservedObject var server: RemoteServer
    @AppStorage(AppRole.storageKey) private var role = AppRole.camera
    @State private var confirmReset = false
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            Form {

                remoteSection

                if camera.capabilities.resolutions.isEmpty {
                    Text("Settings are available once the camera has started.")
                        .foregroundStyle(.secondary)
                } else {
                    Section("Resolution") {
                        Picker("Resolution", selection: $camera.settings.resolution) {
                            ForEach(camera.capabilities.resolutions) { r in
                                Text(r.label).tag(r)
                            }
                        }
                        .pickerStyle(.segmented)
                        .labelsHidden()
                    }

                    if (camera.capabilities.frameRates[camera.settings.resolution] ?? []).count > 1 {
                    Section {
                        Picker("Frame Rate", selection: $camera.settings.frameRate) {
                            ForEach(camera.capabilities.frameRates[camera.settings.resolution] ?? [], id: \.self) { fps in
                                Text("\(fps)").tag(fps)
                            }
                        }
                        .pickerStyle(.segmented)
                        .labelsHidden()
                    } header: {
                        Text("Frame Rate (fps)")
                    } footer: {
                        Text("Higher frame rates give smoother motion and larger files.")
                    }
                    }

                    if camera.capabilities.codecs.count > 1 {
                        Section {
                            Picker("Codec", selection: $camera.settings.codec) {
                                ForEach(camera.capabilities.codecs) { c in
                                    Text(c.label).tag(c)
                                }
                            }
                            .pickerStyle(.segmented)
                            .labelsHidden()
                        } header: {
                            Text("Codec")
                        } footer: {
                            Text("H.264 is the most compatible. HEVC files are about half the size at the same quality, but some older devices or Windows PCs may not play them.")
                        }
                    }

                    if CameraModel.isDualCameraSupported {
                        Section {
                            Toggle("Record Front and Back Together", isOn: $camera.settings.dualCamera)
                        } footer: {
                            Text("The back and front cameras are each saved to their own file (names end with \"Back\" / \"Front\"). Limited to 1080p, no lens switching or interval photos, and about twice the battery use and heat.")
                        }
                    }

                    if !camera.isDualMode {
                    Section {
                        Picker("Interval Photos", selection: $camera.settings.photoInterval) {
                            ForEach(VideoSettings.photoIntervals, id: \.self) { sec in
                                Text(sec == 0 ? "Off" : "\(sec) s").tag(sec)
                            }
                        }
                        .pickerStyle(.segmented)
                        .labelsHidden()
                    } header: {
                        Text("Photos While Recording")
                    } footer: {
                        Text("Takes a high-resolution photo at the chosen interval without interrupting the recording. Photos are saved in the Photos subfolder of the videos folder.")
                    }
                    }

                    Section {
                        Text("Current: \(camera.settings.summary)")
                            .foregroundStyle(.secondary)
                    } footer: {
                        Text("Only options supported by the current camera are shown; unsupported combinations are adjusted automatically when switching cameras. Recording uses a high bitrate, starts a new file every 5 minutes, deletes the oldest videos and photos when free space drops below 2 GB (loop recording), and temporarily drops 4K to 1080p when the phone overheats.")
                    }
                }
            }
            .formStyle(.grouped)
            .navigationTitle("Recording Settings")
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }
                }
            }
        }
    }
}

extension SettingsView {
    @ViewBuilder
    var remoteSection: some View {
        Section {
            TextField("Camera Name", text: $server.cameraName)
            LabeledContent("Connected Controllers", value: "\(server.connectedCount)")
            if let code = server.pairingCode {
                VStack(spacing: 8) {
                    Text("Enter this code on the controller").font(.caption).foregroundStyle(.secondary)
                    Text(code)
                        .font(.system(size: 40, weight: .bold, design: .monospaced))
                        .tracking(6)
                    Text("Valid for 2 minutes; closes automatically after pairing").font(.caption2).foregroundStyle(.secondary)
                    Button("Cancel Pairing", role: .cancel) { server.cancelPairing() }
                }
                .frame(maxWidth: .infinity)
            } else {
                Button("Pair New Controller") { server.startPairing() }
            }
            if server.pairingSucceeded {
                Label("Paired", systemImage: "checkmark.circle.fill").foregroundStyle(.green)
            }
            if let error = server.lastError {
                Text(error).font(.caption).foregroundStyle(.orange)
            }
            Button("Remove All Pairings", role: .destructive) { confirmReset = true }
                .confirmationDialog("Remove all pairings?", isPresented: $confirmReset) {
                    Button("Remove All Pairings", role: .destructive) { server.resetPairings() }
                } message: {
                    Text("All paired controllers will be disconnected and must pair again to connect.")
                }
        } header: {
            Text("Remote Control")
        } footer: {
            Text("Works only on the same Wi-Fi or over a direct nearby connection, never over the internet. Only devices that entered the pairing code can connect, and all traffic is encrypted.")
        }

        RolePicker(role: $role)
    }
}
