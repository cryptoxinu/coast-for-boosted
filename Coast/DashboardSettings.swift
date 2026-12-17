import PhotosUI
import SwiftUI

struct DashboardSettings: View {
    @Binding var options: DashboardOptions
    let setup: Setup
    private let photo = BoardPhoto.shared
    @State private var pick: PhotosPickerItem?
    @State private var loading = false
    @State private var photoFailed = false

    var body: some View {
        Form {
            BoardArtwork(setup: setup, underside: options.underneath)
                .frame(height: 140).accessibilityHidden(true).listRowSeparator(.hidden)
            TextField("Name", text: Binding(get: { options.title }, set: { options.title = String($0.prefix(32)) }))
                .autocorrectionDisabled()
            Toggle("Show underside first", isOn: $options.underneath)
            Picker("Distance", selection: $options.distance) {
                ForEach(DashboardOptions.Distance.allCases, id: \.self) { Text($0.label).tag($0) }
            }
            Section {
                PhotosPicker(selection: $pick, matching: .images) {
                    HStack {
                        Label(photo.image == nil ? "Use a photo of your board" : "Choose another photo", systemImage: "photo")
                        if loading { Spacer(); ProgressView() }
                    }
                }
                .disabled(loading)
                .accessibilityIdentifier("boardPhoto")
                if photo.image != nil {
                    Button("Use the \(setup.model.shortName) picture", role: .destructive) { photo.remove() }
                        .disabled(loading)
                }
            } footer: {
                Text(photoFailed ? "That photo couldn't be read. Try another one."
                     : "Shoot the top of the board from above on a plain floor. Coast cuts the board out when it can. The photo stays on this iPhone.")
            }
        }
        .navigationTitle("Name & dashboard").navigationBarTitleDisplayMode(.inline)
        .onChange(of: pick) { _, item in
            guard let item else { return }
            Task { await use(item) }
        }
    }

    private func use(_ item: PhotosPickerItem) async {
        loading = true
        defer { loading = false; pick = nil }
        // A failed load and an unreadable photo get the same message in the footer.
        guard let data = try? await item.loadTransferable(type: Data.self) else { photoFailed = true; return }
        photoFailed = await !photo.set(data)
    }
}
