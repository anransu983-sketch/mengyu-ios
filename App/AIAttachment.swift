import Foundation
import UIKit
import AVFoundation
import PDFKit
import UniformTypeIdentifiers

// MARK: - AI 助手附件上传分析（图片 / 文本 / 文件 / 视频）
//
// - 图片：降采样后以 OpenAI 兼容 image_url（data URL）发送，需视觉模型；
//   当前模型不支持视觉时接口会报错，界面如实显示并提示换视觉模型，不假装已分析。
// - 视频：本地抽帧（最多 6 帧）+ 时长/分辨率元数据，按多图发送；不上传原视频、不提取音轨。
// - 文本/文件：本地读取文本（txt/log/yaml/json/conf/md/csv，PDF 抽文本），
//   脱敏后截断注入对话；配置类文件里的凭据先打码再发送。
// - 原附件不长期保存，只留缩略图与文件名在聊天记录里；后续轮次不重复发送图片，避免重复烧 token。

struct AIAttachmentMeta: Equatable, Sendable {
    var kind: String  // image / video / file
    var name: String
    var detail: String
    var thumbFile: String?
}

struct AIPreparedAttachment: Sendable {
    var meta: AIAttachmentMeta
    /// 发送给模型的图片 data URL（图片 1 张，视频多帧）。
    var imageDataURLs: [String] = []
    /// 注入对话的文本（文件内容或视频元数据说明），已脱敏截断。
    var promptText: String = ""
}

enum AIAttachmentError: LocalizedError {
    case unsupported(String)
    case tooLarge(String)
    case unreadable(String)

    var errorDescription: String? {
        switch self {
        case .unsupported(let m), .tooLarge(let m), .unreadable(let m):
            return m
        }
    }
}

enum AIAttachmentProcessor {
    static let maxImageDimension: CGFloat = 1568
    static let maxThumbDimension: CGFloat = 512
    static let maxFileBytes = 2 * 1024 * 1024
    static let maxFileChars = 30_000
    static let maxVideoFrames = 6

