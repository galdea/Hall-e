import AppKit
import ImageIO
import QuickLook
import SwiftUI
import UniformTypeIdentifiers

/// "Fotos" on a meeting (ADR 0012, P1): the pages of handwriting someone
/// photographed on their phone while this Mac was recording the call.
///
/// Uploads do not take the model's `busy` lock. It disables every account
/// control and skips background synchronisation, which is tolerable for a small
/// JSON call and not for several megabytes over a hotel connection.
@MainActor
struct AccountMeetingPhotoStrip: View {
    let meeting: AccountMeeting
    @State private var model = AccountAgendaModel.shared
    @State private var files: [String: URL] = [:]
    /// Decoded once, at the size the strip draws. `NSImage(contentsOf:)` in a
    /// view's body would decode a full-size photo on every render — and the
    /// hover state re-renders the strip on every mouse move.
    @State private var thumbnails: [String: Image] = [:]
    @State private var working = false
    @State private var failure: String?
    @State private var deleting: AccountMeetingPhoto?
    @State private var preview: URL?
    @State private var hovering: String?

    private func t(_ en: String, _ es: String) -> String { PublicUICopy.text(en, es) }

    private var photos: [AccountMeetingPhoto] { meeting.attachedPhotos }
    /// Read from observable model state, never from disk: this is evaluated on
    /// every render of every meeting row.
    private var queue: [PendingMeetingPhoto] {
        model.pendingPhotos.filter { $0.meetingId == meeting.id }
    }
    /// Queued uploads count: the cap is what the meeting will hold, not what it
    /// holds this second.
    private var isFull: Bool { photos.count + queue.count >= AccountMeetingPhotoLimits.perMeeting }
    private var full: String {
        t("A meeting holds up to \(AccountMeetingPhotoLimits.perMeeting) photos.",
          "Una reunión admite hasta \(AccountMeetingPhotoLimits.perMeeting) fotos.")
    }

