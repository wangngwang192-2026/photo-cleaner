import SwiftUI
import Photos

/// Sheet to assign the current photo to an existing album or a new one.
struct AlbumPickerView: View {
    @ObservedObject var vm: SwipeDeckViewModel
    var onPick: (Decision) -> Void

    @State private var newAlbumName = ""
    @State private var creating = false

    var body: some View {
        NavigationStack {
            List {
                Section("新建相册") {
                    HStack {
                        TextField("相册名称", text: $newAlbumName)
                        Button("创建") { createAndPick() }
                            .disabled(newAlbumName.trimmingCharacters(in: .whitespaces).isEmpty || creating)
                    }
                }
                Section("你的相册") {
                    if vm.albums.isEmpty {
                        Text("暂无相册").foregroundStyle(Theme.textDim)
                    }
                    ForEach(vm.albums, id: \.localIdentifier) { album in
                        Button {
                            onPick(.album(localIdentifier: album.localIdentifier,
                                          title: album.localizedTitle ?? "相册"))
                        } label: {
                            Label(album.localizedTitle ?? "相册", systemImage: "rectangle.stack")
                        }
                    }
                }
            }
            .scrollContentBackground(.hidden)
            .navigationTitle("加入相册")
            .navigationBarTitleDisplayMode(.inline)
        }
        .tint(Theme.album)
    }

    private func createAndPick() {
        let name = newAlbumName.trimmingCharacters(in: .whitespaces)
        creating = true
        Task {
            if let made = await vm.createAlbum(named: name) {
                onPick(.album(localIdentifier: made.id, title: made.title))
            }
            creating = false
        }
    }
}
