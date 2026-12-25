import AVFoundation
import Foundation

/// Pulls the audio track out of a video and converts it to 16 kHz mono Float32 — what Whisper expects.
/// Uses Apple's AVFoundation, so no FFmpeg is needed.
enum AudioExtractor {
    static func extract(url: URL, progress: @escaping @Sendable (Double) -> Void) async throws -> (samples: [Float], duration: Double) {
        let asset = AVURLAsset(url: url)
        let tracks = try await asset.loadTracks(withMediaType: .audio)
        guard !tracks.isEmpty else { throw SubtitleError("This video has no audio track.") }
        let duration = try await asset.load(.duration).seconds

        return try await Task.detached(priority: .userInitiated) { () throws -> (samples: [Float], duration: Double) in
            let reader = try AVAssetReader(asset: asset)
            let settings: [String: Any] = [
                AVFormatIDKey: kAudioFormatLinearPCM,
                AVSampleRateKey: 16_000,
                AVNumberOfChannelsKey: 1,
                AVLinearPCMBitDepthKey: 32,
                AVLinearPCMIsFloatKey: true,
                AVLinearPCMIsBigEndianKey: false,
                AVLinearPCMIsNonInterleaved: false,
            ]
            // Audio-mix output downmixes any channel layout to mono.
            // Only the first track: a dubbed video also has an English one, which mustn't be mixed in.
            let output = AVAssetReaderAudioMixOutput(audioTracks: [tracks[0]], audioSettings: settings)
            output.alwaysCopiesSampleData = false
            guard reader.canAdd(output) else { throw SubtitleError("Can't read this video's audio format.") }
            reader.add(output)
            guard reader.startReading() else {
                throw SubtitleError("Couldn't start reading audio: \(reader.error?.localizedDescription ?? "unknown error")")
            }

            let expected = max(1, Int(duration * 16_000))
            var samples = [Float]()
            samples.reserveCapacity(expected + 16_000)
            var lastReport = 0

            while let buffer = output.copyNextSampleBuffer() {
                if Task.isCancelled { reader.cancelReading(); throw CancellationError() }
                guard let block = CMSampleBufferGetDataBuffer(buffer) else { continue }
                let length = CMBlockBufferGetDataLength(block)
                let count = length / MemoryLayout<Float>.size
                guard count > 0 else { continue }
                let start = samples.count
                samples.append(contentsOf: repeatElement(0, count: count))
                samples.withUnsafeMutableBytes { raw in
                    let dest = raw.baseAddress!.advanced(by: start * MemoryLayout<Float>.size)
                    _ = CMBlockBufferCopyDataBytes(block, atOffset: 0, dataLength: count * MemoryLayout<Float>.size, destination: dest)
                }
                if samples.count - lastReport > 16_000 * 30 {
                    lastReport = samples.count
                    progress(min(1, Double(samples.count) / Double(expected)))
                }
            }
            if reader.status == .failed {
                throw SubtitleError("Audio extraction failed: \(reader.error?.localizedDescription ?? "unknown error")")
            }
            progress(1)
            return (samples, Double(samples.count) / 16_000)
        }.value
    }
}
