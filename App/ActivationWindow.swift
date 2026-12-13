import AppKit
import SwiftUI
import SpyglassKit

/// Asks for a license key whenever Spyglass opens without one: at launch, and
/// when the app is opened again while it already runs in the menu bar. Once a
/// key works, the same window says how to use the app.
@MainActor
final class ActivationWindowController: NSWindowController, NSWindowDelegate {
    private static var shared: ActivationWindowController?
    private static var license: LicenseModel?

    static func start(license: LicenseModel) {
        self.license = license
        showIfUnlicensed()
    }

    static func showIfUnlicensed() {
        guard let license else { return }
        license.refresh()
        guard license.access == .unlicensed else { return }
        let controller = shared ?? {
            license.error = nil
            return ActivationWindowController(license: license)
        }()
        shared = controller
        controller.showWindow(nil)
    }

    private init(license: LicenseModel) {
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 440, height: 360),
                              styleMask: [.titled, .closable, .fullSizeContentView],
                              backing: .buffered, defer: false)
        super.init(window: window)
        window.titlebarAppearsTransparent = true
        window.titleVisibility = .hidden
        window.isMovableByWindowBackground = true
        window.delegate = self
        window.contentViewController = NSHostingController(
            rootView: ActivationView(license: license) { [weak window] in window?.close() })
        window.center()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func showWindow(_ sender: Any?) {
        super.showWindow(sender)
        window?.makeKeyAndOrderFront(nil)
        AppActivationPolicy.enter()
    }

    func windowWillClose(_ notification: Notification) {
        AppActivationPolicy.leave()
        Self.shared = nil
    }
}

private struct ActivationView: View {
    @ObservedObject var license: LicenseModel
    let close: () -> Void

    @State private var week = UsageStats.inApp().week()

    var body: some View {
        VStack(spacing: 18) {
            Image(nsImage: NSApp.applicationIconImage)
                .resizable()
                .frame(width: 88, height: 88)
            if license.access == .unlicensed {
                Text("Activate Spyglass").font(.title2).bold()
                LicenseKeyField(license: license)
                VStack(alignment: .leading, spacing: 8) {
                    BuyLinks(access: license.access, week: week)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            } else {
                Text("Spyglass is ready").font(.title2).bold()
                VStack(alignment: .leading, spacing: 12) {
                    step("cursorarrow.click", "Select a file in Finder and press Space.")
                    step("doc.richtext", "Markdown, code, notebooks, archives, apps, folders and more now preview properly.")
                    step("menubar.arrow.up.rectangle", "Spyglass lives in your menu bar. Open Settings from there to set up Google Drive.")
                }
                Button("Get Started", action: close)
                    .keyboardShortcut(.defaultAction)
                    .buttonStyle(.borderedProminent)
                    .controlSize(.large)
            }
        }
        .frame(maxWidth: 360)
        .padding(32)
        .frame(width: 440)
    }

    private func step(_ symbol: String, _ text: String) -> some View {
        Label {
            Text(text).fixedSize(horizontal: false, vertical: true)
        } icon: {
            Image(systemName: symbol).foregroundStyle(.tint)
        }
    }
}

/// The key field and its Activate button, shared by the popup and Settings.
struct LicenseKeyField: View {
    @ObservedObject var license: LicenseModel
    @State private var key = ""

    private var canActivate: Bool {
        !license.activating && !key.trimmingCharacters(in: .whitespaces).isEmpty
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                TextField("License key", text: $key, prompt: Text("Paste the key from your purchase email."))
                    .labelsHidden()
                    .textFieldStyle(.roundedBorder)
                    .onSubmit(activate)
                Button(license.activating ? "Checking…" : "Activate", action: activate)
                    .buttonStyle(.borderedProminent)
                    .tint(canActivate ? .accentColor : .gray)
                    .disabled(!canActivate)
            }
            if let error = license.error {
                Text(error).font(.callout).foregroundStyle(.red)
            }
        }
    }

    private func activate() {
        guard canActivate else { return }
        let entered = key
        Task {
            await license.activate(entered)
            if license.error == nil { key = "" }
        }
    }
}

/// Polar checkout for each plan, tagged with this week's usage (see
/// CheckoutLink for exactly what is shared).
struct BuyLinks: View {
    let access: LicenseStore.Access
    let week: UsageStats.Week

    var body: some View {
        Link(destination: CheckoutLink.url(plan: .pro, button: .pro, access: access, week: week)) {
            Label("Spyglass Pro: $9 once", systemImage: "cart")
        }
        Link(destination: CheckoutLink.url(plan: .drive, button: .drive, access: access, week: week)) {
            Label("Spyglass Drive: $4/month", systemImage: "icloud")
        }
    }
}
