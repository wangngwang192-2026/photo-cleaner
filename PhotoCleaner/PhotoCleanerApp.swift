import SwiftUI
import Photos
import Vision
import UIKit

@main
struct PhotoCleanerApp: App {
    var body: some Scene {
        WindowGroup { ContentView() }
    }
}

// MARK: - Model

struct PhotoItem: Identifiable {
    let asset: PHAsset
    var score: Double
    var reasons: [String]
    var fileSize: Int64
    var analyzed: Bool = false
    var id: String { asset.localIdentifier }
}

enum FilterKind: String, CaseIterable, Identifiable {
    case all = "全部废片优先"
    case screenshot = "截图"
    case burst = "连拍重复"
    case blurDark = "模糊/暗图"
    case large = "大文件"
    var id: String { rawValue }
}

@MainActor
final class PhotoStore: ObservableObject {
    @Published var auth: PHAuthorizationStatus = .notDetermined
    @Published var queue: [PhotoItem] = []
    @Published var pendingDelete: [PhotoItem] = []
    @Published var keptCount = 0
    @Published var totalCount = 0
    @Published var loading = false
    @Published var analyzing = false
    @Published var analyzedCount = 0
    @Published var message: String?
    @Published var filter: FilterKind = .all

    private var allItems: [PhotoItem] = []
    private var history: [(item: PhotoItem, deleted: Bool)] = []
    private let reviewedKey = "reviewedIDs.v1"
    private var reviewed: Set<String> {
        get { Set(UserDefaults.standard.stringArray(forKey: reviewedKey) ?? []) }
        set { UserDefaults.standard.set(Array(newValue), forKey: reviewedKey) }
    }

    var current: PhotoItem? { queue.first }
    var next: PhotoItem? { queue.count > 1 ? queue[1] : nil }
    var pendingBytes: Int64 { pendingDelete.reduce(0) { $0 + $1.fileSize } }

    func requestAndLoad() {
        auth = PHPhotoLibrary.authorizationStatus(for: .readWrite)
        if auth == .authorized || auth == .limited {
            load()
        } else if auth == .notDetermined {
            PHPhotoLibrary.requestAuthorization(for: .readWrite) { [weak self] status in
                Task { @MainActor in
                    self?.auth = status
                    if status == .authorized || status == .limited { self?.load() }
                }
            }
        }
    }

    func load() {
        loading = true
        Task.detached(priority: .userInitiated) { [weak self] in
            let opts = PHFetchOptions()
            opts.sortDescriptors = [NSSortDescriptor(key: "creationDate", ascending: true)]
            opts.predicate = NSPredicate(format: "mediaType == %d", PHAssetMediaType.image.rawValue)
            let result = PHAsset.fetchAssets(with: opts)
            var assets: [PHAsset] = []
            assets.reserveCapacity(result.count)
            result.enumerateObjects { a, _, _ in assets.append(a) }

            // 连拍间隔: 与前后照片创建时间差 < 2 秒
            var burstIDs = Set<String>()
            for i in assets.indices {
                guard let d = assets[i].creationDate else { continue }
                if i > 0, let p = assets[i - 1].creationDate, abs(d.timeIntervalSince(p)) < 2 {
                    burstIDs.insert(assets[i].localIdentifier); burstIDs.insert(assets[i - 1].localIdentifier)
                }
                if assets[i].burstIdentifier != nil { burstIDs.insert(assets[i].localIdentifier) }
            }

            var items: [PhotoItem] = []
            items.reserveCapacity(assets.count)
            for a in assets {
                var score = 0.0
                var reasons: [String] = []
                if a.mediaSubtypes.contains(.photoScreenshot) {
                    score += 50; reasons.append("截图")
                }
                if burstIDs.contains(a.localIdentifier) {
                    score += 30; reasons.append("连拍/重复")
                }
                var size: Int64 = 0
                for r in PHAssetResource.assetResources(for: a) {
                    if let s = r.value(forKey: "fileSize") as? Int64 { size += s }
                }
                if size == 0 { size = Int64(a.pixelWidth * a.pixelHeight / 4) } // 估算兜底
                let mb = Double(size) / 1_048_576
                if mb >= 5 { score += 25; reasons.append(String(format: "大文件 %.1fMB", mb)) }
                else if mb >= 3 { score += 12; reasons.append(String(format: "较大 %.1fMB", mb)) }
                if a.isFavorite { score -= 60; reasons.append("已收藏") }
                items.append(PhotoItem(asset: a, score: score, reasons: reasons, fileSize: size))
            }
            items.sort { $0.score > $1.score }
            let total = items.count
            await MainActor.run { [weak self] in
                guard let self else { return }
                self.allItems = items
                self.totalCount = total
                self.loading = false
                self.applyFilter()
                self.analyzeThumbnails()
            }
        }
    }

