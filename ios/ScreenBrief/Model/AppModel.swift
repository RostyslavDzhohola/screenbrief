import AVFoundation
import Observation
import Photos
import Speech
import SwiftUI
import UIKit

/// What the share sheet hands to T3 Code in one go: the brief, and the video or its parts.
struct Outgoing: Identifiable {
    let id = UUID()
    var text: String
    var movies: [URL]
    /// Holds `movies`, and nothing of any other send: it is deleted when the sheet closes.
    var directory: URL

    /// T3 Code's share extension is offered for at most this many videos at a time.
    static let maxMovies = 8
}

/// The app's state: recordings found in Photos are copied into `Documents/Recordings/` (where the
/// Mac pulls them from), thumbnailed and transcribed on the phone, one at a time. One that is too
/// large to attach is also split into parts that fit, saved to Photos.
@MainActor @Observable
final class AppModel {
    private(set) var recordings: [Recording] = []
    private(set) var photosStatus: PHAuthorizationStatus = PHPhotoLibrary.authorizationStatus(for: .readWrite)
    private(set) var speechStatus: SFSpeechRecognizerAuthorizationStatus = SFSpeechRecognizer.authorizationStatus()
    private(set) var diagnostics: BroadcastDiagnostics?
    private(set) var importing: Set<String> = []
    /// The Photos assets being copied right now: a picked video may also be one `refresh` found.
    private var importingAssets: Set<String> = []
    private(set) var lastError: String?
    /// The screen is being recorded or broadcast right now.
    private(set) var isCapturing = false
    /// When the current screen capture started (as seen by the app), nil when not capturing.
    private(set) var captureStartedAt: Date?

    let files: RecordingFiles
    private var refreshing = false
    private var transcribeQueue: [String] = []
    private var transcribing = false
    private var splitQueue: [String] = []
    private var splitting = false
    private var splittingID: String?
    /// The split of `splittingID`, so that deleting that recording can stop it.
    private var splitTask: Task<Int, Error>?
    private var started = false

    /// The transcription itself and its time limit; injectable for tests.
    private let transcribe: Transcriber.Work
    private let transcriptionDeadline: (_ durationSec: Double) -> TimeInterval
    /// Splitting a movie into parts, and saving one part to Photos; injectable for tests.
    private let split: MovieSplitter.Work
    private let savePart: MovieSplitter.Save
    /// Whether a part saved earlier (by its Photos identifier) is still in Photos.
    private let partStillInPhotos: (String) -> Bool
    private let splitDeadline: (_ durationSec: Double) -> TimeInterval

    init(files: RecordingFiles = .standard,
         transcribe: @escaping Transcriber.Work = { try await Transcriber.transcribe(movie: $0, workDirectory: $1) },
         transcriptionDeadline: @escaping (_ durationSec: Double) -> TimeInterval = Transcriber.deadline(forDuration:),
         split: @escaping MovieSplitter.Work = { try await MovieSplitter.split(movie: $0, id: $1, into: $2) },
         savePart: @escaping MovieSplitter.Save = { try RecordingAlbum.save(movie: $0, fileName: $1, creationDate: $2) },
         partStillInPhotos: @escaping (String) -> Bool = RecordingAlbum.stillHas(localIdentifier:),
         splitDeadline: @escaping (_ durationSec: Double) -> TimeInterval = MovieSplitter.deadline(forDuration:)) {
        self.files = files
        self.transcribe = transcribe
        self.transcriptionDeadline = transcriptionDeadline
        self.split = split
        self.savePart = savePart
        self.partStillInPhotos = partStillInPhotos
        self.splitDeadline = splitDeadline
    }

    var canReadPhotos: Bool { RecordingAlbum.canAdd(photosStatus) }

    func start() async {
        guard !started else { return }
        started = true
        loadSaved()
        NotificationCenter.default.addObserver(forName: UIScreen.capturedDidChangeNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.updateCapture()
                Task { await self?.refresh() }
            }
        }
        BroadcastFinishedObserver.install { [weak self] in Task { @MainActor in await self?.refresh() } }

