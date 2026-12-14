import PhotosUI
import SwiftUI
import UIKit

/// 「记一笔」 (features.md I1): a line of text, a photo from the camera or the library, or both,
/// saved at the recording's position when the sheet opened. Used on both recording pages and
/// on the recording's own page.
struct NoteComposer: View {
    /// Saves the note; returns false to keep the sheet open (the page shows why).
    let onSave: (String, Data?) -> Bool

    @Environment(\.dismiss) private var dismiss
    @State private var text = ""
    @State private var photo: Data?
    @State private var picked: PhotosPickerItem?
    @State private var showsCamera = false
    @FocusState private var focused: Bool

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    TextField("想法、PPT 第几页、白板上的要点…", text: $text, axis: .vertical)
                        .lineLimit(3...8)
                        .focused($focused)
                } footer: {
                    Text("记在录音的这个时间点上；回放时点一下就从这里听。生成纪要时，文字笔记会作为提纲。")
                }
                Section {
                    if let photo, let image = UIImage(data: photo) {
                        Image(uiImage: image)
                            .resizable()
                            .scaledToFit()
                            .frame(maxHeight: 220)
                            .clipShape(RoundedRectangle(cornerRadius: 8))
                        Button("去掉照片", role: .destructive) { self.photo = nil }
                    }
                    if UIImagePickerController.isSourceTypeAvailable(.camera) {
                        Button("拍照", systemImage: "camera") { showsCamera = true }
                    }
                    PhotosPicker(selection: $picked, matching: .images) {
                        Label("从相册选", systemImage: "photo.on.rectangle")
                    }
                } footer: {
                    Text("照片只存在这部手机上，生成纪要时不会发送。")
                }
            }
            .navigationTitle("记一笔")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("取消") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("保存") {
                        if onSave(text, photo) { dismiss() }
                    }
                    .disabled(text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && photo == nil)
                }
            }
            .onChange(of: picked) { _, item in
                guard let item else { return }
                Task {
                    if let data = try? await item.loadTransferable(type: Data.self) {
                        photo = NotePhoto.jpeg(data)
                    }
                    picked = nil
                }
            }
            .fullScreenCover(isPresented: $showsCamera) {
                CameraPicker { data in photo = NotePhoto.jpeg(data) }
                    .ignoresSafeArea()
            }
            .onAppear { focused = true }
        }
    }
}

/// Photos are kept as JPEG at most 2048 px on the long side, so a note stays small.
enum NotePhoto {
    static let maxSide: CGFloat = 2048

    static func jpeg(_ data: Data) -> Data? {
        guard let image = UIImage(data: data) else { return nil }
        let longest = max(image.size.width, image.size.height)
        let scale = longest > maxSide ? maxSide / longest : 1
        let size = CGSize(width: image.size.width * scale, height: image.size.height * scale)
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        let resized = UIGraphicsImageRenderer(size: size, format: format).image { _ in
            image.draw(in: CGRect(origin: .zero, size: size))
        }
        return resized.jpegData(compressionQuality: 0.75)
    }
}

/// The system camera, for one photo.
private struct CameraPicker: UIViewControllerRepresentable {
    let onPhoto: (Data) -> Void
    @Environment(\.dismiss) private var dismiss

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeUIViewController(context: Context) -> UIImagePickerController {
        let picker = UIImagePickerController()
        picker.sourceType = .camera
        picker.delegate = context.coordinator
        return picker
    }

    func updateUIViewController(_ controller: UIImagePickerController, context: Context) {}

    @MainActor
    final class Coordinator: NSObject, UIImagePickerControllerDelegate, UINavigationControllerDelegate {
        let parent: CameraPicker

        init(_ parent: CameraPicker) { self.parent = parent }

        func imagePickerController(_ picker: UIImagePickerController,
                                   didFinishPickingMediaWithInfo info: [UIImagePickerController.InfoKey: Any]) {
            if let image = info[.originalImage] as? UIImage, let data = image.jpegData(compressionQuality: 0.9) {
                parent.onPhoto(data)
            }
            parent.dismiss()
        }

        func imagePickerControllerDidCancel(_ picker: UIImagePickerController) {
            parent.dismiss()
        }
    }
}

/// 「记一笔」 on the dark recording pages, with the number of notes so far.
struct StageNoteButton: View {
    let count: Int
    let disabled: Bool
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Label(count == 0 ? "记一笔" : "记一笔 · \(count)", systemImage: "square.and.pencil")
                .font(.subheadline.weight(.medium))
                .monospacedDigit()
                .padding(.horizontal, 16)
                .padding(.vertical, 10)
                .background(Capsule().fill(Theme.onDark.opacity(0.14)))
                .foregroundStyle(Theme.onDark)
        }
        .buttonStyle(.pressable)
        .disabled(disabled)
        .opacity(disabled ? 0.4 : 1)
        .accessibilityLabel(count == 0 ? "记一笔" : "记一笔，已记 \(count) 条")
    }
}
