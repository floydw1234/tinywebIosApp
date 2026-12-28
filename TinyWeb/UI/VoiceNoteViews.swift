import AVFoundation
import Foundation
import SwiftUI

/// An offer to leave a voice note, raised when my outgoing call
/// never connected. Identified by the call it belongs to.
public struct VoiceNoteOffer: Identifiable, Equatable {
    public let callIdHex: String
    public let partnerHex: String
    public var id: String { callIdHex }

    public init(callIdHex: String, partnerHex: String) {
        self.callIdHex = callIdHex
        self.partnerHex = partnerHex
    }
}

/// Plays one fetched voice-note blob at a time. Playback uses
/// the app's own audio session activation — it only ever runs
/// outside a call (in the chat with a person), so it never fights the
/// system call layer, which owns activation during calls.
public final class VoiceNotePlayer: NSObject, ObservableObject, AVAudioPlayerDelegate {
    @Published public private(set) var playingCallId: String?
    private var player: AVAudioPlayer?

    public override init() { super.init() }

    public func play(data: Data, callId: String) {
        stop()
        do {
            try AVAudioSession.sharedInstance().setCategory(.playback)
            try AVAudioSession.sharedInstance().setActive(true)
            let p = try AVAudioPlayer(data: data)
            p.delegate = self
            player = p
            playingCallId = callId
            p.play()
        } catch {
            playingCallId = nil
        }
    }

    public func stop() {
        player?.stop()
        player = nil
        if playingCallId != nil { playingCallId = nil }
        try? AVAudioSession.sharedInstance().setActive(false, options: [.notifyOthersOnDeactivation])
    }

    public func audioPlayerDidFinishPlaying(_ player: AVAudioPlayer, successfully flag: Bool) {
        self.player = nil
        playingCallId = nil
        try? AVAudioSession.sharedInstance().setActive(false, options: [.notifyOthersOnDeactivation])
    }
}

/// Records one voice note to a temporary .m4a (AAC) file:
/// record, stop, preview, re-record. Nothing leaves the phone
/// until the sheet's Send uploads it as a blob.
final class VoiceNoteRecorder: NSObject, ObservableObject {
    @Published var isRecording = false
    @Published var elapsed: TimeInterval = 0
    @Published var recordedURL: URL?
    @Published var duration: TimeInterval = 0
    @Published var isPlayingPreview = false

    private var recorder: AVAudioRecorder?
    private var timer: Timer?
    private var previewPlayer: AVAudioPlayer?

    func start() {
        AVAudioSession.sharedInstance().requestRecordPermission { [weak self] granted in
            DispatchQueue.main.async {
                guard let self, granted else { return }
                self.beginRecording()
            }
        }
    }

    private func beginRecording() {
        do {
            let session = AVAudioSession.sharedInstance()
            try session.setCategory(.playAndRecord, mode: .default)
            try session.setActive(true)
            let url = FileManager.default.temporaryDirectory
                .appendingPathComponent("voice-note-\(UUID().uuidString).m4a")
            let settings: [String: Any] = [
                AVFormatIDKey: Int(kAudioFormatMPEG4AAC),
                AVSampleRateKey: 44100,
                AVNumberOfChannelsKey: 1,
                AVEncoderAudioQualityKey: AVAudioQuality.medium.rawValue,
            ]
            let rec = try AVAudioRecorder(url: url, settings: settings)
            rec.record()
            recorder = rec
            recordedURL = nil
            duration = 0
            elapsed = 0
            isRecording = true
            timer = Timer.scheduledTimer(withTimeInterval: 0.2, repeats: true) { [weak self] _ in
                guard let self, let rec = self.recorder else { return }
                self.elapsed = rec.currentTime
            }
        } catch {
            isRecording = false
        }
    }

    func stopRecording() {
        guard let rec = recorder else { return }
        duration = rec.currentTime
        let url = rec.url
        rec.stop()
        recorder = nil
        timer?.invalidate()
        timer = nil
        isRecording = false
        recordedURL = url
        try? AVAudioSession.sharedInstance().setActive(false, options: [.notifyOthersOnDeactivation])
    }

