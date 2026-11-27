import AppKit
import CoreImage.CIFilterBuiltins
import HTTPDebuggerCore
import SwiftUI

/// A plain-text editor that never "smart-quotes" JSON (SwiftUI's TextEditor can).
struct CodeTextView: NSViewRepresentable {
    @Binding var text: String
    var isEditable = true
    var fontSize: CGFloat = 12

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeNSView(context: Context) -> NSScrollView {
        let scrollView = NSTextView.scrollableTextView()
        scrollView.borderType = .noBorder
        scrollView.hasVerticalScroller = true
        scrollView.drawsBackground = false
        guard let textView = scrollView.documentView as? NSTextView else { return scrollView }
        textView.isRichText = false
        textView.importsGraphics = false
        textView.allowsUndo = true
        textView.isAutomaticQuoteSubstitutionEnabled = false
        textView.isAutomaticDashSubstitutionEnabled = false
        textView.isAutomaticTextReplacementEnabled = false
        textView.isAutomaticSpellingCorrectionEnabled = false
        textView.isContinuousSpellCheckingEnabled = false
        textView.isGrammarCheckingEnabled = false
        textView.isAutomaticLinkDetectionEnabled = false
        textView.smartInsertDeleteEnabled = false
        textView.font = .monospacedSystemFont(ofSize: fontSize, weight: .regular)
        textView.textColor = .labelColor
        textView.drawsBackground = false
        textView.textContainerInset = NSSize(width: 6, height: 8)
        textView.isEditable = isEditable
        textView.isSelectable = true
        textView.string = text
        textView.delegate = context.coordinator
        return scrollView
    }

    func updateNSView(_ scrollView: NSScrollView, context: Context) {
        context.coordinator.parent = self
        guard let textView = scrollView.documentView as? NSTextView else { return }
        if textView.string != text {
            textView.string = text
        }
        textView.isEditable = isEditable
    }

    final class Coordinator: NSObject, NSTextViewDelegate {
        var parent: CodeTextView

        init(_ parent: CodeTextView) {
            self.parent = parent
        }

        func textDidChange(_ notification: Notification) {
            guard let textView = notification.object as? NSTextView else { return }
            parent.text = textView.string
        }
    }
}

/// A rounded box around a code view.
struct CodeBox: View {
    @Binding var text: String
    var isEditable = true

    var body: some View {
        CodeTextView(text: $text, isEditable: isEditable)
            .background(Color(nsColor: .textBackgroundColor))
            .clipShape(RoundedRectangle(cornerRadius: 8))
            .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(Color(nsColor: .separatorColor)))
    }
}

struct QRCodeView: View {
    let text: String
    var size: CGFloat = 150

    var body: some View {
        if let image = Self.makeImage(text) {
            Image(nsImage: image)
                .interpolation(.none)
                .resizable()
                .frame(width: size, height: size)
                .padding(10)
                .background(Color.white)
                .clipShape(RoundedRectangle(cornerRadius: 10))
                .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(Color(nsColor: .separatorColor)))
        }
    }

    static func makeImage(_ text: String) -> NSImage? {
        let filter = CIFilter.qrCodeGenerator()
        filter.message = Data(text.utf8)
        filter.correctionLevel = "M"
        guard let output = filter.outputImage else { return nil }
        let scaled = output.transformed(by: CGAffineTransform(scaleX: 10, y: 10))
        let rep = NSCIImageRep(ciImage: scaled)
        let image = NSImage(size: rep.size)
        image.addRepresentation(rep)
        return image
    }
}

/// Text you can read and copy with one click.
struct CopyField: View {
    let text: String
    var monospaced = true
    @State private var copied = false

    var body: some View {
        HStack(spacing: 8) {
            Text(text)
                .font(monospaced ? .system(.body, design: .monospaced) : .body)
                .textSelection(.enabled)
                .lineLimit(1)
                .truncationMode(.middle)
                .padding(.horizontal, 10)
                .padding(.vertical, 6)
                .background(Color(nsColor: .quaternaryLabelColor).opacity(0.5))
                .clipShape(RoundedRectangle(cornerRadius: 6))
            Button(copied ? "Copied" : "Copy") {
                Clipboard.copy(text)
                copied = true
                Task {
                    try? await Task.sleep(nanoseconds: 1_500_000_000)
                    copied = false
                }
            }
        }
    }
}

enum Clipboard {
    static func copy(_ text: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
    }
}

/// One line of a setup checklist that updates itself.
struct ChecklistRow<Accessory: View>: View {
    enum Status { case done, working, waiting, todo, failed }

    let status: Status
    let title: String
    var detail: String?
    @ViewBuilder var accessory: () -> Accessory

    var body: some View {
        HStack(alignment: .top, spacing: 12) {
            icon.frame(width: 20, height: 20)
            VStack(alignment: .leading, spacing: 3) {
                Text(title).fontWeight(.medium)
                if let detail {
                    Text(detail).font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                }
            }
            Spacer(minLength: 12)
            accessory()
        }
        .padding(.vertical, 8)
    }

    @ViewBuilder private var icon: some View {
        switch status {
        case .done: Image(systemName: "checkmark.circle.fill").foregroundStyle(.green).font(.title3)
        case .working: ProgressView().controlSize(.small)
        case .waiting: Image(systemName: "clock").foregroundStyle(.orange).font(.title3)
        case .todo: Image(systemName: "circle").foregroundStyle(.tertiary).font(.title3)
        case .failed: Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.red).font(.title3)
        }
    }
}

