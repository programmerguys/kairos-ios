import KairosBrain
import SwiftUI

#if canImport(UIKit)
import UIKit
#endif

/// Filter choice for the real-time diagnostic log console.
public enum KairosLogFilter: Hashable, Identifiable, CaseIterable {
    case all
    case webrtc
    case audio
    case brain
    case device
    case loop
    case error

    public var id: Self { self }

    public var title: String {
        switch self {
        case .all: return "全部"
        case .webrtc: return "WebRTC"
        case .audio: return "语音"
        case .brain: return "大脑"
        case .device: return "操控"
        case .loop: return "循环"
        case .error: return "错误"
        }
    }

    public func matches(_ entry: KairosLogEntry) -> Bool {
        switch self {
        case .all: return true
        case .webrtc: return entry.category == .webrtc
        case .audio: return entry.category == .audio
        case .brain: return entry.category == .brain
        case .device: return entry.category == .device
        case .loop: return entry.category == .loop
        case .error: return entry.category == .error || entry.level == .error
        }
    }
}

/// Compact inline preview shown inside the collapsed-by-default Drawer disclosure card.
struct KairosLogDrawerPreview<ViewModel: KairosViewModelProtocol>: View {
    @ObservedObject var viewModel: ViewModel
    let onOpenFullConsole: () -> Void

    @State private var copiedToast = false
    @State private var shareFileURL: URL?

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            let recent = Array(viewModel.diagnosticLogs.suffix(8))
            if recent.isEmpty {
                Text("暂无诊断日志；启动会话或连接手机后将实时记录 WebRTC、语音、大脑与操控事件。")
                    .font(KairosTypography.cardSubtitle)
                    .foregroundStyle(KairosTheme.textTertiary)
                    .fixedSize(horizontal: false, vertical: true)
            } else {
                VStack(alignment: .leading, spacing: 6) {
                    ForEach(recent) { entry in
                        KairosLogRowView(entry: entry, compact: true)
                    }
                }
                .padding(10)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(
                    KairosTheme.subtleFill,
                    in: RoundedRectangle(cornerRadius: KairosTheme.metricCornerRadius, style: .continuous)
                )
            }

            HStack(spacing: 8) {
                Button {
                    onOpenFullConsole()
                } label: {
                    Label("全屏控制台", systemImage: "terminal")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(KairosTheme.onInk)
                        .padding(.horizontal, 12)
                        .padding(.vertical, 7)
                        .background(KairosTheme.ink, in: Capsule())
                }
                .buttonStyle(KairosTactileButtonStyle())

                Button {
                    viewModel.copyDiagnosticLogs(nil)
                    copiedToast = true
                    Task {
                        try? await Task.sleep(for: .seconds(1.5))
                        copiedToast = false
                    }
                } label: {
                    Label(copiedToast ? "已复制" : "复制", systemImage: copiedToast ? "checkmark" : "doc.on.doc")
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(copiedToast ? KairosTheme.statusGreenStrong : KairosTheme.textPrimary)
                        .padding(.horizontal, 10)
                        .padding(.vertical, 7)
                        .background(
                            copiedToast ? KairosTheme.statusGreenSurface : KairosTheme.controlFill,
                            in: Capsule()
                        )
                }
                .buttonStyle(KairosTactileButtonStyle())

                Button {
                    shareFileURL = viewModel.exportDiagnosticLogsFile(nil)
                } label: {
                    Label("导出", systemImage: "square.and.arrow.up")
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(KairosTheme.textPrimary)
                        .padding(.horizontal, 10)
                        .padding(.vertical, 7)
                        .background(KairosTheme.controlFill, in: Capsule())
                }
                .buttonStyle(KairosTactileButtonStyle())

                Spacer()

                if !viewModel.diagnosticLogs.isEmpty {
                    Button("清空") {
                        viewModel.clearDiagnosticLogs()
                    }
                    .font(KairosTypography.microBadge)
                    .foregroundStyle(KairosTheme.statusError)
                }
            }
        }
        #if os(iOS)
        .sheet(item: Binding(
            get: { shareFileURL.map(ExportedLogFile.init) },
            set: { if $0 == nil { shareFileURL = nil } }
        )) { file in
            ActivityShareSheet(items: [file.url])
                .ignoresSafeArea()
        }
        #endif
    }
}

