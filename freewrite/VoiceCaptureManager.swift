//
//  VoiceCaptureManager.swift
//  freewrite
//

import AppKit
import AVFoundation
import Foundation

struct VoiceCaptureResult {
    let requestedScreenshot: Bool
    let screenshotURL: URL?
    let audioURL: URL?
    let transcript: String?
    let errorMessage: String?
    let missingAPIKey: Bool
}

@MainActor
final class VoiceCaptureManager: NSObject, ObservableObject, AVAudioRecorderDelegate {
    @Published private(set) var isRecording = false
    @Published private(set) var isTranscribing = false
    @Published private(set) var lastErrorMessage: String?

    private var audioRecorder: AVAudioRecorder?
    private var currentScreenshotURL: URL?
    private var currentAudioURL: URL?
    private var activeCaptureRequestID: UUID?
    private var currentCaptureRequestsScreenshot = false

    func startCapture(attachmentsDirectory: URL, includeScreenshot: Bool) {
        guard !isRecording && !isTranscribing else {
            return
        }

        lastErrorMessage = nil
        let captureRequestID = UUID()
        activeCaptureRequestID = captureRequestID
        currentCaptureRequestsScreenshot = includeScreenshot

        switch AVCaptureDevice.authorizationStatus(for: .audio) {
        case .authorized:
            beginRecording(attachmentsDirectory: attachmentsDirectory, includeScreenshot: includeScreenshot, captureRequestID: captureRequestID)
        case .notDetermined:
            AVCaptureDevice.requestAccess(for: .audio) { [weak self] granted in
                Task { @MainActor in
                    if granted {
                        self?.beginRecording(attachmentsDirectory: attachmentsDirectory, includeScreenshot: includeScreenshot, captureRequestID: captureRequestID)
                    } else {
                        self?.lastErrorMessage = "Microphone access is needed for voice capture."
                        self?.activeCaptureRequestID = nil
                        self?.currentCaptureRequestsScreenshot = false
                    }
                }
            }
        case .denied, .restricted:
            lastErrorMessage = "Microphone access is needed for voice capture."
            activeCaptureRequestID = nil
            currentCaptureRequestsScreenshot = false
        @unknown default:
            lastErrorMessage = "Microphone access is unavailable."
            activeCaptureRequestID = nil
            currentCaptureRequestsScreenshot = false
        }
    }

    func stopCapture(deepgramAPIKey: String?) async -> VoiceCaptureResult? {
        activeCaptureRequestID = nil

        guard isRecording else {
            return nil
        }

        audioRecorder?.stop()
        audioRecorder = nil
        isRecording = false

        let screenshotURL = currentScreenshotURL
        let audioURL = currentAudioURL
        let requestedScreenshot = currentCaptureRequestsScreenshot
        currentScreenshotURL = nil
        currentAudioURL = nil
        currentCaptureRequestsScreenshot = false

        guard let audioURL else {
            return VoiceCaptureResult(
                requestedScreenshot: requestedScreenshot,
                screenshotURL: screenshotURL,
                audioURL: nil,
                transcript: nil,
                errorMessage: "Audio recording could not be saved.",
                missingAPIKey: false
            )
        }

        guard let deepgramAPIKey,
              !deepgramAPIKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return VoiceCaptureResult(
                requestedScreenshot: requestedScreenshot,
                screenshotURL: screenshotURL,
                audioURL: audioURL,
                transcript: nil,
                errorMessage: nil,
                missingAPIKey: true
            )
        }

        isTranscribing = true
        defer { isTranscribing = false }

