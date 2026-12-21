import AVFoundation
import Foundation

/// Fragmented MP4 audio (AAC, a 440 Hz tone) made on the spot with AVAssetWriter: an init
/// segment and one-second media segments, the shape an MSE player appends and an HLS
/// playlist lists. Nothing binary is checked in.
final class TabShareMediaFixture: NSObject, AVAssetWriterDelegate, @unchecked Sendable {
    private let lock = NSLock()
    private var initialization = Data()
    private var media: [(data: Data, seconds: Double)] = []

    var initSegment: Data { lock.withLock { initialization } }
    var segments: [(data: Data, seconds: Double)] { lock.withLock { media } }
    /// The whole stream in one buffer, for `SourceBuffer.appendBuffer`.
    var stream: Data { segments.reduce(initSegment) { $0 + $1.data } }

    /// An HLS playlist naming `init.mp4` and `segN.m4s` beside it.
    var playlist: String {
        let target = Int((segments.map(\.seconds).max() ?? 1).rounded(.up))
        var text = "#EXTM3U\n#EXT-X-VERSION:7\n#EXT-X-TARGETDURATION:\(target)\n#EXT-X-PLAYLIST-TYPE:VOD\n"
        text += "#EXT-X-INDEPENDENT-SEGMENTS\n#EXT-X-MAP:URI=\"init.mp4\"\n"
        for (index, segment) in segments.enumerated() {
            text += String(format: "#EXTINF:%.3f,\nseg%d.m4s\n", segment.seconds, index)
        }
        return text + "#EXT-X-ENDLIST\n"
    }

    func assetWriter(_ writer: AVAssetWriter, didOutputSegmentData data: Data, segmentType: AVAssetSegmentType,
                     segmentReport: AVAssetSegmentReport?) {
        let seconds = segmentReport?.trackReports.first?.duration.seconds ?? 1
        lock.withLock {
            switch segmentType {
            case .initialization: initialization = data
            case .separable: media.append((data, seconds.isFinite && seconds > 0 ? seconds : 1))
            @unknown default: break
            }
        }
    }

    static func make(seconds: Int = 4) async throws -> TabShareMediaFixture {
        let fixture = TabShareMediaFixture()
        let writer = AVAssetWriter(contentType: .mpeg4Movie)
        writer.outputFileTypeProfile = .mpeg4AppleHLS
        writer.preferredOutputSegmentInterval = CMTime(seconds: 1, preferredTimescale: 1)
        writer.initialSegmentStartTime = .zero
        writer.delegate = fixture
        let input = AVAssetWriterInput(mediaType: .audio, outputSettings: [
            AVFormatIDKey: kAudioFormatMPEG4AAC, AVSampleRateKey: 48_000, AVNumberOfChannelsKey: 2,
            AVEncoderBitRateKey: 128_000,
        ])
        input.expectsMediaDataInRealTime = false
        writer.add(input)
        guard writer.startWriting() else { throw writer.error ?? CocoaError(.fileWriteUnknown) }
        writer.startSession(atSourceTime: .zero)
        let rate = 48_000, frames = 1024
        var description = AudioStreamBasicDescription(
            mSampleRate: Double(rate), mFormatID: kAudioFormatLinearPCM,
            mFormatFlags: kLinearPCMFormatFlagIsSignedInteger | kLinearPCMFormatFlagIsPacked,
            mBytesPerPacket: 4, mFramesPerPacket: 1, mBytesPerFrame: 4, mChannelsPerFrame: 2, mBitsPerChannel: 16, mReserved: 0)
        var format: CMAudioFormatDescription?
        CMAudioFormatDescriptionCreate(allocator: nil, asbd: &description, layoutSize: 0, layout: nil, magicCookieSize: 0,
                                       magicCookie: nil, extensions: nil, formatDescriptionOut: &format)
        guard let format else { throw CocoaError(.fileWriteUnknown) }
        for chunk in 0..<(seconds * rate / frames) {
            while !input.isReadyForMoreMediaData { try await Task.sleep(for: .milliseconds(5)) }
            var pcm = [Int16](repeating: 0, count: frames * 2)
            for i in 0..<frames {
                let value = Int16(sin(Double(chunk * frames + i) * 2 * .pi * 440 / Double(rate)) * 12_000)
                pcm[2 * i] = value; pcm[2 * i + 1] = value
            }
            let bytes = frames * 4
            var block: CMBlockBuffer?
            CMBlockBufferCreateWithMemoryBlock(allocator: nil, memoryBlock: nil, blockLength: bytes, blockAllocator: nil,
                                               customBlockSource: nil, offsetToData: 0, dataLength: bytes,
                                               flags: kCMBlockBufferAssureMemoryNowFlag, blockBufferOut: &block)
            guard let block else { throw CocoaError(.fileWriteUnknown) }
            _ = pcm.withUnsafeBytes {
                CMBlockBufferReplaceDataBytes(with: $0.baseAddress!, blockBuffer: block, offsetIntoDestination: 0, dataLength: bytes)
            }
            var sample: CMSampleBuffer?
            CMAudioSampleBufferCreateReadyWithPacketDescriptions(
                allocator: nil, dataBuffer: block, formatDescription: format, sampleCount: frames,
                presentationTimeStamp: CMTime(value: CMTimeValue(chunk * frames), timescale: CMTimeScale(rate)),
                packetDescriptions: nil, sampleBufferOut: &sample)
            guard let sample, input.append(sample) else { throw writer.error ?? CocoaError(.fileWriteUnknown) }
        }
        input.markAsFinished()
        await writer.finishWriting()
        if let error = writer.error { throw error }
        return fixture
    }
}