    func applyFilter() {
        let done = reviewed
        let pendingIDs = Set(pendingDelete.map(\.id))
        queue = allItems.filter { item in
            if done.contains(item.id) || pendingIDs.contains(item.id) { return false }
            switch filter {
            case .all: return true
            case .screenshot: return item.asset.mediaSubtypes.contains(.photoScreenshot)
            case .burst: return item.reasons.contains("连拍/重复")
            case .blurDark: return item.reasons.contains { $0.hasPrefix("模糊") || $0.hasPrefix("太暗") || $0.hasPrefix("过曝") }
            case .large: return item.fileSize >= 3 * 1_048_576
            }
        }
    }

    func setFilter(_ f: FilterKind) { filter = f; applyFilter() }

    /// 缩略图本地分析: 亮度(纯黑/过曝) + 梯度方差(模糊) + 人脸(往后放)。只分析排序靠前的 600 张, 不上传。
    private func analyzeThumbnails() {
        guard !analyzing else { return }
        analyzing = true
        let targets = Array(allItems.prefix(600)).filter { !$0.analyzed }
        Task.detached(priority: .utility) { [weak self] in
            let manager = PHImageManager.default()
            let opts = PHImageRequestOptions()
            opts.isSynchronous = true
            opts.deliveryMode = .fastFormat
            opts.resizeMode = .fast
            opts.isNetworkAccessAllowed = false
            var done = 0
            for item in targets {
                var thumb: UIImage?
                manager.requestImage(for: item.asset, targetSize: CGSize(width: 96, height: 96),
                                     contentMode: .aspectFill, options: opts) { img, _ in thumb = img }
                guard let cg = thumb?.cgImage else { continue }
                let stats = Self.imageStats(cg)
                var delta = 0.0
                var extra: [String] = []
                if stats.mean < 18 { delta += 45; extra.append("太暗/纯黑") }
                else if stats.mean > 238 { delta += 40; extra.append("过曝") }
                if stats.gradient < 60 { delta += 35; extra.append("模糊") }
                // 人脸往后放
                let faceReq = VNDetectFaceRectanglesRequest()
                let handler = VNImageRequestHandler(cgImage: cg, options: [:])
                try? handler.perform([faceReq])
                if let faces = faceReq.results, !faces.isEmpty {
                    delta -= 45; extra.append("有人脸")
                }
                done += 1
                let d = delta, e = extra, id = item.id, dn = done
                await MainActor.run { [weak self] in
                    guard let self else { return }
                    if let idx = self.allItems.firstIndex(where: { $0.id == id }) {
                        self.allItems[idx].score += d
                        self.allItems[idx].reasons.append(contentsOf: e)
                        self.allItems[idx].analyzed = true
                    }
                    self.analyzedCount = dn
                    // 每 50 张重排一次未看队列
                    if dn % 50 == 0 {
                        self.allItems.sort { $0.score > $1.score }
                        self.applyFilter()
                    }
                }
            }
            await MainActor.run { [weak self] in
                guard let self else { return }
                self.allItems.sort { $0.score > $1.score }
                self.applyFilter()
                self.analyzing = false
            }
        }
    }

