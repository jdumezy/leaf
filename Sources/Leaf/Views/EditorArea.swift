import SwiftUI

/// TeX only / Split / PDF only. Both panes always exist (switching only moves them), so the
/// PDF keeps its pages, zoom and position and nothing is reloaded.
struct EditorArea: View {
    @Bindable var model: ProjectModel

    var body: some View {
        SplitPanes(fraction: $model.splitFraction, layout: model.layout) {
            SourcePane(model: model)
        } trailing: {
            if let buffer = model.currentBuffer, buffer.isMarkdown {
                MarkdownPane(model: model, buffer: buffer).id(buffer.url)
            } else {
                PDFPane(model: model)
            }
        }
        .onChange(of: model.layout) { _, layout in
            // Keys must not go to an editor that is out of sight.
            if layout == .pdf, let window = NSApp.keyWindow, window.firstResponder is NSTextView {
                window.makeFirstResponder(nil)
            }
        }
    }
}

private struct SourcePane: View {
    @Bindable var model: ProjectModel

    var body: some View {
        VStack(spacing: 0) {
            if !model.openTabs.isEmpty {
                TabBar(model: model)
            }
            if let buffer = model.currentBuffer {
                EditorView(model: model, buffer: buffer)
                StatusBar(model: model)
            } else {
                ContentUnavailableView("No File Selected", systemImage: "doc.text",
                                       description: Text("Choose a file in the sidebar."))
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .background(Color(nsColor: .textBackgroundColor))
            }
        }
    }
}

private struct StatusBar: View {
    let model: ProjectModel

    var body: some View {
        HStack(spacing: 14) {
            if !model.vimMode.isEmpty {
                Text(model.vimMode)
                    .font(.callout.monospaced().weight(.semibold))
                    .foregroundStyle(model.vimMode == "INSERT" ? AnyShapeStyle(.tint) : AnyShapeStyle(.secondary))
            }
            if !model.vimSearchStatus.isEmpty {
                Text(model.vimSearchStatus)
                    .font(.callout.monospacedDigit())
                    .foregroundStyle(.secondary)
            }
            if let message = model.caretDiagnostic {
                Label(message, systemImage: "exclamationmark.circle")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            Spacer()
            Button {
                model.syncToPDF()
            } label: {
                Label(model.syncTitle, systemImage: "arrow.forward.to.line")
                    .labelStyle(.titleAndIcon)
                    .font(.callout)
            }
            .buttonStyle(.borderless)
            .foregroundStyle(.secondary)
            .help(model.syncTitle + " (⇧⌘J)")
            .disabled(!model.isMarkdown && model.compiler.pdfURL == nil)
            Text("Ln \(model.caretLine + 1), Col \(model.caretColumn + 1)")
                .font(.callout.monospacedDigit())
                .foregroundStyle(.secondary)
        }
        .padding(.horizontal, 14)
        .frame(height: 30)
        .background(.bar)
    }
}

/// Two panes with a draggable divider. Starts at `fraction`; double-click the divider to re-center.
/// In the single-pane layouts the other pane keeps its split size and moves out of sight.
private struct SplitPanes<Leading: View, Trailing: View>: View {
    @Binding var fraction: CGFloat
    let layout: EditorLayout
    @ViewBuilder var leading: Leading
    @ViewBuilder var trailing: Trailing
    @State private var dragStart: CGFloat?
    @State private var hovering = false

    private let minPane: CGFloat = 280
    /// The visible seam; the divider's grab area is wider and overlaps both panes.
    private let dividerWidth: CGFloat = 1
    private let grabWidth: CGFloat = 9

    var body: some View {
        GeometryReader { geo in
            let total = geo.size.width
            let lower = min(0.5, minPane / max(total, 1))
            let width = (total * min(max(fraction, lower), 1 - lower)).rounded()
            let leadingWidth = layout == .split ? width : (layout == .tex ? total : max(width, 1))
            let trailingWidth = layout == .split ? total - width - dividerWidth : (layout == .pdf ? total : max(total - width, 1))
            let leadingX: CGFloat = layout == .pdf ? -leadingWidth - dividerWidth : 0
            let dividerX: CGFloat = layout == .split ? width : (layout == .tex ? total : -dividerWidth)
            let trailingX: CGFloat = layout == .split ? width + dividerWidth : (layout == .pdf ? 0 : total + dividerWidth)
            ZStack(alignment: .topLeading) {
                // Sizes change in one step (resizing the PDF or the editor on every animation frame
                // re-renders them and leaves blank patches); the pane that appears fades in.
                leading
                    .frame(width: leadingWidth, height: geo.size.height)
                    .offset(x: leadingX)
                    .animation(.easeOut(duration: 0.2)) { $0.opacity(layout == .pdf ? 0 : 1) }
                    .allowsHitTesting(layout != .pdf)
                    .accessibilityHidden(layout == .pdf)
                trailing
                    .frame(width: trailingWidth, height: geo.size.height)
                    .offset(x: trailingX)
                    .animation(.easeOut(duration: 0.2)) { $0.opacity(layout == .tex ? 0 : 1) }
                    .allowsHitTesting(layout != .tex)
                    .accessibilityHidden(layout == .tex)
                // On top, so neither pane takes the pointer from it.
                divider(total: total, lower: lower)
                    .frame(height: geo.size.height)
                    .offset(x: dividerX - (grabWidth - dividerWidth) / 2)
                    .allowsHitTesting(layout == .split)
            }
            .frame(width: total, height: geo.size.height, alignment: .topLeading)
            .clipped()
        }
    }

    private func divider(total: CGFloat, lower: CGFloat) -> some View {
        ZStack {
            Rectangle()
                .fill(Color(nsColor: .separatorColor))
                .frame(width: 1)
            Capsule()
                .fill(Color(nsColor: .tertiaryLabelColor))
                .frame(width: 4, height: 36)
                .opacity(hovering || dragStart != nil ? 1 : 0)
                .animation(.easeOut(duration: 0.15), value: hovering || dragStart != nil)
        }
        .frame(width: grabWidth)
        .frame(maxHeight: .infinity)
        .contentShape(Rectangle())
        .onHover { inside in
            hovering = inside
            if inside { NSCursor.resizeLeftRight.push() } else { NSCursor.pop() }
        }
        .accessibilityElement()
        .accessibilityLabel("Split divider")
        .accessibilityHint("Drag to resize the panes; double-click to centre")
        .gesture(
            DragGesture(minimumDistance: 1, coordinateSpace: .global)
                .onChanged { value in
                    let start = dragStart ?? fraction
                    if dragStart == nil { dragStart = start }
                    fraction = min(max(start + value.translation.width / max(total, 1), lower), 1 - lower)
                }
                .onEnded { _ in dragStart = nil }
        )
        .onTapGesture(count: 2) { fraction = 0.5 }
    }
}
