import AppKit
import MediaStackCore
import SwiftUI

/// Full-window log tail for one service: refresh, auto-refresh, filtering and copy.
struct ServiceLogsView: View {
    let service: ServiceDefinition

    @Environment(\.dismiss) private var dismiss
    @State private var lines: [String] = []
    @State private var error: String?
    @State private var loading = false
    @State private var autoRefresh = true
    @State private var lineCount = 1_000
    @State private var search = ""
    @State private var generation = 0

    private struct RefreshKey: Hashable {
        var lines: Int
        var auto: Bool
        var generation: Int
    }

    private var refreshKey: RefreshKey {
        RefreshKey(lines: lineCount, auto: autoRefresh, generation: generation)
    }

    private var reader: ServiceLogReader { ServiceLogReader() }

    private var filtered: [String] {
        let query = search.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty else { return lines }
        return lines.filter { $0.localizedCaseInsensitiveContains(query) }
    }

    var body: some View {
        VStack(spacing: 0) {
            controls
            Divider()
            logView
            Divider()
            statusBar
        }
        .frame(minWidth: 760, minHeight: 480)
        .navigationTitle("\(service.name) logs")
        .task(id: refreshKey) {
            while !Task.isCancelled {
                await load()
                guard autoRefresh else { return }
                try? await Task.sleep(for: .seconds(5))
            }
        }
    }

    private var controls: some View {
        HStack(spacing: 12) {
            Picker("Lines", selection: $lineCount) {
                Text("200").tag(200)
                Text("1,000").tag(1_000)
                Text("5,000").tag(5_000)
            }
            .pickerStyle(.menu)
            .frame(width: 130)

            Toggle("Auto-refresh (5 s)", isOn: $autoRefresh)

            HStack(spacing: 4) {
                Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                TextField("Filter lines", text: $search)
                    .textFieldStyle(.roundedBorder)
                    .frame(minWidth: 160)
                if !search.isEmpty {
                    Button { search = "" } label: { Image(systemName: "xmark.circle.fill") }
                        .buttonStyle(.borderless)
                        .foregroundStyle(.secondary)
                }
            }

            Spacer()

            if loading { ProgressView().controlSize(.small) }
            Button { generation += 1 } label: { Label("Refresh", systemImage: "arrow.clockwise") }
                .disabled(loading)
            Button { copy() } label: { Label("Copy", systemImage: "doc.on.doc") }
                .disabled(filtered.isEmpty)
            Button("Done") { dismiss() }
                .keyboardShortcut(.cancelAction)
        }
        .padding(12)
    }

    @ViewBuilder private var logView: some View {
        if let error, lines.isEmpty {
            ContentUnavailableView("Cannot read logs", systemImage: "exclamationmark.triangle",
                                   description: Text(error))
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if filtered.isEmpty {
            ContentUnavailableView(lines.isEmpty ? "No log lines" : "No matches",
                                   systemImage: lines.isEmpty ? "doc.text" : "magnifyingglass",
                                   description: Text(lines.isEmpty
                                                     ? "The service has not written a log line yet."
                                                     : "Nothing matches “\(search)”."))
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 1) {
                        ForEach(Array(filtered.enumerated()), id: \.offset) { index, line in
                            Text(line)
                                .font(.system(size: 11, design: .monospaced))
                                .textSelection(.enabled)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .padding(.horizontal, 10)
                                .id(index)
                        }
                    }
                    .padding(.vertical, 4)
                }
                .background(Color(nsColor: .textBackgroundColor).opacity(0.6))
                .onChange(of: filtered.count) { _, count in
                    guard count > 0 else { return }
                    proxy.scrollTo(count - 1, anchor: .bottom)
                }
                .onAppear {
                    guard !filtered.isEmpty else { return }
                    proxy.scrollTo(filtered.count - 1, anchor: .bottom)
                }
            }
        }
    }

    private var statusBar: some View {
        HStack(spacing: 8) {
            if let error, !lines.isEmpty {
                Label(error, systemImage: "exclamationmark.triangle.fill")
                    .foregroundStyle(.orange)
                    .lineLimit(1)
            } else {
                Text(service.kind.containerName.map { "docker logs · \($0)" }
                     ?? "log file · \(service.logs.first.map { ($0 as NSString).lastPathComponent } ?? "–")")
                    .foregroundStyle(.secondary)
            }
            Spacer()
            Text(search.isEmpty ? "\(lines.count) lines" : "\(filtered.count) of \(lines.count) lines")
                .foregroundStyle(.secondary)
                .monospacedDigit()
        }
        .font(.callout)
        .padding(8)
    }

    @MainActor private func load() async {
        loading = true
        defer { loading = false }
        do {
            let tail = try await reader.tail(service, lines: lineCount)
            lines = tail
            error = nil
        } catch {
            self.error = "\(error)"
        }
    }

    private func copy() {
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        pasteboard.setString(filtered.joined(separator: "\n"), forType: .string)
    }
}

extension ServiceKind {
    /// Container name, for the log source label.
    var containerName: String? {
        if case .container(let name, _, _, _) = self { return name }
        return nil
    }
}
