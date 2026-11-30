import AVFoundation
import Speech
import UIKit

// 받아쓰기: Apple's speech recognition listens, the words come to the writing screen (NoteController.nativeListener)
// as they are heard (final: true once the last words are in).

final class AEDictation: NSObject {
    static let shared = AEDictation()
    var nativeListener: ((String, Bool) -> Void)?
    private let engine = AVAudioEngine()
    private var request: SFSpeechAudioBufferRecognitionRequest?
    private var task: SFSpeechRecognitionTask?

    /// asks for the microphone and speech recognition the first time, then listens; `done(nil)` once listening
    func start(lang: String, done: @escaping (String?) -> Void) {
        SFSpeechRecognizer.requestAuthorization { status in
            guard status == .authorized else { done("speech-denied"); return }
            AVAudioSession.sharedInstance().requestRecordPermission { granted in
                guard granted else { done("mic-denied"); return }
                DispatchQueue.main.async {
                    do { try self.begin(lang: lang); done(nil) } catch { self.cleanup(); done(error.localizedDescription) }
                }
            }
        }
    }

    private func begin(lang: String) throws {
        task?.cancel()
        cleanup()
        guard let recognizer = SFSpeechRecognizer(locale: Locale(identifier: lang)) ?? SFSpeechRecognizer(), recognizer.isAvailable else {
            throw NSError(domain: "MyGoodNote", code: 1, userInfo: [NSLocalizedDescriptionKey: "speech recognition is not available"])
        }
        let session = AVAudioSession.sharedInstance()
        try session.setCategory(.record, mode: .measurement, options: .duckOthers)
        try session.setActive(true, options: .notifyOthersOnDeactivation)
        let req = SFSpeechAudioBufferRecognitionRequest()
        req.shouldReportPartialResults = true
        req.addsPunctuation = true
        request = req
        let input = engine.inputNode
        input.removeTap(onBus: 0)
        input.installTap(onBus: 0, bufferSize: 1024, format: input.outputFormat(forBus: 0)) { [weak req] buffer, _ in req?.append(buffer) }
        engine.prepare()
        try engine.start()
        task = recognizer.recognitionTask(with: req) { [weak self] result, error in
            guard let self else { return }
            if let r = result, let l = self.nativeListener {
                let t = r.bestTranscription.formattedString, f = r.isFinal
                DispatchQueue.main.async { l(t, f) }
            }
            if error != nil || result?.isFinal == true {
                if error != nil, result == nil, let l = self.nativeListener { DispatchQueue.main.async { l("", true) } }
                self.cleanup()
            }
        }
    }

    /// stop listening: the last words are recognized and sent with final: true
    func stop() {
        if engine.isRunning { engine.stop(); engine.inputNode.removeTap(onBus: 0) }
        request?.endAudio()
        if task == nil, let l = nativeListener { DispatchQueue.main.async { l("", true) } }
    }

    private func cleanup() {
        if engine.isRunning { engine.stop() }
        engine.inputNode.removeTap(onBus: 0)
        request = nil
        task = nil
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
    }
}
