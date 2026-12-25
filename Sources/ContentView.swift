import SwiftUI

struct ContentView: View {
    @EnvironmentObject private var manager: DownloadManager
    @State private var urlText = ""
    @State private var showSettings = false
    @State private var browserURL: BrowserTarget?

    var body: some View {
        NavigationStack {
            List {
                Section("新增下載") {
                    HStack {
                        TextField("貼上檔案網址（https://...）", text: $urlText)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                            .keyboardType(.URL)
                            .submitLabel(.go)
                            .onSubmit(addDownload)
                        Button("下載", action: addDownload)
                            .buttonStyle(.borderedProminent)
                            .disabled(urlText.trimmingCharacters(in: .whitespaces).isEmpty)
                    }
                    Button {
                        openBrowser()
                    } label: {
                        Label("用內建瀏覽器打開（下載頁網址用這個）", systemImage: "safari")
                    }
                }

                Section("下載清單") {
                    if manager.items.isEmpty {
                        Text("還沒有任何下載")
                            .foregroundStyle(.secondary)
                    }
                    ForEach(manager.items) { item in
                        DownloadRow(item: item)
                    }
                    .onDelete { offsets in
                        for index in offsets {
                            manager.remove(id: manager.items[index].id)
                        }
                    }
                }
            }
            .navigationTitle("背景下載")
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button {
                        showSettings = true
                    } label: {
                        Image(systemName: manager.githubToken.isEmpty ? "gearshape" : "gearshape.fill")
                    }
                }
            }
            .sheet(isPresented: $showSettings) {
                SettingsView().environmentObject(manager)
            }
            .fullScreenCover(item: $browserURL) { target in
                BrowserView(startURL: target.url).environmentObject(manager)
            }
        }
    }

    private func openBrowser() {
        var t = urlText.trimmingCharacters(in: .whitespacesAndNewlines)
        if !t.isEmpty && !t.lowercased().hasPrefix("http") { t = "https://" + t }
        let url = URL(string: t).flatMap { $0.host == nil ? nil : $0 } ?? URL(string: "https://www.google.com")!
        urlText = ""
        browserURL = BrowserTarget(url: url)
    }

    private func addDownload() {
        manager.add(urlString: urlText)
        urlText = ""
    }
}

struct DownloadRow: View {
    @EnvironmentObject private var manager: DownloadManager
    let item: DownloadItem
    @State private var showRename = false
    @State private var newName = ""

    var body: some View {
        rowContent
            .contextMenu {
                Button {
                    newName = item.fileName
                    showRename = true
                } label: {
                    Label("重新命名", systemImage: "pencil")
                }
                if item.status == .completed {
                    ShareLink(item: manager.fileURL(for: item)) {
                        Label("分享", systemImage: "square.and.arrow.up")
                    }
                }
                Button(role: .destructive) {
                    manager.remove(id: item.id)
                } label: {
                    Label("刪除", systemImage: "trash")
                }
            }
            .alert("重新命名", isPresented: $showRename) {
                TextField("檔名", text: $newName)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                Button("取消", role: .cancel) {}
                Button("確定") { manager.rename(id: item.id, to: newName) }
            } message: {
                Text("改副檔名可以修正被誤判的檔案類型（例如 .txt → .zip）")
            }
    }

    private var rowContent: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text(item.fileName)
                    .font(.headline)
                    .lineLimit(1)
                Spacer()
                actionButton
            }

            if item.status == .completed {
                ShareLink(item: manager.fileURL(for: item)) {
                    Label("已完成 · \(format(item.totalBytes)) · 分享", systemImage: "checkmark.circle.fill")
                        .font(.caption)
                        .foregroundStyle(.green)
                }
            } else {
                if item.status == .downloading && item.totalBytes <= 0 {
                    HStack { // 不知道總大小：顯示轉圈
                        ProgressView().controlSize(.small)
                        Spacer()
                    }
                } else {
                    ProgressView(value: item.progress)
                }
                HStack {
                    Text(statusText)
                        .font(.caption)
                        .foregroundStyle(item.status == .failed ? .red : .secondary)
                    Spacer()
                    Group {
                        if item.totalBytes > 0 {
                            Text("\(format(item.bytesWritten)) / \(format(item.totalBytes))")
                        } else if item.bytesWritten > 0 {
                            Text("已下載 \(format(item.bytesWritten))")
                        }
                    }
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
                }
            }
        }
        .padding(.vertical, 4)
    }

    @ViewBuilder
    private var actionButton: some View {
        switch item.status {
        case .downloading, .queued:
            Button { manager.pause(id: item.id) } label: {
                Image(systemName: "pause.circle.fill").font(.title2)
            }
            .buttonStyle(.plain)
        case .paused, .failed:
            Button { manager.resume(id: item.id) } label: {
                Image(systemName: "arrow.clockwise.circle.fill").font(.title2)
            }
            .buttonStyle(.plain)
        case .completed, .verifying:
            EmptyView()
        }
    }

    private var statusText: String {
        switch item.status {
        case .queued: return "等待中"
        case .downloading:
            if let retry = item.errorMessage { return retry }
            let speed = item.speed.map { " · \(format(Int64($0)))/s" } ?? ""
            if item.totalBytes > 0 { return "下載中 \(Int(item.progress * 100))%\(speed)" }
            return item.bytesWritten > 0 ? "下載中（大小未知）\(speed)" : "連線中…"
        case .paused: return item.errorMessage ?? "已暫停，可續傳"
        case .verifying: return "正在檢查 ZIP \(Int(item.progress * 100))%（請保持 App 開啟）"
        case .failed: return "失敗：\(item.errorMessage ?? "未知錯誤")（點擊重試）"
        case .completed: return "已完成"
        }
    }

    private func format(_ bytes: Int64) -> String {
        ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
    }
}

#Preview {
    ContentView().environmentObject(DownloadManager.shared)
}

struct BrowserTarget: Identifiable {
    let id = UUID()
    let url: URL
}