    nonisolated static func imageStats(_ cg: CGImage) -> (mean: Double, gradient: Double) {
        let w = 48, h = 48
        var pixels = [UInt8](repeating: 0, count: w * h)
        guard let ctx = CGContext(data: &pixels, width: w, height: h, bitsPerComponent: 8,
                                  bytesPerRow: w, space: CGColorSpaceCreateDeviceGray(),
                                  bitmapInfo: CGImageAlphaInfo.none.rawValue) else { return (128, 999) }
        ctx.draw(cg, in: CGRect(x: 0, y: 0, width: w, height: h))
        let mean = Double(pixels.reduce(0) { $0 + Int($1) }) / Double(w * h)
        var gradSum = 0.0, gradSq = 0.0, n = 0.0
        for y in 0..<h {
            for x in 0..<(w - 1) {
                let g = Double(abs(Int(pixels[y * w + x + 1]) - Int(pixels[y * w + x])))
                gradSum += g; gradSq += g * g; n += 1
            }
        }
        let gMean = gradSum / n
        let variance = gradSq / n - gMean * gMean
        return (mean, variance)
    }

    // MARK: Actions (左滑保留 / 右滑删除)
    func keep() {
        guard let item = queue.first else { return }
        queue.removeFirst()
        keptCount += 1
        history.append((item, false))
        var r = reviewed; r.insert(item.id); reviewed = r
    }

    func markDelete() {
        guard let item = queue.first else { return }
        queue.removeFirst()
        pendingDelete.append(item)
        history.append((item, true))
    }

    func undo() {
        guard let last = history.popLast() else { return }
        if last.deleted {
            pendingDelete.removeAll { $0.id == last.item.id }
        } else {
            keptCount = max(0, keptCount - 1)
            var r = reviewed; r.remove(last.item.id); reviewed = r
        }
        queue.insert(last.item, at: 0)
    }

    func removeFromPending(_ item: PhotoItem) {
        pendingDelete.removeAll { $0.id == item.id }
        queue.insert(item, at: 0)
    }

    func resetReviewed() {
        reviewed = []
        keptCount = 0
        history = []
        applyFilter()
        message = "已重置, 之前保留的照片会重新出现"
    }

    func confirmDelete() {
        let items = pendingDelete
        guard !items.isEmpty else { return }
        let assets = items.map(\.asset)
        PHPhotoLibrary.shared().performChanges {
            PHAssetChangeRequest.deleteAssets(assets as NSArray)
        } completionHandler: { [weak self] success, error in
            Task { @MainActor in
                guard let self else { return }
                if success {
                    let ids = Set(items.map(\.id))
                    self.allItems.removeAll { ids.contains($0.id) }
                    self.totalCount -= items.count
                    self.pendingDelete = []
                    self.history.removeAll { $0.deleted }
                    self.message = "已删除 \(items.count) 张, 约释放 \(Self.formatBytes(items.reduce(0) { $0 + $1.fileSize }))"
                    self.applyFilter()
                } else {
                    self.message = "删除未完成: \(error?.localizedDescription ?? "已取消")"
                }
            }
        }
    }

    static func formatBytes(_ b: Int64) -> String {
        let mb = Double(b) / 1_048_576
        if mb >= 1024 { return String(format: "%.2f GB", mb / 1024) }
        return String(format: "%.1f MB", mb)
    }
}

// MARK: - Image view

struct AssetImage: View {
    let asset: PHAsset
    var target: CGFloat = 900
    @State private var image: UIImage?

    var body: some View {
        Group {
            if let image {
                Image(uiImage: image).resizable().scaledToFit()
            } else {
                Color.secondary.opacity(0.15)
                    .overlay(ProgressView())
            }
        }
        .onAppear { load() }
        .onChange(of: asset.localIdentifier) { _, _ in image = nil; load() }
    }

    private func load() {
        let opts = PHImageRequestOptions()
        opts.deliveryMode = .opportunistic
        opts.isNetworkAccessAllowed = true
        PHImageManager.default().requestImage(
            for: asset,
            targetSize: CGSize(width: target, height: target),
            contentMode: .aspectFit, options: opts
        ) { img, _ in
            if let img { Task { @MainActor in image = img } }
        }
    }
}