        do {
            let transcript = try await transcribeAudio(at: audioURL, apiKey: deepgramAPIKey)
            return VoiceCaptureResult(
                requestedScreenshot: requestedScreenshot,
                screenshotURL: screenshotURL,
                audioURL: audioURL,
                transcript: transcript,
                errorMessage: nil,
                missingAPIKey: false
            )
        } catch {
            return VoiceCaptureResult(
                requestedScreenshot: requestedScreenshot,
                screenshotURL: screenshotURL,
                audioURL: audioURL,
                transcript: nil,
                errorMessage: error.localizedDescription,
                missingAPIKey: false
            )
        }
    }

    private func beginRecording(attachmentsDirectory: URL, includeScreenshot: Bool, captureRequestID: UUID) {
        guard activeCaptureRequestID == captureRequestID else {
            return
        }

        do {
            try FileManager.default.createDirectory(at: attachmentsDirectory, withIntermediateDirectories: true)

            let timestamp = Self.timestamp()
            if includeScreenshot {
                currentScreenshotURL = captureScreenshot(
                    to: attachmentsDirectory.appendingPathComponent("voice-capture-\(timestamp).png")
                )
            } else {
                currentScreenshotURL = nil
            }

            let audioURL = attachmentsDirectory.appendingPathComponent("voice-capture-\(timestamp).m4a")
            let settings: [String: Any] = [
                AVFormatIDKey: Int(kAudioFormatMPEG4AAC),
                AVSampleRateKey: 44_100,
                AVNumberOfChannelsKey: 1,
                AVEncoderAudioQualityKey: AVAudioQuality.high.rawValue
            ]

            let recorder = try AVAudioRecorder(url: audioURL, settings: settings)
            recorder.delegate = self
            recorder.prepareToRecord()
            recorder.record()

            currentAudioURL = audioURL
            audioRecorder = recorder
            isRecording = true
        } catch {
            lastErrorMessage = error.localizedDescription
            currentScreenshotURL = nil
            currentAudioURL = nil
            audioRecorder = nil
            isRecording = false
        }
    }

    private func captureScreenshot(to url: URL) -> URL? {
        guard let image = CGDisplayCreateImage(CGMainDisplayID()) else {
            return nil
        }

        let bitmap = NSBitmapImageRep(cgImage: image)
        guard let data = bitmap.representation(using: .png, properties: [:]) else {
            return nil
        }

        do {
            try data.write(to: url, options: .atomic)
            return url
        } catch {
            lastErrorMessage = error.localizedDescription
            return nil
        }
    }

    private func transcribeAudio(at audioURL: URL, apiKey: String) async throws -> String {
        var components = URLComponents(string: "https://api.deepgram.com/v1/listen")
        components?.queryItems = [
            URLQueryItem(name: "model", value: "nova-3"),
            URLQueryItem(name: "smart_format", value: "true")
        ]

        guard let url = components?.url else {
            throw VoiceCaptureError.invalidDeepgramURL
        }

        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("Token \(apiKey)", forHTTPHeaderField: "Authorization")
        request.setValue("audio/mp4", forHTTPHeaderField: "Content-Type")
        request.httpBody = try Data(contentsOf: audioURL)

        let (data, response) = try await URLSession.shared.data(for: request)
        guard let httpResponse = response as? HTTPURLResponse,
              (200..<300).contains(httpResponse.statusCode) else {
            let statusCode = (response as? HTTPURLResponse)?.statusCode ?? -1
            let responseText = String(data: data, encoding: .utf8) ?? "No response body"
            throw VoiceCaptureError.deepgramRequestFailed(statusCode: statusCode, message: responseText)
        }

        let decoded = try JSONDecoder().decode(DeepgramResponse.self, from: data)
        return decoded.results?.channels.first?.alternatives.first?.transcript?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    }

    private static func timestamp() -> String {
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyy-MM-dd-HH-mm-ss"
        return formatter.string(from: Date())
    }
}

private struct DeepgramResponse: Decodable {
    struct Results: Decodable {
        struct Channel: Decodable {
            struct Alternative: Decodable {
                let transcript: String?
            }

            let alternatives: [Alternative]
        }

        let channels: [Channel]
    }

    let results: Results?
}

private enum VoiceCaptureError: LocalizedError {
    case invalidDeepgramURL
    case deepgramRequestFailed(statusCode: Int, message: String)

    var errorDescription: String? {
        switch self {
        case .invalidDeepgramURL:
            return "Deepgram transcription URL could not be created."
        case let .deepgramRequestFailed(statusCode, message):
            return "Deepgram transcription failed with status \(statusCode): \(message)"
        }
    }
}
