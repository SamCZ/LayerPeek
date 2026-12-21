import PrinterKit
import SwiftUI

/// The overview: every printer with its camera and state.
struct DashboardView: View {
    @Environment(AppModel.self) private var model
    @Environment(\.scenePhase) private var scenePhase
    @State private var adding = false
    @State private var path: [UUID] = []

    #if DEBUG
    /// For screenshots and checks without tapping: the launch arguments
    /// `-LayerPeek.debugScreen detail|fullscreen|editor|add` (and `-LayerPeek.debugPrinter 1` for the
    /// second printer) open that screen straight away. Debug builds only.
    @State private var debugScreen = UserDefaults.standard.string(forKey: "LayerPeek.debugScreen")
    #endif

    var body: some View {
        NavigationStack(path: $path) {
            ScrollView {
                if model.printers.isEmpty {
                    ContentUnavailableView {
                        Label("No printers", systemImage: "printer")
                    } description: {
                        Text("Add a printer by its address on your network.")
                    } actions: {
                        Button("Add printer") { adding = true }
                            .buttonStyle(.borderedProminent)
                    }
                    .padding(.top, 80)
                } else {
                    // (Cards side by side, as in a Mac window, line up at the top whatever their heights.)
                    LazyVGrid(columns: [GridItem(.adaptive(minimum: 320), spacing: 16, alignment: .top)], spacing: 16) {
                        ForEach(model.printers) { printer in
                            NavigationLink(value: printer.id) {
                                PrinterCard(printer: printer)
                            }
                            .buttonStyle(.plain)
                        }
                    }
                    .padding(16)
                }
            }
            .background(Color(.systemGroupedBackground))
            .navigationTitle("Printers")
            .navigationDestination(for: UUID.self) { id in
                if let printer = model.printer(id) {
                    #if DEBUG
                    PrinterDetailView(printer: printer, opening: debugScreen)
                    #else
                    PrinterDetailView(printer: printer)
                    #endif
                } else {
                    ContentUnavailableView("This printer was removed", systemImage: "printer")
                }
            }
            .toolbar {
                ToolbarItem(placement: .primaryAction) {
                    Button {
                        adding = true
                    } label: {
                        Label("Add printer", systemImage: "plus")
                    }
                }
            }
            .sheet(isPresented: $adding) {
                PrinterEditorView(printer: nil)
            }
        }
        .onChange(of: model.requestedPrinter) { _, id in
            open(id, phase: scenePhase)
        }
        // (A window that was not on screen when the notification was tapped takes it up once it is.)
        .onChange(of: scenePhase) { _, phase in
            open(model.requestedPrinter, phase: phase)
        }
        .onAppear {
            model.resume()
            open(model.requestedPrinter, phase: scenePhase)
            #if DEBUG
            if debugScreen == "add" {
                adding = true
            } else if debugScreen != nil, path.isEmpty {
                let index = UserDefaults.standard.integer(forKey: "LayerPeek.debugPrinter")
                if model.printers.indices.contains(index) {
                    path = [model.printers[index].id]
                }
            }
            #endif
        }
    }

    /// Shows the printer a tapped notification was about. Not while this window is off the screen: on a
    /// Mac the overview of a closed window may still be listening, and would take the request with it,
    /// away from the window that is opened for it.
    private func open(_ id: UUID?, phase: ScenePhase) {
        guard let id, phase != .background else { return }
        model.requestedPrinter = nil
        if model.printer(id) != nil, path != [id] {
            path = [id]
        }
    }
}