// MARK: - UI

struct ContentView: View {
    @StateObject private var store = PhotoStore()
    @State private var drag: CGSize = .zero
    @State private var showPending = false

    var body: some View {
        NavigationStack {
            VStack(spacing: 12) {
                if store.auth == .denied || store.auth == .restricted {
                    deniedView
                } else if store.loading {
                    Spacer(); ProgressView("正在扫描相册…"); Spacer()
                } else if let item = store.current {
                    header
                    filterBar
                    cardStack(item)
                    actionBar
                } else {
                    header
                    filterBar
                    Spacer()
                    Image(systemName: "checkmark.circle.fill")
                        .font(.system(size: 56)).foregroundStyle(.green)
                    Text(store.totalCount == 0 ? "相册里没有照片" : "这一类看完了")
                        .font(.headline)
                    Button("重置已看记录") { store.resetReviewed() }
                    Spacer()
                    actionBar
                }
            }
            .padding()
            .navigationTitle("相册清理")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button {
                        showPending = true
                    } label: {
                        Label("待删 \(store.pendingDelete.count)", systemImage: "trash")
                    }
                }
            }
            .sheet(isPresented: $showPending) { PendingView(store: store) }
            .alert("提示", isPresented: Binding(
                get: { store.message != nil },
                set: { if !$0 { store.message = nil } }
            )) { Button("好", role: .cancel) {} } message: { Text(store.message ?? "") }
        }
        .onAppear { store.requestAndLoad() }
    }

    private var header: some View {
        VStack(spacing: 2) {
            Text("共 \(store.totalCount) 张 · 待看 \(store.queue.count) · 已保留 \(store.keptCount) · 待删 \(store.pendingDelete.count) (\(PhotoStore.formatBytes(store.pendingBytes)))")
                .font(.footnote).foregroundStyle(.secondary)
            if store.analyzing {
                Text("本地分析废片中 \(store.analyzedCount)/600, 不上传…")
                    .font(.caption2).foregroundStyle(.secondary)
            }
            Text("← 左滑保留　　右滑删除 →")
                .font(.subheadline.bold())
        }
    }

    private var filterBar: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack {
                ForEach(FilterKind.allCases) { f in
                    Button(f.rawValue) { store.setFilter(f) }
                        .buttonStyle(.bordered)
                        .tint(store.filter == f ? .blue : .gray)
                }
            }
        }
    }

    private func cardStack(_ item: PhotoItem) -> some View {
        ZStack {
            if let next = store.next {
                AssetImage(asset: next.asset)
                    .clipShape(RoundedRectangle(cornerRadius: 16))
                    .scaleEffect(0.96).opacity(0.6)
            }
            ZStack(alignment: .bottomLeading) {
                AssetImage(asset: item.asset)
                VStack(alignment: .leading, spacing: 4) {
                    if !item.reasons.isEmpty {
                        Text(item.reasons.joined(separator: " · "))
                            .font(.caption.bold())
                            .padding(.horizontal, 8).padding(.vertical, 4)
                            .background(.orange.opacity(0.9), in: Capsule())
                            .foregroundStyle(.white)
                    }
                    Text("\(item.asset.pixelWidth)×\(item.asset.pixelHeight) · \(PhotoStore.formatBytes(item.fileSize))\(dateText(item.asset))")
                        .font(.caption)
                        .padding(.horizontal, 8).padding(.vertical, 4)
                        .background(.black.opacity(0.55), in: Capsule())
                        .foregroundStyle(.white)
                }
                .padding(10)

                // 滑动方向提示
                if drag.width < -30 {
                    stamp("保留", color: .green).frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topTrailing)
                } else if drag.width > 30 {
                    stamp("删除", color: .red).frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                }
            }
            .clipShape(RoundedRectangle(cornerRadius: 16))
            .shadow(radius: 8)
            .offset(x: drag.width, y: drag.height * 0.3)
            .rotationEffect(.degrees(Double(drag.width) / 18))
            .gesture(
                DragGesture()
                    .onChanged { drag = $0.translation }
                    .onEnded { v in
                        if v.translation.width < -100 { swipeOut(keep: true) }
                        else if v.translation.width > 100 { swipeOut(keep: false) }
                        else { withAnimation(.spring()) { drag = .zero } }
                    }
            )
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func stamp(_ text: String, color: Color) -> some View {
        Text(text).font(.title.bold()).foregroundStyle(color)
            .padding(8)
            .overlay(RoundedRectangle(cornerRadius: 8).stroke(color, lineWidth: 3))
            .padding(16)
    }

    private func swipeOut(keep: Bool) {
        withAnimation(.easeOut(duration: 0.18)) {
            drag = CGSize(width: keep ? -600 : 600, height: 0)
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.18) {
            if keep { store.keep() } else { store.markDelete() }
            drag = .zero
        }
    }

    private var actionBar: some View {
        HStack(spacing: 16) {
            Button { store.undo() } label: {
                Label("撤销", systemImage: "arrow.uturn.backward")
            }
            .buttonStyle(.bordered)

            Button { swipeOut(keep: true) } label: {
                Label("保留", systemImage: "checkmark")
                    .frame(maxWidth: .infinity)
            }
            .buttonStyle(.borderedProminent).tint(.green)
            .disabled(store.current == nil)

            Button { swipeOut(keep: false) } label: {
                Label("删除", systemImage: "trash")
                    .frame(maxWidth: .infinity)
            }
            .buttonStyle(.borderedProminent).tint(.red)
            .disabled(store.current == nil)
        }
    }

    private var deniedView: some View {
        VStack(spacing: 14) {
            Spacer()
            Image(systemName: "photo.on.rectangle.angled").font(.system(size: 52))
            Text("需要相册权限才能清理").font(.headline)
            Text("去 设置 → 隐私与安全性 → 照片 → 相册清理, 选「所有照片」。所有识别都在手机本地, 不上传。")
                .multilineTextAlignment(.center).foregroundStyle(.secondary)
            Button("打开设置") {
                if let url = URL(string: UIApplication.openSettingsURLString) {
                    UIApplication.shared.open(url)
                }
            }
            .buttonStyle(.borderedProminent)
            Spacer()
        }
    }

    private func dateText(_ asset: PHAsset) -> String {
        guard let d = asset.creationDate else { return "" }
        let f = DateFormatter(); f.dateFormat = " · yyyy-MM-dd"
        return f.string(from: d)
    }
}