        if photosStatus == .notDetermined {
            photosStatus = await PHPhotoLibrary.requestAuthorization(for: .readWrite)
        }
        if canReadPhotos { try? RecordingAlbum.ensureAlbum() }
        if speechStatus == .notDetermined {
            speechStatus = await Transcriber.requestAuthorization()
        }
        resumeUnfinished()
        await refresh()
    }

    /// Queues what a previous launch left half done: transcripts, and the parts of recordings
    /// too large to attach (but not of one whose split has failed too often to try again: that
    /// one waits for `retrySplit`).
    func resumeUnfinished() {
        for r in recordings where r.transcriptStatus == .pending || r.transcriptStatus == .running { enqueueTranscription(r.id) }
        for r in recordings where r.resumesParts { enqueueSplit(r.id) }
    }

    /// The recordings already on disk, after clearing out what earlier launches left behind.
    func loadSaved() {
        files.prepare()
        files.removeLeftoverMarkImages()
        files.removeStalePartials()
        files.removeLeftoverParts()
        files.emptyOutbox()
        recordings = files.loadAll()
    }

    func refresh() async {
        photosStatus = PHPhotoLibrary.authorizationStatus(for: .readWrite)
        updateCapture()
        guard canReadPhotos, !refreshing else { return }
        refreshing = true
        defer { refreshing = false }
        let known = Set(recordings.map(\.assetId)).union(files.dismissed())
        for candidate in PhotoSource.candidates() where !known.contains(candidate.asset.localIdentifier) {
            await importRecording(candidate)
        }
    }

    /// Recording state comes from the extension's heartbeat in the shared Keychain, not from
    /// `UIScreen.isCaptured` (which is also true for AirPlay mirroring and Xcode's screen capture).
    private func updateCapture() {
        let d = BroadcastDiagnostics.load()
        diagnostics = d
        let recording = d?.isRecording() ?? false
        let wasRecording = captureStartedAt != nil
        captureStartedAt = recording ? d?.startedAt : nil
        isCapturing = recording
        if wasRecording, !recording { Task { await refresh() } }
    }

    /// Polls the heartbeat while the app is in front (one small Keychain read a second).
    func runCapturePolling() async {
        while !Task.isCancelled {
            updateCapture()
            try? await Task.sleep(nanoseconds: 1_000_000_000)
        }
    }

    /// Adds a video the user picked in Photos, of any age and from any app, and returns its
    /// recording's id. One that is already listed is not copied again.
    func addFromPhotos(_ assetID: String) async -> String? {
        lastError = nil
        func listed() -> String? { recordings.first { $0.assetId == assetID }?.id }
        if let id = listed() { return id }
        guard let candidate = PhotoSource.candidate(localIdentifier: assetID) else {
            // The picker shows the whole library even when the app may only read some of it.
            lastError = photosStatus == .limited
                ? "ScreenBrief can only read the photos you selected for it. Give it full access in Settings to add that video."
                : "That video could not be read from Photos."
            return nil
        }
        guard !RecordingAlbum.isPart(fileName: candidate.fileName) else {
            lastError = "That video is one part of a longer recording. Pick the full one."
            return nil
        }
        while importingAssets.contains(assetID) { try? await Task.sleep(nanoseconds: 100_000_000) }
        if listed() == nil { await importRecording(candidate) }
        return listed()
    }

    private func importRecording(_ c: PhotoSource.Candidate) async {
        let assetID = c.asset.localIdentifier
        guard !recordings.contains(where: { $0.assetId == assetID }), importingAssets.insert(assetID).inserted else { return }
        defer { importingAssets.remove(assetID) }
        let created = c.asset.creationDate ?? Date()
        let taken = Set(recordings.map(\.id)).union(importing)
        let base = Self.recordingID(fileName: c.fileName, created: created)
        let id = RecordingID.unique(base, taken: taken)
        let ext = ["mov", "mp4", "m4v"].contains((c.fileName as NSString).pathExtension.lowercased())
            ? (c.fileName as NSString).pathExtension.lowercased() : "mov"
        var r = Recording(id: id, startedAt: created, durationSec: c.asset.duration, device: DeviceInfo.current,
                          hasMicAudio: nil, transcript: nil, file: "\(id).\(ext)", source: c.source,
                          assetId: c.asset.localIdentifier, sizeBytes: 0, transcriptStatus: .pending)
        importing.insert(id)
        defer { importing.remove(id) }
        do {
            try await PhotoSource.export(c.asset, to: files.movie(r))
            r.sizeBytes = BroadcastRecorder.fileSize(files.movie(r))
            let asset = AVURLAsset(url: files.movie(r))
            if let duration = try? await asset.load(.duration), duration.seconds.isFinite, duration.seconds > 0 {
                r.durationSec = duration.seconds
            }
            if (try? await asset.loadTracks(withMediaType: .audio))?.isEmpty ?? false {
                r.hasMicAudio = false
            }
            try files.save(r)
        } catch {
            lastError = "Couldn't copy a recording from Photos: \(error.localizedDescription)"
            files.delete(r)
            return
        }
        await Thumbnailer.make(movie: files.movie(r), to: files.thumbnail(r.id))
        insert(r)
        enqueueTranscription(r.id)
        enqueueSplit(r.id)
    }

    /// The extension's own id (from "ScreenBrief-<id>.mov"), otherwise one from the creation time.
    /// A part's name ("ScreenBrief-<id>-part2of3.mov") is never read as an id.
    static func recordingID(fileName: String, created: Date) -> String {
        let stem = (fileName as NSString).deletingPathExtension
        if stem.hasPrefix(RecordingAlbum.filePrefix), !RecordingAlbum.isPart(fileName: fileName) {
            let id = String(stem.dropFirst(RecordingAlbum.filePrefix.count)).lowercased()
            if RecordingID.isValid(id), id.count >= 3 { return id }
        }
        return RecordingID.make(for: created)
    }

    private func insert(_ r: Recording) {
        recordings.removeAll { $0.id == r.id }
        recordings.append(r)
        recordings.sort { $0.id > $1.id }
    }

    private func update(_ id: String, _ change: (inout Recording) -> Void) {
        guard let i = recordings.firstIndex(where: { $0.id == id }) else { return }
        change(&recordings[i])
        try? files.save(recordings[i])
    }

    // MARK: Transcription

    func enqueueTranscription(_ id: String) {
        guard !transcribeQueue.contains(id) else { return }
        transcribeQueue.append(id)
        guard !transcribing else { return }
        transcribing = true
        Task { await drainTranscriptions() }
    }

    private func drainTranscriptions() async {
        while !transcribeQueue.isEmpty {
            let id = transcribeQueue.removeFirst()
            guard let r = recordings.first(where: { $0.id == id }) else { continue }
            if r.hasMicAudio == false {
                update(id) { $0.transcriptStatus = .done; $0.transcript = [] }
                continue
            }
            update(id) { $0.transcriptStatus = .running }
            let movie = files.movie(r)
            let work = files.work
            let began = Date()
            let transcribe = transcribe
            do {
                // Bounded: a transcription that never completes must not hold up the ones behind it.
                let result = try await Deadline.run(seconds: transcriptionDeadline(r.durationSec), priority: .utility) {
                    try await transcribe(movie, work)
                }
                update(id) {
                    $0.transcript = result.phrases
                    $0.hasMicAudio = !result.noVoice
                    $0.peakAudioLevel = result.peakLevel
                    $0.transcriptStatus = .done
                    $0.transcribeSec = (Date().timeIntervalSince(began) * 10).rounded() / 10
                    $0.transcriptNote = result.noVoice ? nil : "on-device (\(result.engine), took \(Format.spokenLength(Date().timeIntervalSince(began))))"
                }
            } catch is Deadline.TimedOut {
                update(id) {
                    $0.transcriptStatus = .failed
                    $0.transcriptNote = Transcriber.timedOutNote
                }
            } catch {
                update(id) {
                    $0.transcriptStatus = .failed
                    $0.transcriptNote = error.localizedDescription
                }
            }
        }
        transcribing = false
    }

    // MARK: Parts

    /// Queues a too-large recording to be split into parts that fit T3 Code's limit. Nothing
    /// happens for one that fits, or whose parts are already in Photos.
    func enqueueSplit(_ id: String) {
        guard let r = recordings.first(where: { $0.id == id }), r.needsParts,
              id != splittingID, !splitQueue.contains(id) else { return }
        update(id) { $0.partsStatus = .pending; $0.partCount = nil; $0.partsNote = nil }
        splitQueue.append(id)
        guard !splitting else { return }
        splitting = true
        Task { await drainSplits() }
    }

    /// One recording at a time, off the main thread, next to (not behind) transcription.
    private func drainSplits() async {
        while !splitQueue.isEmpty {
            let id = splitQueue.removeFirst()
            guard let r = recordings.first(where: { $0.id == id }), r.needsParts else { continue }
            splittingID = id
            update(id) { $0.partsStatus = .running; $0.partsAttempts = ($0.partsAttempts ?? 0) + 1 }
            let movie = files.movie(r)
            let directory = files.parts.appendingPathComponent(id, isDirectory: true)
            let startedAt = r.startedAt
            let split = split
            let savePart = savePart
            let work = Task.detached(priority: .utility) { [weak self] () -> Int in
                // Saved or not, the part files go: Photos has its own copies.
                defer { try? FileManager.default.removeItem(at: directory) }
                let parts = try await split(movie, id, directory)
                guard parts.count >= 2 else { throw WriterError("The video was not split into parts.") }
                // An earlier attempt may have got some of them into Photos before it failed.
                let inPhotos = await self?.partsInPhotos(id, of: parts.count) ?? []
                for (i, part) in parts.enumerated() where !inPhotos.contains(i + 1) {
                    // Cancelled (the recording was deleted, or the split ran out of time): the
                    // parts not yet in Photos stay out of it.
                    try Task.checkCancellation()
                    // Each part's date is its place in the recording, so Photos sorts them in order.
                    let saved = try savePart(part.url, part.url.lastPathComponent, startedAt.addingTimeInterval(part.offsetSec))
                    // Remembered at once: the app may be closed before the next part is saved.
                    await self?.rememberPartInPhotos(id, part: i + 1, of: parts.count, asset: saved.localIdentifier)
                }
                return parts.count
            }
            splitTask = work
            // A recording deleted meanwhile is no longer in `recordings`: `update` leaves it gone.
            do {
                // Bounded: a split that never completes must not hold up the ones behind it.
                let count = try await Deadline.run(seconds: splitDeadline(r.durationSec), priority: .utility) { try await work.value }
                update(id) { $0.partsStatus = .done; $0.partCount = count; $0.partsNote = nil; $0.partsInPhotos = nil }
            } catch is Deadline.TimedOut {
                work.cancel()
                update(id) { $0.partsStatus = .failed; $0.partCount = nil; $0.partsNote = MovieSplitter.timedOutNote }
            } catch {
                update(id) { $0.partsStatus = .failed; $0.partCount = nil; $0.partsNote = error.localizedDescription }
            }
            splittingID = nil
            splitTask = nil
        }
        splitting = false
    }

    /// The parts of `id` that an earlier attempt saved to Photos and that are still there, when
    /// that attempt also made `count` parts. Parts of a split into another number are cut
    /// elsewhere: they are forgotten (and stay in Photos: deleting them would put a system dialog
    /// in front of the user), and every part is saved. A part the user has deleted from Photos
    /// since is forgotten too, and saved again.
    private func partsInPhotos(_ id: String, of count: Int) -> Set<Int> {
        guard let known = recordings.first(where: { $0.id == id })?.partsInPhotos else { return [] }
        guard known.of == count else {
            update(id) { $0.partsInPhotos = nil }
            return []
        }
        let there = known.parts.filter { part in
            guard let asset = known.assets?[String(part)] else { return true }
            return partStillInPhotos(asset)
        }
        if there.count != known.parts.count {
            update(id) {
                $0.partsInPhotos = PartsInPhotos(of: count, parts: there,
                                                 assets: known.assets?.filter { there.contains(Int($0.key) ?? 0) })
            }
        }
        return Set(there)
    }

    private func rememberPartInPhotos(_ id: String, part: Int, of count: Int, asset: String) {
        update(id) {
            let known = $0.partsInPhotos?.of == count ? $0.partsInPhotos : nil
            var parts = known?.parts ?? []
            var assets = known?.assets ?? [:]
            if !parts.contains(part) { parts.append(part) }
            assets[String(part)] = asset
            $0.partsInPhotos = PartsInPhotos(of: count, parts: parts.sorted(), assets: assets)
        }
    }

    /// The user asks for the parts again after a split that failed (having freed space, say).
    /// The attempts are counted from the start again, so launches try too.
    func retrySplit(_ id: String) {
        guard let r = recordings.first(where: { $0.id == id }), r.partsFailed else { return }
        update(id) { $0.partsAttempts = nil }
        enqueueSplit(id)
    }

    // MARK: Actions

    /// The brief and the video, ready for the share sheet: the pasteboard cannot carry both into
    /// T3 Code (its composer takes the text and leaves the file), its share extension can. A
    /// recording over the limit is split here and now, so this does not wait for Photos.
    func prepareToSend(_ id: String) async throws -> Outgoing {
        guard let r = recordings.first(where: { $0.id == id }) else { throw WriterError("This recording was deleted.") }
        let movie = files.movie(r)
        let directory = files.outbox.appendingPathComponent(UUID().uuidString, isDirectory: true)
        guard r.isTooLargeToAttach else {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            let title = "\(RecordingAlbum.filePrefix)\(r.id)"
            var named = directory.appendingPathComponent("\(title).mov")
            if r.source == "screenbrief" {
                // A second link to the same file, not a second copy.
                named = directory.appendingPathComponent("\(RecordingAlbum.filePrefix)\(r.file)")
                try FileManager.default.linkItem(at: movie, to: named)
            } else {
                // Made by another recorder, so it lacks the title the Mac knows it by.
                try await MovieWriter.copy(movie, to: named, title: title)
            }
            return Outgoing(text: Brief.text(for: r), movies: [named], directory: directory)
        }
        let split = split
        let parts: [MovieSplitter.Part]
        do {
            parts = try await Deadline.run(seconds: splitDeadline(r.durationSec), priority: .userInitiated) { try await split(movie, id, directory) }
        } catch is Deadline.TimedOut {
            throw WriterError(MovieSplitter.timedOutNote)
        }
        guard parts.count >= 2 else { throw WriterError("The video was not split into parts.") }
        guard parts.count <= Outgoing.maxMovies else {
            try? FileManager.default.removeItem(at: directory)
            throw WriterError("This recording makes \(parts.count) parts and T3 Code takes \(Outgoing.maxMovies) at a time. Copy the text instead, and attach the parts from Photos.")
        }
        // Its transcript may have finished while it was being split.
        let now = recordings.first { $0.id == id } ?? r
        return Outgoing(text: Brief.text(for: now, parts: parts.count), movies: parts.map(\.url), directory: directory)
    }

    func copyBrief(_ r: Recording) {
        UIPasteboard.general.string = Brief.text(for: r)
    }

    func delete(_ r: Recording) {
        // Its parts are being made: stop, so that no more of them are saved to Photos.
        if splittingID == r.id { splitTask?.cancel() }
        files.delete(r)
        var dismissed = files.dismissed()
        dismissed.insert(r.assetId)
        files.setDismissed(dismissed)
        recordings.removeAll { $0.id == r.id }
        transcribeQueue.removeAll { $0 == r.id }
        splitQueue.removeAll { $0 == r.id }
    }

    func thumbnail(_ r: Recording) -> UIImage? {
        UIImage(contentsOfFile: files.thumbnail(r.id).path)
    }
}

/// Forwards the extension's "broadcast finished" Darwin notification to a closure.
enum BroadcastFinishedObserver {
    nonisolated(unsafe) private static var handler: (() -> Void)?

    static func install(_ handler: @escaping () -> Void) {
        let first = self.handler == nil
        self.handler = handler
        guard first else { return }
        CFNotificationCenterAddObserver(
            CFNotificationCenterGetDarwinNotifyCenter(), nil,
            { _, _, _, _, _ in DispatchQueue.main.async { BroadcastFinishedObserver.handler?() } },
            SharedSignals.broadcastFinished as CFString, nil, .deliverImmediately)
    }
}