    func togglePreview() {
        if isPlayingPreview {
            previewPlayer?.stop()
            previewPlayer = nil
            isPlayingPreview = false
            return
        }
        guard let url = recordedURL else { return }
        do {
            try AVAudioSession.sharedInstance().setCategory(.playback)
            try AVAudioSession.sharedInstance().setActive(true)
            let p = try AVAudioPlayer(contentsOf: url)
            previewPlayer = p
            isPlayingPreview = true
            p.play()
        } catch {
            isPlayingPreview = false
        }
    }

    func discard() {
        if isRecording { stopRecording() }
        previewPlayer?.stop()
        previewPlayer = nil
        isPlayingPreview = false
        if let url = recordedURL {
            try? FileManager.default.removeItem(at: url)
        }
        recordedURL = nil
        duration = 0
        elapsed = 0
    }
}

/// The "leave a voice note" sheet shown after an outgoing call
/// does not connect: record, listen back, send or skip. Sending
/// uploads the recording as a blob and posts the signed
/// missed-call note that carries it.
struct VoiceNoteOfferSheet: View {
    @ObservedObject var model: AppModel
    let offer: VoiceNoteOffer
    @StateObject private var recorder = VoiceNoteRecorder()
    @State private var sending = false

    private func formatTime(_ t: TimeInterval) -> String {
        let s = Int(t.rounded())
        return "\(s / 60):\(String(format: "%02d", s % 60))"
    }

    var body: some View {
        VStack(spacing: 16) {
            Text("They didn't pick up")
                .font(.headline)
            Text("Leave a voice note for \(model.userName(forPubkeyHex: offer.partnerHex))? It goes in your chat, with the missed call.")
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)

            if recorder.isRecording {
                Text("Recording… \(formatTime(recorder.elapsed))")
                    .font(.title3)
                    .monospacedDigit()
                Button("Stop") { recorder.stopRecording() }
                    .buttonStyle(.glass)
            } else if recorder.recordedURL != nil {
                WordsRow(spacing: 12) {
                    HStack(spacing: 12) {
                        Button {
                            recorder.togglePreview()
                        } label: {
                            Image(systemName: recorder.isPlayingPreview ? "stop.circle.fill" : "play.circle.fill")
                                .font(.title2)
                        }
                        Text("Voice note · \(formatTime(recorder.duration))")
                            .font(.subheadline)
                    }
                    Button("Re-record") {
                        recorder.discard()
                        recorder.start()
                    }
                    .buttonStyle(.glass)
                }
            } else {
                Button {
                    recorder.start()
                } label: {
                    Label("Record a voice note", systemImage: "mic.fill")
                }
                .buttonStyle(.glass)
            }

            HStack {
                Button("Not now") {
                    recorder.discard()
                    model.missedCalls.dismissVoiceNoteOffer()
                }
                Spacer()
                Button("Send") { send() }
                    .buttonStyle(.glass)
                    .disabled(recorder.recordedURL == nil || sending)
            }
        }
        .padding(24)
        .presentationDetents([.medium])
    }

    private func send() {
        guard let url = recorder.recordedURL,
              let data = try? Data(contentsOf: url) else { return }
        sending = true
        let seconds = UInt64(recorder.duration.rounded())
        Task {
            await model.missedCalls.sendVoiceNote(offer: offer, audio: data, durationSeconds: seconds)
            sending = false
        }
    }
}

/// The voice-note row under a missed-call banner: a play/stop
/// button and the note's length. Observes the player so the
/// button flips when playback ends on its own.
struct VoiceNoteRow: View {
    @ObservedObject var model: AppModel
    @ObservedObject var player: VoiceNotePlayer
    let note: NodeMissedNote

    var body: some View {
        HStack(spacing: 10) {
            Button {
                model.missedCalls.toggleVoiceNotePlayback(note)
            } label: {
                Image(systemName: player.playingCallId == note.call_id ? "stop.circle.fill" : "play.circle.fill")
                    .font(.title3)
            }
            .buttonStyle(.plain)
            Text("Voice note · \(note.voice_duration_seconds)s")
                .font(.subheadline)
            Spacer()
        }
    }
}