/// Full-screen real-time diagnostic log console sheet styled in Kairos' light paper-craft aesthetic.
struct KairosLogConsoleSheet<ViewModel: KairosViewModelProtocol>: View {
    @ObservedObject var viewModel: ViewModel
    @Environment(\.dismiss) private var dismiss

    @State private var selectedFilter: KairosLogFilter = .all
    @State private var searchText = ""
    @State private var autoScroll = true
    @State private var copiedToast = false
    @State private var shareFileURL: URL?

    private var filteredLogs: [KairosLogEntry] {
        let query = searchText.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return viewModel.diagnosticLogs.filter { entry in
            guard selectedFilter.matches(entry) else { return false }
            guard !query.isEmpty else { return true }
            if entry.message.lowercased().contains(query) { return true }
            if entry.source.lowercased().contains(query) { return true }
            if entry.category.displayName.lowercased().contains(query) { return true }
            return entry.metadata.contains {
                $0.key.lowercased().contains(query) || $0.value.lowercased().contains(query)
            }
        }
    }

    var body: some View {
        NavigationStack {
            VStack(spacing: 12) {
                // Search + Auto-scroll bar
                HStack(spacing: 8) {
                    HStack(spacing: 6) {
                        Image(systemName: "magnifyingglass")
                            .font(.system(size: 13, weight: .medium))
                            .foregroundStyle(KairosTheme.textTertiary)
                        TextField("搜索关键词（ICE / HTTP / audio / stage…）", text: $searchText)
                            .font(KairosTypography.cardSubtitle)
                            .foregroundStyle(KairosTheme.textPrimary)
                            .autocorrectionDisabled()
                            #if os(iOS)
                            .textInputAutocapitalization(.never)
                            #endif
                        if !searchText.isEmpty {
                            Button {
                                searchText = ""
                            } label: {
                                Image(systemName: "xmark.circle.fill")
                                    .font(.system(size: 13))
                                    .foregroundStyle(KairosTheme.textTertiary)
                            }
                        }
                    }
                    .padding(.horizontal, 12)
                    .padding(.vertical, 9)
                    .background(KairosTheme.surface, in: RoundedRectangle(cornerRadius: KairosTheme.metricCornerRadius, style: .continuous))
                    .overlay(
                        RoundedRectangle(cornerRadius: KairosTheme.metricCornerRadius, style: .continuous)
                            .strokeBorder(KairosTheme.hairlineStroke, lineWidth: KairosTheme.strokeWidth)
                    )

                    Button {
                        autoScroll.toggle()
                    } label: {
                        Image(systemName: autoScroll ? "arrow.down.to.line.compact" : "pause")
                            .font(.system(size: 13, weight: .semibold))
                            .foregroundStyle(autoScroll ? KairosTheme.onInk : KairosTheme.textSecondary)
                            .frame(width: 36, height: 36)
                            .background(autoScroll ? KairosTheme.ink : KairosTheme.surface, in: Circle())
                            .overlay(Circle().strokeBorder(KairosTheme.hairlineStroke, lineWidth: KairosTheme.strokeWidth))
                    }
                    .buttonStyle(KairosTactileButtonStyle())
                    .accessibilityLabel(autoScroll ? "已开启自动滚到底" : "已暂停自动滚到底")
                }
                .padding(.horizontal, KairosTheme.screenGutter)
                .padding(.top, 4)

                // Category filter pills
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 8) {
                        ForEach(KairosLogFilter.allCases) { filter in
                            let selected = selectedFilter == filter
                            Button {
                                withAnimation(KairosMotion.tactile) { selectedFilter = filter }
                            } label: {
                                HStack(spacing: 4) {
                                    Text(filter.title)
                                        .font(.system(size: 12, weight: selected ? .semibold : .medium))
                                    if filter == .error, viewModel.diagnosticErrorCount > 0 {
                                        Text("\(viewModel.diagnosticErrorCount)")
                                            .font(KairosTypography.metricMono)
                                            .foregroundStyle(selected ? KairosTheme.onInk : KairosTheme.statusError)
                                    }
                                }
                                .foregroundStyle(selected ? KairosTheme.onInk : KairosTheme.textSecondary)
                                .padding(.horizontal, 12)
                                .padding(.vertical, 7)
                                .background(
                                    selected
                                        ? (filter == .error ? KairosTheme.statusError : KairosTheme.ink)
                                        : KairosTheme.surface,
                                    in: Capsule()
                                )
                                .overlay(
                                    Capsule().strokeBorder(
                                        selected ? Color.clear : KairosTheme.hairlineStroke,
                                        lineWidth: KairosTheme.strokeWidth
                                    )
                                )
                            }
                            .buttonStyle(KairosTactileButtonStyle())
                        }
                    }
                    .padding(.horizontal, KairosTheme.screenGutter)
                }

                // Live log stream
                ScrollViewReader { proxy in
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: 6) {
                            if filteredLogs.isEmpty {
                                Text("当前筛选条件下暂无日志")
                                    .font(KairosTypography.cardSubtitle)
                                    .foregroundStyle(KairosTheme.textTertiary)
                                    .frame(maxWidth: .infinity, alignment: .center)
                                    .padding(.vertical, 48)
                            } else {
                                ForEach(filteredLogs) { entry in
                                    KairosLogRowView(entry: entry, compact: false)
                                        .id(entry.id)
                                }
                            }
                        }
                        .padding(12)
                    }
                    .background(KairosTheme.surface)
                    .clipShape(RoundedRectangle(cornerRadius: KairosTheme.nestedCornerRadius, style: .continuous))
                    .overlay(
                        RoundedRectangle(cornerRadius: KairosTheme.nestedCornerRadius, style: .continuous)
                            .strokeBorder(KairosTheme.hairlineStroke, lineWidth: KairosTheme.strokeWidth)
                    )
                    .padding(.horizontal, KairosTheme.screenGutter)
                    .onChange(of: filteredLogs.last?.id) { _, lastID in
                        guard autoScroll, let lastID else { return }
                        withAnimation(.easeOut(duration: 0.16)) {
                            proxy.scrollTo(lastID, anchor: .bottom)
                        }
                    }
                    .onAppear {
                        if autoScroll, let lastID = filteredLogs.last?.id {
                            proxy.scrollTo(lastID, anchor: .bottom)
                        }
                    }
                }

                // Bottom action bar
                HStack(spacing: 10) {
                    Button {
                        viewModel.copyDiagnosticLogs(filteredLogs)
                        copiedToast = true
                        Task {
                            try? await Task.sleep(for: .seconds(1.5))
                            copiedToast = false
                        }
                    } label: {
                        Label(copiedToast ? "已复制" : "复制日志", systemImage: copiedToast ? "checkmark" : "doc.on.doc")
                            .font(.system(size: 13, weight: .semibold))
                            .foregroundStyle(copiedToast ? KairosTheme.statusGreenStrong : KairosTheme.onInk)
                            .padding(.horizontal, 14)
                            .padding(.vertical, 9)
                            .background(
                                copiedToast ? KairosTheme.statusGreenSurface : KairosTheme.ink,
                                in: Capsule()
                            )
                    }
                    .buttonStyle(KairosTactileButtonStyle())

                    Button {
                        shareFileURL = viewModel.exportDiagnosticLogsFile(filteredLogs)
                    } label: {
                        Label("导出 .jsonl", systemImage: "square.and.arrow.up")
                            .font(.system(size: 13, weight: .medium))
                            .foregroundStyle(KairosTheme.textPrimary)
                            .padding(.horizontal, 14)
                            .padding(.vertical, 9)
                            .background(KairosTheme.surface, in: Capsule())
                            .overlay(Capsule().strokeBorder(KairosTheme.hairlineStroke, lineWidth: KairosTheme.strokeWidth))
                    }
                    .buttonStyle(KairosTactileButtonStyle())

                    Spacer()

                    Button {
                        viewModel.clearDiagnosticLogs()
                    } label: {
                        Text("清空")
                            .font(.system(size: 13, weight: .medium))
                            .foregroundStyle(KairosTheme.statusError)
                            .padding(.horizontal, 12)
                            .padding(.vertical, 9)
                    }
                }
                .padding(.horizontal, KairosTheme.screenGutter)
                .padding(.bottom, 10)
            }
            .background(KairosTheme.page.ignoresSafeArea())
            .navigationTitle("实时诊断日志")
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("完成") { dismiss() }
                        .font(.system(size: 15, weight: .medium))
                        .foregroundStyle(KairosTheme.ink)
                }
            }
        }
        #if os(iOS)
        .sheet(item: Binding(
            get: { shareFileURL.map(ExportedLogFile.init) },
            set: { if $0 == nil { shareFileURL = nil } }
        )) { file in
            ActivityShareSheet(items: [file.url])
                .ignoresSafeArea()
        }
        #endif
    }
}