    static func attachmentsDirectory() -> URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSTemporaryDirectory())
        return base.appendingPathComponent("MengYu/ai-attachments")
    }

    static func saveThumbnail(_ image: UIImage?) -> String? {
        guard let image,
              let small = downscale(image, maxDimension: maxThumbDimension),
              let data = small.jpegData(compressionQuality: 0.7) else { return nil }
        let dir = attachmentsDirectory()
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let name = "\(UUID().uuidString).jpg"
        do {
            try data.write(to: dir.appendingPathComponent(name), options: [.atomic])
            return name
        } catch {
            return nil
        }
    }

    static func loadThumbnail(fileName: String?) -> UIImage? {
        guard let fileName, !fileName.isEmpty else { return nil }
        let url = attachmentsDirectory().appendingPathComponent(fileName)
        guard let data = try? Data(contentsOf: url) else { return nil }
        return UIImage(data: data)
    }

    static func downscale(_ image: UIImage, maxDimension: CGFloat) -> UIImage? {
        let size = image.size
        let longest = max(size.width, size.height)
        guard longest > maxDimension, longest > 0 else { return image }
        let scale = maxDimension / longest
        let newSize = CGSize(width: size.width * scale, height: size.height * scale)
        let renderer = UIGraphicsImageRenderer(size: newSize)
        return renderer.image { _ in
            image.draw(in: CGRect(origin: .zero, size: newSize))
        }
    }

    static func prepareImage(data: Data, name: String) throws -> AIPreparedAttachment {
        guard let image = UIImage(data: data) else {
            throw AIAttachmentError.unreadable("图片读取失败，换一张试试。")
        }
        guard let scaled = downscale(image, maxDimension: maxImageDimension),
              let jpeg = scaled.jpegData(compressionQuality: 0.82) else {
            throw AIAttachmentError.unreadable("图片处理失败。")
        }
        let detail = "\(Int(image.size.width))×\(Int(image.size.height)) · \(jpeg.count / 1024) KB"
        return AIPreparedAttachment(
            meta: AIAttachmentMeta(kind: "image", name: name, detail: detail, thumbFile: saveThumbnail(image)),
            imageDataURLs: ["data:image/jpeg;base64,\(jpeg.base64EncodedString())"],
            promptText: "[用户上传图片：\(name)，\(detail)]"
        )
    }

    static func prepareVideo(url: URL, name: String) async throws -> AIPreparedAttachment {
        let asset = AVURLAsset(url: url)
        let duration = try await asset.load(.duration)
        let seconds = CMTimeGetSeconds(duration)
        guard seconds.isFinite, seconds > 0 else {
            throw AIAttachmentError.unreadable("视频读取失败或时长为零。")
        }
        let tracks = try await asset.loadTracks(withMediaType: .video)
        var resolution = ""
        if let track = tracks.first {
            let size = try await track.load(.naturalSize)
            resolution = "\(Int(abs(size.width)))×\(Int(abs(size.height)))"
        }
        let generator = AVAssetImageGenerator(asset: asset)
        generator.appliesPreferredTrackTransform = true
        generator.maximumSize = CGSize(width: maxImageDimension, height: maxImageDimension)
        let frameCount = min(maxVideoFrames, max(2, Int(seconds / 5) + 1))
        var dataURLs: [String] = []
        var firstFrame: UIImage?
        for i in 0..<frameCount {
            let fraction = frameCount == 1 ? 0.0 : Double(i) / Double(frameCount - 1)
            let time = CMTime(seconds: seconds * fraction * 0.98, preferredTimescale: 600)
            if let cg = try? generator.copyCGImage(at: time, actualTime: nil) {
                let frame = UIImage(cgImage: cg)
                if firstFrame == nil { firstFrame = frame }
                if let jpeg = frame.jpegData(compressionQuality: 0.8) {
                    dataURLs.append("data:image/jpeg;base64,\(jpeg.base64EncodedString())")
                }
            }
        }
        guard !dataURLs.isEmpty else {
            throw AIAttachmentError.unreadable("视频抽帧失败，换一个视频试试。")
        }
        let detail = String(format: "%.1f 秒 · %@ · 抽帧 %d 张", seconds, resolution, dataURLs.count)
        return AIPreparedAttachment(
            meta: AIAttachmentMeta(kind: "video", name: name, detail: detail, thumbFile: saveThumbnail(firstFrame)),
            imageDataURLs: dataURLs,
            promptText: "[用户上传视频：\(name)，\(detail)。以下图片是按时间顺序抽取的视频帧，请结合帧画面分析；音轨未提取。]"
        )
    }

    static func prepareFile(url: URL) throws -> AIPreparedAttachment {
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        let name = url.lastPathComponent
        let ext = url.pathExtension.lowercased()
        let values = try? url.resourceValues(forKeys: [.fileSizeKey])
        if let size = values?.fileSize, size > maxFileBytes {
            throw AIAttachmentError.tooLarge("文件 \(size / 1024) KB 超过 \(maxFileBytes / 1024 / 1024) MB 上限，先截取关键部分再发。")
        }
        let rawText: String
        if ext == "pdf" {
            guard let doc = PDFDocument(url: url) else {
                throw AIAttachmentError.unreadable("PDF 读取失败。")
            }
            var pages: [String] = []
            for i in 0..<min(doc.pageCount, 20) {
                if let text = doc.page(at: i)?.string { pages.append(text) }
            }
            rawText = pages.joined(separator: "\n")
            guard !rawText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                throw AIAttachmentError.unreadable("PDF 里没有可提取的文本（可能是扫描件），请截图后按图片发送。")
            }
        } else {
            let textExts: Set<String> = ["txt", "log", "yaml", "yml", "json", "conf", "md", "csv", "ini", "toml", "xml", "html", "text"]
            guard textExts.contains(ext) else {
                throw AIAttachmentError.unsupported("暂不支持 .\(ext) 文件。支持图片、视频、PDF 与文本类文件（txt/log/yaml/json/conf/md/csv）。")
            }
            let data = try Data(contentsOf: url)
            guard let text = String(data: data, encoding: .utf8)
                    ?? String(data: data, encoding: .gbk) else {
                throw AIAttachmentError.unreadable("文件不是可读文本（UTF-8/GBK 均解码失败）。")
            }
            rawText = text
        }
        let masked = SensitiveMasker.maskText(rawText)
        let truncated = String(masked.prefix(maxFileChars))
        let note = masked.count > maxFileChars ? "（已截断到前 \(maxFileChars) 字）" : ""
        return AIPreparedAttachment(
            meta: AIAttachmentMeta(
                kind: "file", name: name,
                detail: "\(rawText.count) 字\(note)", thumbFile: nil),
            imageDataURLs: [],
            promptText: "[用户上传文件：\(name)\(note)，内容已脱敏]\n```\n\(truncated)\n```"
        )
    }
}

extension String.Encoding {
    static var gbk: String.Encoding {
        String.Encoding(rawValue: CFStringConvertEncodingToNSStringEncoding(
            CFStringEncoding(CFStringEncodings.GB_18030_2000.rawValue)))
    }
}

import CoreTransferable

/// PhotosPicker 视频文件传输（复制到临时目录后抽帧）。
struct PickedMovie: Transferable {
    let url: URL

    static var transferRepresentation: some TransferRepresentation {
        FileRepresentation(contentType: .movie) { movie in
            SentTransferredFile(movie.url)
        } importing: { received in
            let copy = FileManager.default.temporaryDirectory
                .appendingPathComponent("mengyu-picked-\(UUID().uuidString).\(received.file.pathExtension)")
            try FileManager.default.copyItem(at: received.file, to: copy)
            return PickedMovie(url: copy)
        }
    }
}
