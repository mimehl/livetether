//
//  RAWAlbumImporter.swift
//  FujiLive
//
//  从系统相册挑 RAW 原件。
//
//  为什么不用 PHPicker：PHPickerFilter 里没有「只要 RAW」这个选项，
//  系统选择器会把相册里所有照片都列出来。用户在自己相册里翻半天找不到
//  RAW，体验很差。所以这里改用 Photos 框架自己筛：
//
//    1. PHAsset.fetchAssets(.image) 拿到所有图片资产
//    2. 逐个看 PHAssetResource，UTI 符合 public.raw-image（或文件名是 RAW 系）才算
//    3. 只把通过的列进自定义网格
//
//  RAW+JPEG 成对存进相册时，RAW 是 alternatePhoto / 全尺寸资源，
//  取数据时优先拿那个，拿不到才退回第一个能读的。
//

import Foundation
import Photos
import UIKit
import UniformTypeIdentifiers

enum RAWAlbumImporter {

    // MARK: - 权限

    static func requestAccess() async -> Bool {
        let status = PHPhotoLibrary.authorizationStatus(for: .readWrite)
        if status == .authorized || status == .limited { return true }
        if status == .denied || status == .restricted { return false }
        let granted = await withCheckedContinuation { cont in
            PHPhotoLibrary.requestAuthorization(for: .readWrite) { cont.resume(returning: $0) }
        }
        return granted == .authorized || granted == .limited
    }

    // MARK: - 找 RAW

    /// 相册里所有能取到 RAW 原件的照片（新的在前）。
    /// - Parameter limit: 最多扫描多少个资产（相册很大时避免一次性翻太久）
    static func rawAssets(limit: Int = 2000) async -> [PHAsset] {
        await withCheckedContinuation { cont in
            DispatchQueue.global(qos: .userInitiated).async {
                let options = PHFetchOptions()
                options.sortDescriptors = [NSSortDescriptor(key: "creationDate", ascending: false)]
                options.fetchLimit = limit
                let result = PHAsset.fetchAssets(with: .image, options: options)

                var assets: [PHAsset] = []
                assets.reserveCapacity(result.count)
                result.enumerateObjects { asset, _, _ in
                    if rawResource(of: asset) != nil { assets.append(asset) }
                }
                cont.resume(returning: assets)
            }
        }
    }

    /// 这张照片的 RAW 原件资源（没有就返回 nil）
    static func rawResource(of asset: PHAsset) -> PHAssetResource? {
        let resources = PHAssetResource.assetResources(for: asset)
        // 优先 alternatePhoto（RAW+JPEG 对里的 RAW）
        if let alt = resources.first(where: { $0.type == .alternatePhoto && isRAW($0) }) {
            return alt
        }
        return resources.first(where: isRAW)
    }

    private static func isRAW(_ resource: PHAssetResource) -> Bool {
        if let type = contentType(of: resource), type.conforms(to: .rawImage) {
            return true
        }
        return RAWPreview.isRawName(filename(of: resource))
    }

    private static func contentType(of resource: PHAssetResource) -> UTType? {
        if #available(iOS 26.0, *) {
            return resource.contentType
        }
        return UTType(resource.uniformTypeIdentifier)
    }

    private static func filename(of resource: PHAssetResource) -> String {
        if #available(iOS 27.0, *) {
            return resource.filename ?? ""
        }
        return resource.originalFilename
    }

    static func displayName(of asset: PHAsset) -> String {
        guard let res = rawResource(of: asset) else { return "RAW" }
        let name = filename(of: res)
        return name.isEmpty ? "RAW" : name
    }

    // MARK: - 取数据

    /// 取 RAW 原始字节（iCloud 上的会先下载）
    static func data(of asset: PHAsset) async -> (data: Data, name: String)? {
        guard let resource = rawResource(of: asset) else { return nil }
        let name = filename(of: resource)
        let data: Data? = await withCheckedContinuation { cont in
            let options = PHAssetResourceRequestOptions()
            options.isNetworkAccessAllowed = true
            var buffer = Data()
            PHAssetResourceManager.default().requestData(for: resource, options: options) { chunk in
                buffer.append(chunk)
            } completionHandler: { error in
                cont.resume(returning: error == nil ? buffer : nil)
            }
        }
        guard let data, !data.isEmpty else { return nil }
        return (data, name.isEmpty ? "RAW_\(Int(Date().timeIntervalSince1970)).RAF" : name)
    }

    // MARK: - 缩略图

    static let imageManager = PHCachingImageManager()

    static func thumbnail(of asset: PHAsset, side: CGFloat) async -> UIImage? {
        await withCheckedContinuation { cont in
            let options = PHImageRequestOptions()
            options.deliveryMode = .opportunistic
            options.resizeMode = .fast
            options.isNetworkAccessAllowed = true
            imageManager.requestImage(for: asset,
                                      targetSize: CGSize(width: side, height: side),
                                      contentMode: .aspectFill,
                                      options: options) { image, _ in
                cont.resume(returning: image)
            }
        }
    }
}