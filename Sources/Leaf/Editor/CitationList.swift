import SwiftUI
import LeafNet

struct CitationList: View {
    @Bindable var model: CitationCompletionModel
    var onPick: (Int) -> Void

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 6) {
                if let addError = model.addError {
                    Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
                    Text(addError).lineLimit(1)
                } else if model.mode == .online {
                    Image(systemName: "globe")
                    Text("Crossref results for “\(model.query)”")
                    NewBadge()
                } else {
                    Image(systemName: "books.vertical")
                    Text(model.query.isEmpty ? "Type to search \(model.totalEntries.formatted()) entries"
                         : "\(model.local.count) matches")
                }
                Spacer()
                if model.loadingOnline || model.adding { ProgressView().controlSize(.mini) }
                else if model.mode == .online { Text("Esc: back to local").foregroundStyle(.tertiary) }
            }
            .font(.caption.weight(.medium))
            .foregroundStyle(.secondary)
            .padding(.horizontal, 12)
            .frame(height: 30)

            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(spacing: 2) {
                        switch model.mode {
                        case .local:
                            if let number = model.ePrintNumber {
                                HStack(spacing: 8) {
                                    Image(systemName: "doc.badge.plus").foregroundStyle(.tint)
                                    Text("Cite ePrint \(number)")
                                    NewBadge()
                                    Spacer()
                                    if Connectivity.shared.isOnline {
                                        Text("eprint.iacr.org").font(.caption).foregroundStyle(.secondary)
                                    } else {
                                        Label("Offline", systemImage: "wifi.slash")
                                            .font(.caption).foregroundStyle(.secondary)
                                    }
                                }
                                .padding(.horizontal, 10)
                                .frame(height: 40)
                                .background(model.selection == 0 ? Color.accentColor.opacity(0.22) : .clear,
                                            in: .rect(cornerRadius: 8))
                                .contentShape(Rectangle())
                                .id(model.rowID(0))
                                .onTapGesture { onPick(0) }
                            }
                            ForEach(Array(model.local.enumerated()), id: \.offset) { index, r in
                                let row = index + model.localOffset
                                Row(selected: row == model.selection, key: r.key, title: r.title,
                                    detail: [r.authors, r.venue, r.year].filter { !$0.isEmpty }.joined(separator: " · "),
                                    badge: (r.file as NSString).lastPathComponent, online: false)
                                    .id(model.rowID(row))
                                    .onTapGesture { onPick(row) }
                            }
                            if let local = model.onlineRowIndex {
                                let row = local + model.localOffset
                                HStack(spacing: 8) {
                                    Image(systemName: "globe").foregroundStyle(.tint)
                                    Text("Search online for “\(model.query)”")
                                    NewBadge()
                                    Spacer()
                                    if Connectivity.shared.isOnline {
                                        Text("Crossref").font(.caption).foregroundStyle(.secondary)
                                    } else {
                                        Label("Offline", systemImage: "wifi.slash")
                                            .font(.caption).foregroundStyle(.secondary)
                                    }
                                }
                                .padding(.horizontal, 10)
                                .frame(height: 40)
                                .background(row == model.selection ? Color.accentColor.opacity(0.22) : .clear,
                                            in: .rect(cornerRadius: 8))
                                .contentShape(Rectangle())
                                .id(model.rowID(row))
                                .onTapGesture { onPick(row) }
                            }
                        case .online:
                            if model.showsOnlineStatus {
                                OnlineStatusRow(loading: model.loadingOnline, error: model.onlineError)
                                    .id("status|\(model.query)")
                                    .contentShape(Rectangle())
                                    .onTapGesture { onPick(0) }
                            }
                            ForEach(Array(model.online.enumerated()), id: \.offset) { index, hit in
                                Row(selected: index == model.selection, key: hit.doi, title: hit.title,
                                    detail: [hit.authors, hit.venue, hit.year].filter { !$0.isEmpty }.joined(separator: " · "),
                                    badge: "Online", online: true)
                                    .id(model.rowID(index))
                                    .onTapGesture { onPick(index) }
                            }
                        }
                    }
                    .padding(.horizontal, 6)
                    .padding(.bottom, 6)
                }
                .onChange(of: model.selection) { _, s in proxy.scrollTo(model.rowID(s), anchor: nil) }
            }
        }
        .glassEffect(.regular, in: .rect(cornerRadius: 14))
    }
}

private struct Row: View {
    let selected: Bool
    let key: String
    let title: String
    let detail: String
    let badge: String
    let online: Bool

    var body: some View {
        HStack(alignment: .center, spacing: 10) {
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text(key).font(.system(.callout, design: .monospaced).weight(.semibold)).lineLimit(1)
                    Text(title).font(.callout).lineLimit(1).foregroundStyle(.primary)
                }
                Text(detail).font(.caption).foregroundStyle(.secondary).lineLimit(1)
            }
            Spacer(minLength: 4)
            Text(badge)
                .font(.caption2.weight(.medium))
                .foregroundStyle(online ? AnyShapeStyle(.tint) : AnyShapeStyle(.tertiary))
                .lineLimit(1)
        }
        .padding(.horizontal, 10)
        .frame(height: 44)
        .background(selected ? Color.accentColor.opacity(0.22) : .clear, in: .rect(cornerRadius: 8))
        .contentShape(Rectangle())
    }
}

private struct NewBadge: View {
    var body: some View {
        Text("NEW")
            .font(.system(size: 9, weight: .bold))
            .foregroundStyle(.white)
            .padding(.horizontal, 5)
            .padding(.vertical, 1)
            .background(.tint, in: .capsule)
    }
}

/// Shown instead of results while searching, after a failure, or when nothing matched.
private struct OnlineStatusRow: View {
    let loading: Bool
    let error: NetError?

    var body: some View {
        HStack(spacing: 8) {
            if loading {
                ProgressView().controlSize(.small)
                Text("Searching Crossref…").foregroundStyle(.secondary)
            } else if let error {
                Image(systemName: error == .offline ? "wifi.slash" : "exclamationmark.triangle")
                    .foregroundStyle(.secondary)
                VStack(alignment: .leading, spacing: 1) {
                    Text(error.message(service: "Crossref"))
                    Text(error == .offline ? "Local citations still work. Click or press Return to retry."
                                           : "Click or press Return to retry.")
                        .font(.caption).foregroundStyle(.secondary)
                }
            } else {
                Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                Text("No results on Crossref.").foregroundStyle(.secondary)
            }
            Spacer()
        }
        .padding(.horizontal, 10)
        .frame(height: 40)
    }
}
