import SwiftUI

/// Open Quickly (⌘P), Find in Project (⇧⌘F, in the sidebar) and Export for Submission, attached
/// to the project window in one place.
private struct ProjectExtras: ViewModifier {
    @Bindable var model: ProjectModel

    func body(content: Content) -> some View {
        content
            .overlay(alignment: .top) {
                if model.showQuickOpen {
                    QuickOpenPalette(project: model)
                        .transition(.opacity.combined(with: .scale(scale: 0.98, anchor: .top)))
                }
            }
            .animation(.snappy(duration: 0.18), value: model.showQuickOpen)
            .sheet(isPresented: $model.showExport) { SubmissionExportSheet(project: model) }
            .onChange(of: model.selectedFile, initial: true) { _, url in
                if let url { QuickOpenHistory.note(url, root: model.root) }
            }
    }
}

extension View {
    func projectExtras(_ model: ProjectModel) -> some View { modifier(ProjectExtras(model: model)) }
}
