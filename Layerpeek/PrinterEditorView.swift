import PrinterKit
import SwiftUI

/// Adds a printer (`printer` nil) or changes one.
struct PrinterEditorView: View {
    let printer: PrinterViewModel?

    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    @State private var draft: PrinterConfig
    @State private var confirmsRemoval = false

    init(printer: PrinterViewModel?) {
        self.printer = printer
        _draft = State(initialValue: printer?.config ?? PrinterConfig(name: "", host: "", kind: .sdcp))
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    TextField("Name", text: $draft.name)
                    Picker("Type", selection: $draft.kind) {
                        ForEach(PrinterKind.allCases) { kind in
                            Text(kind.title).tag(kind)
                        }
                    }
                    TextField("Address, like 192.168.1.50", text: $draft.host)
                        .keyboardType(.numbersAndPunctuation)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                } header: {
                    Text("Printer")
                } footer: {
                    Text("\(draft.kind.title): \(draft.kind.detail). The address is the one the printer shows in its network settings.")
                }

                Section {
                    Toggle("Show the camera", isOn: $draft.cameraEnabled)
                    if draft.cameraEnabled {
                        TextField(defaultCameraAddress, text: $draft.cameraURL)
                            .keyboardType(.URL)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                    }
                } header: {
                    Text("Camera")
                } footer: {
                    if draft.cameraEnabled {
                        Text("Leave the address empty to use the printer's own camera. Fill it in only for another camera (rtsp://…, H.264).")
                    }
                }

                if printer != nil {
                    Section {
                        Button("Remove this printer", role: .destructive) {
                            confirmsRemoval = true
                        }
                    }
                }
            }
            .navigationTitle(printer == nil ? "Add printer" : "Edit printer")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button(printer == nil ? "Add" : "Save") { save() }
                        .disabled(!isComplete)
                }
            }
            .confirmationDialog("Remove \(draft.name)?", isPresented: $confirmsRemoval, titleVisibility: .visible) {
                Button("Remove", role: .destructive) {
                    if let printer {
                        model.remove(printer.id)
                    }
                    dismiss()
                }
            } message: {
                Text("Only this app forgets the printer. Nothing changes on the printer itself.")
            }
        }
    }

    private var defaultCameraAddress: String {
        draft.kind.defaultCameraURL(host: draft.host.isEmpty ? "printer" : draft.host)?.absoluteString ?? "rtsp://"
    }

    private var isComplete: Bool {
        let host = draft.host.trimmingCharacters(in: .whitespaces)
        let camera = draft.cameraURL.trimmingCharacters(in: .whitespaces)
        return !host.isEmpty && !host.contains(" ") && (camera.isEmpty || camera.lowercased().hasPrefix("rtsp://"))
    }

    private func save() {
        draft.host = draft.host.trimmingCharacters(in: .whitespaces)
        draft.cameraURL = draft.cameraURL.trimmingCharacters(in: .whitespaces)
        draft.name = draft.name.trimmingCharacters(in: .whitespaces)
        if draft.name.isEmpty {
            draft.name = draft.kind == .elegooHTTP ? "ELEGOO printer" : "Printer"
        }
        if printer == nil {
            model.add(draft)
        } else {
            model.update(draft)
        }
        dismiss()
    }
}
