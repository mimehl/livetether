//
//  VideoLivePhotoMetadataTests.swift
//  FujiLiveTests
//
//  视频转 Live 图之后的元数据回归：
//   · 必须带 content identifier（和静图 UUID 配对）
//   · 必须带 still-image-time 元数据轨（相册据此把播放停在封面帧）
//
//  这条轨是 AVAssetExportSession 写不出来的，靠导完之后再用 AVAssetReader/Writer
//  重封装注入。这里用一个动态生成的短视频把整条路径跑一遍。
//

import XCTest
import AVFoundation
@testable import FujiLive

final class VideoLivePhotoMetadataTests: XCTestCase {

    func testConvertedVideoCarriesStillImageTimeMetadata() async throws {
        let source = try await Self.makeTestMovie(seconds: 3, size: CGSize(width: 320, height: 240))
        defer { try? FileManager.default.removeItem(at: source) }

        let builder = VideoLivePhotoBuilder()
        let options = VideoEditOptions(coverTime: 2.2,
                                       segmentStart: 0.2,
                                       segmentDuration: 2.0)
        let artifact = try await builder.build(from: source, options: options)
        defer { artifact.cleanup() }

        let asset = AVURLAsset(url: artifact.videoURL)

        // 1) still-image-time 元数据轨
        let metaTracks = try await asset.loadTracks(withMediaType: .metadata)
        XCTAssertFalse(metaTracks.isEmpty,
                       "转换后的 MOV 应该带一条 metadata 轨（still-image-time）")

        // 2) content identifier 仍在（配对用，重封装不能弄丢）
        let metadata = try await asset.load(.metadata)
        let hasIdentifier = metadata.contains { item in
            item.identifier == .quickTimeMetadataContentIdentifier
        }
        XCTAssertTrue(hasIdentifier, "content.identifier 必须保留")

        // 3) 静图存在且尺寸合理
        XCTAssertTrue(FileManager.default.fileExists(atPath: artifact.photoURL.path))
        let photoData = try Data(contentsOf: artifact.photoURL)
        XCTAssertGreaterThan(photoData.count, 1000)
    }

    // MARK: - 生成测试视频

    /// 用 AVAssetWriter 画一段渐变测试视频（不依赖任何素材文件）
    private static func makeTestMovie(seconds: Double,
                                      size: CGSize) async throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("test-\(UUID().uuidString).mov")
        let fps: Int32 = 30
        let totalFrames = Int(seconds * Double(fps))

        let writer = try AVAssetWriter(outputURL: url, fileType: .mov)
        let settings: [String: Any] = [
            AVVideoCodecKey: AVVideoCodecType.h264,
            AVVideoWidthKey: Int(size.width),
            AVVideoHeightKey: Int(size.height),
        ]
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: settings)
        input.expectsMediaDataInRealTime = false

        let adaptor = AVAssetWriterInputPixelBufferAdaptor(
            assetWriterInput: input,
            sourcePixelBufferAttributes: [
                kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
                kCVPixelBufferWidthKey as String: Int(size.width),
                kCVPixelBufferHeightKey as String: Int(size.height),
            ])

        writer.add(input)
        guard writer.startWriting() else {
            throw FujiError.videoExportFailed(writer.error?.localizedDescription ?? "测试视频写入失败")
        }
        writer.startSession(atSourceTime: .zero)

        for frame in 0..<totalFrames {
            while !input.isReadyForMoreMediaData { usleep(1_000) }
            guard let pool = adaptor.pixelBufferPool else { break }
            var buffer: CVPixelBuffer?
            CVPixelBufferPoolCreatePixelBuffer(nil, pool, &buffer)
            guard let pixelBuffer = buffer else { break }

            CVPixelBufferLockBaseAddress(pixelBuffer, [])
            if let base = CVPixelBufferGetBaseAddress(pixelBuffer) {
                let bytesPerRow = CVPixelBufferGetBytesPerRow(pixelBuffer)
                let ptr = base.assumingMemoryBound(to: UInt8.self)
                let t = Double(frame) / Double(max(1, totalFrames))
                for y in 0..<Int(size.height) {
                    for x in 0..<Int(size.width) {
                        let o = y * bytesPerRow + x * 4
                        ptr[o + 0] = UInt8((Double(x) / size.width) * 255)          // B
                        ptr[o + 1] = UInt8(t * 255)                                 // G
                        ptr[o + 2] = UInt8((Double(y) / size.height) * 255)         // R
                        ptr[o + 3] = 255
                    }
                }
            }
            CVPixelBufferUnlockBaseAddress(pixelBuffer, [])

            let time = CMTime(value: CMTimeValue(frame), timescale: fps)
            adaptor.append(pixelBuffer, withPresentationTime: time)
        }

        input.markAsFinished()
        await writer.finishWriting()
        guard writer.status == .completed else {
            throw FujiError.videoExportFailed("测试视频生成失败：\(writer.error?.localizedDescription ?? "unknown")")
        }
        return url
    }
}