    var body: some View {
        if model.features.meetingPhotos, model.account != nil {
            VStack(alignment: .leading, spacing: 6) {
                HStack {
                    Label(t("Photos", "Fotos"), systemImage: "photo.on.rectangle")
                        .font(.callout)
                    if !photos.isEmpty || !queue.isEmpty {
                        Text("\(photos.count + queue.count)").font(.caption).foregroundStyle(.secondary)
                    }
                    Spacer()
                    if working { ProgressView().controlSize(.small) }
                    Button(t("Add photos", "Agregar fotos")) { choose() }
                        .disabled(working || isFull)
                        .accessibilityIdentifier("meetingPhotos.add.\(meeting.id)")
                        .accessibilityLabel(t("Add photos to this meeting", "Agregar fotos a esta reunión"))
                }
                if isFull {
                    Text(full).font(.caption).foregroundStyle(.secondary)
                }
                if photos.isEmpty && queue.isEmpty {
                    Text(t("Drag photos here, or use Add photos.",
                           "Arrastra fotos aquí o usa Agregar fotos."))
                        .font(.caption).foregroundStyle(.secondary)
                } else {
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 8) {
                            ForEach(Array(photos.enumerated()), id: \.element.id) { index, photo in
                                thumbnail(photo, number: index + 1)
                            }
                            ForEach(queue) { pending in waiting(pending) }
                        }.padding(.vertical, 2)
                    }.frame(height: 80)
                }
                if let failure { Text(failure).font(.caption).foregroundStyle(.orange).lineLimit(2) }
            }
            .onDrop(of: [.fileURL], isTargeted: nil) { providers in
                load(providers)
                return true
            }
            // Anything left over from a failed upload, or from a quit while one
            // was in flight, goes out now rather than waiting for another drop.
            .task(id: meeting.id) { await model.drainPendingPhotos() }
            .quickLookPreview($preview)
            .confirmationDialog(t("Delete this photo?", "¿Eliminar esta foto?"),
                                isPresented: Binding(get: { deleting != nil }, set: { if !$0 { deleting = nil } }),
                                titleVisibility: .visible) {
                Button(t("Delete", "Eliminar"), role: .destructive) {
                    if let photo = deleting { delete(photo) }
                    deleting = nil
                }
                Button(t("Cancel", "Cancelar"), role: .cancel) { deleting = nil }
            } message: {
                Text(t("The photo is removed from the meeting on every device. This cannot be undone.",
                       "La foto se elimina de la reunión en todos los dispositivos. No se puede deshacer."))
            }
        }
    }

    @ViewBuilder private func thumbnail(_ photo: AccountMeetingPhoto, number: Int) -> some View {
        let file = files[photo.id]
        Button {
            if let file { preview = file }
        } label: {
            ZStack {
                RoundedRectangle(cornerRadius: 6).fill(.quaternary)
                if let thumbnail = thumbnails[photo.id] {
                    thumbnail.resizable().scaledToFill()
                        .clipShape(RoundedRectangle(cornerRadius: 6))
                } else {
                    Image(systemName: "photo").foregroundStyle(.secondary)
                }
            }
            .frame(width: 92, height: 72).clipped()
        }
        .buttonStyle(.plain)
        .disabled(file == nil)
        .accessibilityLabel(t("Photo \(number) of \(photos.count) — open it",
                              "Foto \(number) de \(photos.count): abrirla"))
        // A context menu is not a control a keyboard or VoiceOver user can
        // find, so deleting is also an accessibility action and an overlay
        // button that appears on hover.
        .accessibilityAction(named: t("Delete photo", "Eliminar foto")) { deleting = photo }
        .contextMenu {
            Button(t("Delete photo…", "Eliminar foto…"), role: .destructive) { deleting = photo }
        }
        .overlay(alignment: .topTrailing) {
            Button { deleting = photo } label: {
                Image(systemName: "xmark.circle.fill").imageScale(.small)
            }
            .buttonStyle(.plain).padding(2).opacity(hovering == photo.id ? 1 : 0)
            .accessibilityLabel(t("Delete photo \(number)", "Eliminar la foto \(number)"))
        }
        .onHover { inside in hovering = inside ? photo.id : (hovering == photo.id ? nil : hovering) }
        // Fetched when the thumbnail appears, not when the meeting renders: an
        // agenda draws every meeting, and a meeting can hold fifty of these.
        .task(id: photo.id) {
            guard files[photo.id] == nil else { return }
            guard let file = try? await model.meetingPhotoFile(meetingId: meeting.id, photo: photo) else { return }
            files[photo.id] = file
            if let small = await Task.detached(priority: .utility, operation: {
                Self.thumbnail(of: file)
            }).value {
                thumbnails[photo.id] = Image(nsImage: small)
            }
        }
    }

    /// A photo chosen but not yet accepted. It is still a photo of this
    /// meeting, so it occupies a slot in the strip rather than a counter — and
    /// a failed one says so and offers both ways out.
    @ViewBuilder private func waiting(_ pending: PendingMeetingPhoto) -> some View {
        VStack(spacing: 2) {
            if pending.lastError == nil {
                ProgressView().controlSize(.small)
                Text(t("Uploading", "Subiendo")).font(.caption2).foregroundStyle(.secondary)
            } else {
                Image(systemName: "exclamationmark.arrow.trianglehead.2.clockwise.rotate.90")
                    .foregroundStyle(.orange)
                HStack(spacing: 4) {
                    Button(t("Retry", "Reintentar")) { retry(pending) }.controlSize(.mini)
                    Button(t("Discard", "Descartar"), role: .destructive) { discard(pending) }.controlSize(.mini)
                }
            }
        }
        .frame(width: 92, height: 72)
        .background(RoundedRectangle(cornerRadius: 6).fill(.quaternary))
        .accessibilityElement(children: .contain)
        .accessibilityLabel(pending.lastError == nil
            ? t("\(pending.fileName) is uploading", "\(pending.fileName) se está subiendo")
            : t("\(pending.fileName) could not be uploaded", "No se pudo subir \(pending.fileName)"))
    }

    private func retry(_ pending: PendingMeetingPhoto) {
        working = true
        Task {
            do {
                try await model.withPhotoUploadSlot(pending.id) {
                    try await model.uploadPendingPhoto(pending)
                }
                failure = nil
            } catch { failure = error.localizedDescription }
            model.reloadPendingPhotos()
            working = false
            await model.run { try await model.synchronize() }
        }
    }

    private func discard(_ pending: PendingMeetingPhoto) {
        model.discardPendingPhoto(pending.id)
        failure = nil
    }

    /// A downsampled copy for the strip. ImageIO decodes straight to the size
    /// wanted rather than decoding four megapixels and throwing most away.
    nonisolated private static func thumbnail(of file: URL) -> NSImage? {
        guard let source = CGImageSourceCreateWithURL(file as CFURL, nil),
              let image = CGImageSourceCreateThumbnailAtIndex(source, 0, [
                  kCGImageSourceCreateThumbnailFromImageAlways: true,
                  kCGImageSourceCreateThumbnailWithTransform: true,
                  kCGImageSourceThumbnailMaxPixelSize: 256,
              ] as CFDictionary) else { return nil }
        return NSImage(cgImage: image, size: NSSize(width: image.width, height: image.height))
    }

    private func choose() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.jpeg, .png, .heic, .heif, .image]
        panel.allowsMultipleSelection = true
        panel.canChooseDirectories = false
        panel.message = t("Choose photos to attach to this meeting",
                          "Elige las fotos para adjuntar a esta reunión")
        guard panel.runModal() == .OK else { return }
        attach(panel.urls)
    }

    private func load(_ providers: [NSItemProvider]) {
        Task {
            var urls: [URL] = []
            for provider in providers {
                guard let item = try? await provider.loadItem(forTypeIdentifier: UTType.fileURL.identifier)
                else { continue }
                // A provider may hand back either shape, and a drop cannot be
                // exercised in a test, so both are accepted.
                if let url = item as? URL { urls.append(url) }
                else if let data = item as? Data, let url = URL(dataRepresentation: data, relativeTo: nil) {
                    urls.append(url)
                }
            }
            attach(urls)
        }
    }

    private func attach(_ urls: [URL]) {
        guard !urls.isEmpty else { return }
        // Only the wording is decided here. The cap itself is counted by
        // `queueMeetingPhoto`, on the main actor, one photo at a time: these
        // files are encoded off the main actor, so two drops arriving together
        // would both read the same room if this number were the one enforced.
        let room = AccountMeetingPhotoLimits.perMeeting - (photos.count + queue.count)
        guard room > 0 else {
            failure = full
            return
        }
        working = true
        failure = urls.count > room
            ? t("Only \(room) more photos fit in this meeting.",
                "Solo caben \(room) fotos más en esta reunión.")
            : nil
        Task {
            for url in urls {
                do {
                    // Encoding decodes a full-size photo; off the main actor so
                    // a burst of them does not stall the window.
                    let encoded = try await Task.detached(priority: .userInitiated) {
                        try MeetingPhotoEncoder.encode(fileAt: url)
                    }.value
                    let pending = try model.queueMeetingPhoto(encoded, meetingId: meeting.id,
                                                              fileName: url.lastPathComponent)
                    try await model.withPhotoUploadSlot(pending.id) {
                        try await model.uploadPendingPhoto(pending)
                    }
                } catch let AccountAgendaError.response(status, code)
                            where status == 409 && code == "photo_limit" {
                    // The meeting filled up while these were being encoded —
                    // here or on another device. Nothing after this one fits.
                    failure = full
                    break
                } catch {
                    failure = error.localizedDescription
                }
            }
            working = false
            // The list of photos comes from `GET meetings`, so the strip is
            // refreshed by syncing rather than by editing the cache here.
            await model.run { try await model.synchronize() }
        }
    }

    private func delete(_ photo: AccountMeetingPhoto) {
        working = true
        Task {
            do {
                try await model.deleteMeetingPhoto(meetingId: meeting.id, photo: photo)
                files[photo.id] = nil
                thumbnails[photo.id] = nil
                failure = nil
            } catch {
                failure = error.localizedDescription
            }
            working = false
            await model.run { try await model.synchronize() }
        }
    }
}
