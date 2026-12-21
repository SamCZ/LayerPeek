import PrinterKit
import SwiftUI
import UIKit

/// The camera on the whole screen. Pinch to look closer, drag to move, double tap to go back; a tap shows
/// or hides the controls. The screen stays on while this is open.
struct CameraFullScreenView: View {
    let printer: PrinterViewModel

    @Environment(\.dismiss) private var dismiss
    @State private var showsControls = true
    @State private var zoom: CGFloat = 1
    @State private var settledZoom: CGFloat = 1
    @State private var offset = CGSize.zero
    @State private var settledOffset = CGSize.zero
    @State private var shared: SharedPicture?

    var body: some View {
        GeometryReader { geometry in
            ZStack {
                Color.black
                VideoDisplayView(stream: printer.camera)
                    .opacity(printer.cameraState.isLive ? 1 : 0)
                    .scaleEffect(zoom)
                    .offset(offset)
                if !printer.cameraState.isLive {
                    CameraStateLabel(state: printer.cameraState)
                        .padding(40)
                }
            }
            .contentShape(Rectangle())
            .gesture(
                MagnifyGesture()
                    .onChanged { value in
                        zoom = min(max(settledZoom * value.magnification, 1), 6)
                        offset = limited(settledOffset, in: geometry.size)
                    }
                    .onEnded { _ in
                        settledZoom = zoom
                        offset = limited(offset, in: geometry.size)
                        settledOffset = offset
                    }
            )
            .simultaneousGesture(
                DragGesture()
                    .onChanged { value in
                        guard zoom > 1 else { return }
                        offset = limited(CGSize(width: settledOffset.width + value.translation.width,
                                                height: settledOffset.height + value.translation.height), in: geometry.size)
                    }
                    .onEnded { _ in
                        settledOffset = offset
                    }
            )
            .onTapGesture(count: 2) {
                withAnimation(.easeOut(duration: 0.2)) {
                    zoom = 1
                    settledZoom = 1
                    offset = .zero
                    settledOffset = .zero
                }
            }
            .onTapGesture {
                withAnimation(.easeInOut(duration: 0.2)) {
                    showsControls.toggle()
                }
            }
        }
        .ignoresSafeArea()
        .overlay(alignment: .top) {
            if showsControls {
                controls
                    .transition(.opacity)
            }
        }
        .statusBarHidden(!showsControls)
        .persistentSystemOverlays(showsControls ? .automatic : .hidden)
        .sheet(item: $shared) { picture in
            ActivityView(items: [picture.image])
        }
        .onAppear {
            UIApplication.shared.isIdleTimerDisabled = true
        }
        .onDisappear {
            UIApplication.shared.isIdleTimerDisabled = false
        }
    }

    private var controls: some View {
        HStack(spacing: 12) {
            Button {
                dismiss()
            } label: {
                Image(systemName: "xmark")
                    .font(.body.weight(.semibold))
                    .frame(width: 40, height: 40)
                    .background(.ultraThinMaterial, in: Circle())
            }
            .accessibilityLabel("Close")

            VStack(alignment: .leading, spacing: 2) {
                Text(printer.config.name)
                    .font(.subheadline.weight(.semibold))
                Text(subtitle)
                    .font(.caption)
                    .opacity(0.8)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 6)
            .background(.ultraThinMaterial, in: Capsule())

            Spacer()

            Button {
                if let image = printer.snapshot() {
                    shared = SharedPicture(image: image)
                }
            } label: {
                Image(systemName: "square.and.arrow.up")
                    .font(.body.weight(.semibold))
                    .frame(width: 40, height: 40)
                    .background(.ultraThinMaterial, in: Circle())
            }
            .disabled(!printer.cameraState.isLive)
            .accessibilityLabel("Share this picture")
        }
        .foregroundStyle(.white)
        .padding(.horizontal, 16)
        .padding(.top, 8)
        .environment(\.colorScheme, .dark)
    }

    private var subtitle: String {
        let status = printer.status
        var parts = [status.headline]
        if let progress = status.progress, status.hasJob {
            parts.append(Format.percent(progress))
        }
        if let left = status.timeLeft, left > 0 {
            parts.append("\(Format.duration(left)) left")
        }
        return parts.joined(separator: " · ")
    }

    /// Keeps the enlarged picture from being dragged off the screen.
    private func limited(_ wanted: CGSize, in size: CGSize) -> CGSize {
        let reachX = max((zoom - 1) * size.width / 2, 0)
        let reachY = max((zoom - 1) * size.height / 2, 0)
        return CGSize(width: min(max(wanted.width, -reachX), reachX), height: min(max(wanted.height, -reachY), reachY))
    }
}

private struct SharedPicture: Identifiable {
    let id = UUID()
    let image: UIImage
}

/// The system's share sheet.
private struct ActivityView: UIViewControllerRepresentable {
    let items: [Any]

    func makeUIViewController(context: Context) -> UIActivityViewController {
        UIActivityViewController(activityItems: items, applicationActivities: nil)
    }

    func updateUIViewController(_ controller: UIActivityViewController, context: Context) {}
}