/// Single log line rendered with monospaced timestamp, color-coded level tag, and category badge.
private struct KairosLogRowView: View {
    let entry: KairosLogEntry
    let compact: Bool

    private var levelColor: Color {
        switch entry.level {
        case .debug: return KairosTheme.textTertiary
        case .info: return KairosTheme.statusGreenStrong
        case .warn: return KairosTheme.accentOrange
        case .error: return KairosTheme.statusError
        }
    }

    private var levelBackground: Color {
        switch entry.level {
        case .debug: return KairosTheme.controlFill
        case .info: return KairosTheme.statusGreenSurface
        case .warn: return KairosTheme.accentOrangeSurface
        case .error: return KairosTheme.statusErrorSurface
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                Text(entry.formattedTimestamp)
                    .font(.system(size: 10.5, weight: .regular, design: .monospaced).monospacedDigit())
                    .foregroundStyle(KairosTheme.textTertiary)

                Text(entry.level.shortLabel)
                    .font(.system(size: 9.5, weight: .semibold, design: .monospaced))
                    .foregroundStyle(levelColor)
                    .padding(.horizontal, 5)
                    .padding(.vertical, 1.5)
                    .background(levelBackground, in: Capsule())

                Text(entry.category.displayName)
                    .font(.system(size: 10, weight: .medium))
                    .foregroundStyle(KairosTheme.textSecondary)

                if !compact {
                    Text(entry.source)
                        .font(.system(size: 10, weight: .regular, design: .monospaced))
                        .foregroundStyle(KairosTheme.textTertiary)
                        .lineLimit(1)
                }
            }

            Text(entry.message)
                .font(.system(size: compact ? 11.5 : 12, weight: .regular, design: .monospaced))
                .foregroundStyle(entry.level == .error ? KairosTheme.statusError : KairosTheme.textPrimary)
                .fixedSize(horizontal: false, vertical: true)
                .lineLimit(compact ? 2 : nil)

            if !compact, !entry.metadata.isEmpty {
                let metaLine = entry.metadata.keys.sorted()
                    .map { "\($0)=\(entry.metadata[$0] ?? "")" }
                    .joined(separator: " · ")
                Text(metaLine)
                    .font(.system(size: 10.5, weight: .regular, design: .monospaced))
                    .foregroundStyle(KairosTheme.textTertiary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(.vertical, compact ? 2 : 5)
        .frame(maxWidth: .infinity, alignment: .leading)
        .overlay(alignment: .bottom) {
            if !compact {
                Divider().overlay(KairosTheme.hairlineStroke.opacity(0.6))
            }
        }
    }
}

private struct ExportedLogFile: Identifiable {
    let url: URL
    var id: String { url.path }
}

#if os(iOS)
private struct ActivityShareSheet: UIViewControllerRepresentable {
    let items: [Any]
    func makeUIViewController(context: Context) -> UIActivityViewController {
        UIActivityViewController(activityItems: items, applicationActivities: nil)
    }
    func updateUIViewController(_ uiViewController: UIActivityViewController, context: Context) {}
}
#endif
