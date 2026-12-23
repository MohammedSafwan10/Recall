import Foundation
import Vision

enum TextRecognizer {
    private static let queue = DispatchQueue(label: "com.recall.ocr", qos: .userInitiated)

    static func recognizeText(at path: String, completion: @escaping (Result<String, Error>) -> Void) {
        let url = URL(fileURLWithPath: path)
        queue.async {
            autoreleasepool {
                guard FileManager.default.fileExists(atPath: path) else {
                    DispatchQueue.main.async {
                        completion(.failure(CocoaError(.fileReadNoSuchFile)))
                    }
                    return
                }

                let request = VNRecognizeTextRequest()
                request.recognitionLevel = .accurate
                request.usesLanguageCorrection = true
                request.automaticallyDetectsLanguage = true

                let handler = VNImageRequestHandler(url: url, options: [:])
                do {
                    try handler.perform([request])
                    let lines = (request.results ?? []).compactMap { observation -> String? in
                        observation.topCandidates(1).first?.string
                    }
                    let text = lines.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
                    DispatchQueue.main.async {
                        completion(.success(text))
                    }
                } catch {
                    DispatchQueue.main.async {
                        completion(.failure(error))
                    }
                }
            }
        }
    }
}
