//
//  FileShareSheet.swift
//  FujiLive
//
//  把本地文件当成「文件」分享出去：存到文件 App、隔空投送、拷到电脑上后期。
//
//  不用 ShareLink：传 file:// URL 时它有可能被当成一条链接文本分享，
//  而这里要的是文件本体（.RAF 有几十 MB，必须整份递出去）。
//

import SwiftUI
import UIKit

struct FileShareSheet: UIViewControllerRepresentable {
    let url: URL

    func makeUIViewController(context: Context) -> UIActivityViewController {
        UIActivityViewController(activityItems: [url], applicationActivities: nil)
    }

    func updateUIViewController(_ uiViewController: UIActivityViewController, context: Context) {}
}
