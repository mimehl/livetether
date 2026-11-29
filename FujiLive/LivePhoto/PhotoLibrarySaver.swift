//
//  PhotoLibrarySaver.swift
//  FujiLive
//
//  把「静图 + 配对视频」一次性交给系统相册。
//  关键在于两个 resource 一起提交：.photo 与 .pairedVideo。
//  分开存会被当成两张不相干的媒体，UUID 对不上就成不了 Live 图。
//

import Foundation
import Photos

final class PhotoLibrarySaver {

    /// 只申请「添加」权限，不读用户已有照片，审核和隐私都更干净
    static func requestAddOnlyPermission() async -> PHAuthorizationStatus {
        await withCheckedContinuation { (continuation: CheckedContinuation<PHAuthorizationStatus, Never>) in
            PHPhotoLibrary.requestAuthorization(for: .addOnly) { status in
                continuation.resume(returning: status)
            }
        }
    }

    static func save(_ artifact: LivePhotoArtifact, creationDate: Date? = nil) async throws {
        let status = await requestAddOnlyPermission()
        guard status == .authorized || status == .limited else {
            throw FujiError.photoLibraryDenied
        }

        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            PHPhotoLibrary.shared().performChanges({
                let request = PHAssetCreationRequest.forAsset()
                request.creationDate = creationDate ?? Date()

                let options = PHAssetResourceCreationOptions()
                options.shouldMoveFile = false

                // 顺序不能反：先静图，再配对视频
                request.addResource(with: .photo, fileURL: artifact.photoURL, options: options)
                request.addResource(with: .pairedVideo, fileURL: artifact.videoURL, options: options)
            }, completionHandler: { success, error in
                if success {
                    continuation.resume()
                } else {
                    continuation.resume(throwing: FujiError.writeFailed(error?.localizedDescription ?? "相册写入失败"))
                }
            })
        }

        DebugLog.shared.add("已保存 Live 图 \(artifact.identifier) (\(artifact.diskSizeText))")
    }

    /// 只存一张静图 —— 「联机拍摄」模式走这条路。
    ///
    /// 和上面的区别就一个：不提交 `pairedVideo`，所以相册里就是一张普通照片，
    /// 没有 LIVE 标记、不能长按播放。走 `addResource(.photo)` 而不是
    /// `creationRequestForAssetFromImage`，是为了把文件原样交给系统 ——
    /// 后者会重编码，EXIF、色彩配置、胶片模拟那些信息就没了。
    static func saveStill(fileURL: URL, creationDate: Date? = nil) async throws {
        try await savePhotoResource(fileURL: fileURL, creationDate: creationDate, label: "")
    }

    /// 「纯净原片」下把 RAF **原文件**交给相册。
    ///
    /// 和 saveStill 一样走 addResource(.photo)：文件原样递交、不重编码、不换扩展名。
    /// iOS 18 只认 X-M5 的「未压缩 RAW」，压缩 RAF 可能被 Photos 拒收 ——
    /// 所以调用方必须先把原件归档到 RAFStore，再在这里失败时安静降级。
    static func saveRAW(fileURL: URL, creationDate: Date? = nil) async throws {
        try await savePhotoResource(fileURL: fileURL, creationDate: creationDate, label: "RAW 原件")
    }

    private static func savePhotoResource(fileURL: URL,
                                          creationDate: Date?,
                                          label: String) async throws {
        let status = await requestAddOnlyPermission()
        guard status == .authorized || status == .limited else {
            throw FujiError.photoLibraryDenied
        }

        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            PHPhotoLibrary.shared().performChanges({
                let request = PHAssetCreationRequest.forAsset()
                request.creationDate = creationDate ?? Date()

                let options = PHAssetResourceCreationOptions()
                options.shouldMoveFile = false
                options.originalFilename = fileURL.lastPathComponent

                request.addResource(with: .photo, fileURL: fileURL, options: options)
            }, completionHandler: { success, error in
                if success {
                    continuation.resume()
                } else {
                    continuation.resume(throwing: FujiError.writeFailed(error?.localizedDescription ?? "相册写入失败"))
                }
            })
        }

        // 默认不写「原图」：这条路同时服务「联机拍摄（原图）」和「直出（成片）」，
        // 写死一个词会把日志带偏 —— 22:46 排查时就被「直出怎么存了原图」绕了一圈。
        // 只有 RAF 原件才加后缀，方便一眼分辨这张有没有被换成 JPEG。
        DebugLog.shared.add("已存入相册 \(fileURL.lastPathComponent)"
                            + (label.isEmpty ? "" : String(localized: " · \(label) · 未转 JPEG")))
    }

    /// 视频原样入相册。联机拍摄模式下机身录的 MOV 不再拆成 Live 图，
    /// 而是像普通视频一样整段落进「照片」。
    static func saveVideo(fileURL: URL, creationDate: Date? = nil) async throws {
        let status = await requestAddOnlyPermission()
        guard status == .authorized || status == .limited else {
            throw FujiError.photoLibraryDenied
        }

        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            PHPhotoLibrary.shared().performChanges({
                let request = PHAssetCreationRequest.forAsset()
                request.creationDate = creationDate ?? Date()

                let options = PHAssetResourceCreationOptions()
                options.shouldMoveFile = false
                options.originalFilename = fileURL.lastPathComponent

                request.addResource(with: .video, fileURL: fileURL, options: options)
            }, completionHandler: { success, error in
                if success {
                    continuation.resume()
                } else {
                    continuation.resume(throwing: FujiError.writeFailed(error?.localizedDescription ?? "相册写入失败"))
                }
            })
        }

        DebugLog.shared.add("已保存视频 \(fileURL.lastPathComponent)")
    }
}