extension ChecklistRow where Accessory == EmptyView {
    init(status: Status, title: String, detail: String? = nil) {
        self.status = status
        self.title = title
        self.detail = detail
        self.accessory = { EmptyView() }
    }
}

/// A titled card used on the setup pages.
struct Card<Content: View>: View {
    var title: String?
    @ViewBuilder var content: () -> Content

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            if let title {
                Text(title).font(.headline)
            }
            content()
        }
        .padding(18)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color(nsColor: .controlBackgroundColor))
        .clipShape(RoundedRectangle(cornerRadius: 12))
        .overlay(RoundedRectangle(cornerRadius: 12).strokeBorder(Color(nsColor: .separatorColor).opacity(0.6)))
    }
}

/// Shared layout for setup pages.
struct SetupPage<Content: View>: View {
    let icon: String
    let title: String
    let subtitle: String
    @ViewBuilder var content: () -> Content

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                HStack(spacing: 14) {
                    Image(systemName: icon)
                        .font(.system(size: 28))
                        .foregroundStyle(Color.accentColor)
                        .frame(width: 44, height: 44)
                        .background(Color.accentColor.opacity(0.12))
                        .clipShape(RoundedRectangle(cornerRadius: 10))
                    VStack(alignment: .leading, spacing: 2) {
                        Text(title).font(.title2).fontWeight(.semibold)
                        Text(subtitle).foregroundStyle(.secondary)
                    }
                }
                content()
            }
            .padding(28)
            .frame(maxWidth: 820, alignment: .leading)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }
}

/// A banner across the top of the traffic list.
struct Banner<Actions: View>: View {
    let icon: String
    let tint: Color
    let message: String
    @ViewBuilder var actions: () -> Actions

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: icon).foregroundStyle(tint)
            Text(message).lineLimit(2)
            Spacer()
            actions()
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 8)
        .background(tint.opacity(0.12))
    }
}

/// The debug network config for Android apps, with copy buttons.
struct AndroidConfigCard: View {
    var port: Int = ProxyServer.defaultPort

    var body: some View {
        Card(title: "Make your app trust the certificate") {
            Text("Android apps only trust installed certificates when they opt in. Add this file to your app. It applies to debug builds only, so it's safe to commit.")
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            SnippetView(text: Snippets.networkSecurityConfig)
            Text("Then point to it from your manifest:").foregroundStyle(.secondary)
            SnippetView(text: Snippets.manifestAttribute)
            DisclosureGroup("Using Flutter?") {
                Text("Flutter ignores the phone's proxy setting, so add this to your debug build:")
                    .foregroundStyle(.secondary)
                    .padding(.top, 4)
                SnippetView(text: Snippets.flutter(port: port))
            }
            .padding(.top, 4)
        }
    }
}

struct SnippetView: View {
    let text: String
    @State private var copied = false

    var body: some View {
        ZStack(alignment: .topTrailing) {
            Text(text)
                .font(.system(size: 12, design: .monospaced))
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(12)
                .background(Color(nsColor: .textBackgroundColor))
                .clipShape(RoundedRectangle(cornerRadius: 8))
                .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(Color(nsColor: .separatorColor)))
            Button(copied ? "Copied" : "Copy") {
                Clipboard.copy(text)
                copied = true
                Task {
                    try? await Task.sleep(nanoseconds: 1_500_000_000)
                    copied = false
                }
            }
            .controlSize(.small)
            .padding(8)
        }
    }
}

/// Two panes side by side with a divider you can drag. The leading width is remembered.
struct ResizableSplit<Leading: View, Trailing: View>: View {
    @AppStorage private var leadingWidth: Double
    let minLeading: CGFloat
    let minTrailing: CGFloat
    @ViewBuilder var leading: () -> Leading
    @ViewBuilder var trailing: () -> Trailing
    @State private var dragStartWidth: Double?
    @State private var hovering = false

    init(storageKey: String, defaultLeading: Double, minLeading: CGFloat, minTrailing: CGFloat,
         @ViewBuilder leading: @escaping () -> Leading, @ViewBuilder trailing: @escaping () -> Trailing) {
        _leadingWidth = AppStorage(wrappedValue: defaultLeading, storageKey)
        self.minLeading = minLeading
        self.minTrailing = minTrailing
        self.leading = leading
        self.trailing = trailing
    }

    var body: some View {
        GeometryReader { geometry in
            let maxLeading = max(minLeading, geometry.size.width - minTrailing - 1)
            let width = min(max(CGFloat(leadingWidth), minLeading), maxLeading)
            HStack(spacing: 0) {
                leading()
                    .frame(width: width)
                    .frame(maxHeight: .infinity)
                Divider()
                    .overlay {
                        Color.clear
                            .frame(width: 9)
                            .contentShape(Rectangle())
                            .onHover { inside in
                                guard inside != hovering else { return }
                                hovering = inside
                                if inside { NSCursor.resizeLeftRight.push() } else { NSCursor.pop() }
                            }
                            .gesture(
                                DragGesture(minimumDistance: 1, coordinateSpace: .global)
                                    .onChanged { value in
                                        let start = dragStartWidth ?? Double(width)
                                        dragStartWidth = start
                                        leadingWidth = Double(min(max(CGFloat(start) + value.translation.width, minLeading), maxLeading))
                                    }
                                    .onEnded { _ in dragStartWidth = nil }
                            )
                    }
                trailing()
                    .frame(minWidth: 0, maxWidth: .infinity, maxHeight: .infinity)
            }
        }
    }
}