struct PendingView: View {
    @ObservedObject var store: PhotoStore
    @Environment(\.dismiss) private var dismiss
    private let cols = [GridItem(.adaptive(minimum: 96), spacing: 8)]

    var body: some View {
        NavigationStack {
            VStack {
                if store.pendingDelete.isEmpty {
                    Spacer()
                    Text("待删清单是空的").foregroundStyle(.secondary)
                    Spacer()
                } else {
                    Text("共 \(store.pendingDelete.count) 张, 约 \(PhotoStore.formatBytes(store.pendingBytes))。点照片可移出清单。确认删除时系统还会再弹一次确认, 删掉的进「最近删除」保留30天。")
                        .font(.footnote).foregroundStyle(.secondary)
                        .padding(.horizontal)
                    ScrollView {
                        LazyVGrid(columns: cols, spacing: 8) {
                            ForEach(store.pendingDelete) { item in
                                AssetImage(asset: item.asset, target: 240)
                                    .frame(height: 96)
                                    .clipped()
                                    .clipShape(RoundedRectangle(cornerRadius: 8))
                                    .onTapGesture { store.removeFromPending(item) }
                            }
                        }
                        .padding()
                    }
                    Button(role: .destructive) {
                        store.confirmDelete()
                        dismiss()
                    } label: {
                        Text("确认删除 \(store.pendingDelete.count) 张")
                            .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.borderedProminent)
                    .padding()
                }
            }
            .navigationTitle("待删清单")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("关闭") { dismiss() }
                }
            }
        }
    }
}
