import Combine
import Compression
import Foundation
import QuickLook
import SwiftUI
import UIKit
import UniformTypeIdentifiers

// iPHONE app target only.

// MARK: - Models
nonisolated struct ChatAttachment: Codable, Identifiable, Equatable, Hashable, Sendable {
    enum Kind: String, Codable, Sendable {
        case image
        case document
        
    }

    let id: UUID
    let filename: String
    let mimeType: String
    let kind: Kind
    let localFileName: String
    let extractedTextFileName: String?
    let byteCount: Int
    let createdAt: Date

    var fileExtension: String {
        let ext = (filename as NSString).pathExtension.uppercased()
        if !ext.isEmpty { return ext }
        return kind == .image ? "IMG" : "FILE"
    }

    var formattedSize: String {
        ByteCountFormatter.string(fromByteCount: Int64(byteCount), countStyle: .file)
    }

    var systemImageName: String {
        if kind == .image { return "photo" }
        switch (filename as NSString).pathExtension.lowercased() {
        case "pdf": return "doc.richtext"
        case "docx", "rtf", "rtfd", "md", "markdown", "txt", "tex": return "doc.text"
        case "xlsx", "csv", "tsv": return "tablecells"
        case "pptx": return "rectangle.on.rectangle"
        case "json", "xml", "plist", "yaml", "yml", "toml", "ini", "cfg", "conf", "env": return "curlybraces"
        case "html", "htm", "xhtml", "css", "scss", "js", "jsx", "ts", "tsx",
             "swift", "py", "java", "kt", "c", "cpp", "cc", "h", "hpp", "m", "mm",
             "go", "rs", "rb", "php", "sh", "sql", "r":
            return "chevron.left.forwardslash.chevron.right"
        default: return "doc"
        }
    }

    var accentColor: Color {
        if kind == .image { return .blue }
        switch (filename as NSString).pathExtension.lowercased() {
        case "pdf": return .red
        case "docx", "rtf", "rtfd": return .indigo
        case "xlsx", "csv", "tsv": return .green
        case "pptx": return .orange
        default: return .secondary
        }
    }
}

/// An attachment staged in memory before being sent and saved to disk.
nonisolated struct PendingAttachment: Identifiable, Sendable {
    let id: UUID
    let filename: String
    let mimeType: String
    let kind: ChatAttachment.Kind
    let data: Data
    let extractedText: String?
    let fileExtension: String

    var byteCount: Int { data.count }

    var displayExtension: String {
        let ext = (filename as NSString).pathExtension.uppercased()
        if !ext.isEmpty { return ext }
        return fileExtension.uppercased()
    }

    var formattedSize: String {
        ByteCountFormatter.string(fromByteCount: Int64(byteCount), countStyle: .file)
    }

    var asGeminiMedia: GeminiInlineMedia {
        GeminiInlineMedia(
            mimeType: mimeType,
            data: data,
            displayName: filename,
            extractedText: extractedText
        )
    }

    var systemImageName: String {
        if kind == .image { return "photo" }
        switch fileExtension.lowercased() {
        case "pdf": return "doc.richtext"
        case "docx", "rtf", "rtfd", "md", "markdown", "txt", "tex": return "doc.text"
        case "xlsx", "csv", "tsv": return "tablecells"
        case "pptx": return "rectangle.on.rectangle"
        case "json", "xml", "plist", "yaml", "yml", "toml", "ini", "cfg", "conf", "env": return "curlybraces"
        case "html", "htm", "xhtml", "css", "scss", "js", "jsx", "ts", "tsx",
             "swift", "py", "java", "kt", "c", "cpp", "cc", "h", "hpp", "m", "mm",
             "go", "rs", "rb", "php", "sh", "sql", "r":
            return "chevron.left.forwardslash.chevron.right"
        default: return "doc"
        }
    }
}

// MARK: - Errors
nonisolated enum MediaAttachmentError: LocalizedError, Equatable, Sendable {
    case videoNotSupported
    case audioNotSupported
    case unsupportedFileType(String)
    case unreadableFile(String)
    case emptyFile(String)
    case fileTooLarge(String, maxMB: Int)
    case tooManyAttachments(max: Int)
    case unsupportedOfficeFormat(String)

    var errorDescription: String? {
        switch self {
        case .videoNotSupported:
            return "Video files aren't supported. Please attach a photo or a supported document."
        case .audioNotSupported:
            return "Audio files aren't supported. Please attach a photo or a supported document."
        case .unsupportedFileType(let name):
            return "\"\(name)\" isn't a supported file type. Please attach a photo or a document (PDF, DOCX, XLSX, PPTX, RTF, TXT, Markdown, CSV, JSON, XML, HTML, or code)."
        case .unreadableFile(let name):
            return "Couldn't read \"\(name)\". The file may be corrupted or password-protected."
        case .emptyFile(let name):
            return "\"\(name)\" appears to be empty."
        case .fileTooLarge(let name, let maxMB):
            return "\"\(name)\" is too large. Please keep files under \(maxMB) MB."
        case .tooManyAttachments(let max):
            return "You can attach up to \(max) items per message."
        case .unsupportedOfficeFormat(let name):
            return "\"\(name)\" uses a legacy Office format. Please convert it to a modern format (.docx, .xlsx, .pptx) or PDF and try again."
        }
    }
}

// MARK: - Validation & Processing
nonisolated enum MediaAttachmentProcessor {
    static let maxAttachmentsPerMessage = 5
    static let maxDocumentBytes = 20 * 1024 * 1024      // 20 MB for PDF / binary docs
    static let maxImageInputBytes = 30 * 1024 * 1024    // 30 MB raw before downscaling
    static let maxInlineImageBytes = 4 * 1024 * 1024    // 4 MB inline payload target
    static let maxImagePixelDimension: CGFloat = 2048
    static let maxExtractedCharacters = 200_000
    private static let maxZipEntryBytes = 15 * 1024 * 1024

    private static let videoExtensions: Set<String> = [
        "mp4", "mov", "m4v", "avi", "mkv", "webm", "wmv", "flv", "3gp", "3g2", "mts", "m2ts", "ogv"
    ]

    private static let audioExtensions: Set<String> = [
        "mp3", "m4a", "wav", "aac", "flac", "ogg", "oga", "aiff", "aif", "wma", "caf", "opus", "amr", "mid", "midi"
    ]

    private static let imageMIMEsByExtension: [String: String] = [
        "jpg": "image/jpeg",
        "jpeg": "image/jpeg",
        "png": "image/png",
        "webp": "image/webp",
        "heic": "image/heic",
        "heif": "image/heif",
        "gif": "image/gif",
        "avif": "image/avif",
        "tif": "image/tiff",
        "tiff": "image/tiff",
        "bmp": "image/bmp"
    ]

    private static let nativeGeminiImageMIMEs: Set<String> = [
        "image/jpeg", "image/png", "image/webp", "image/heic", "image/heif", "image/gif", "image/avif"
    ]

    private static let textExtensions: Set<String> = [
        "txt", "text", "md", "markdown", "csv", "tsv", "json", "jsonl", "xml",
        "html", "htm", "xhtml", "css", "scss", "sass", "less",
        "yaml", "yml", "toml", "ini", "cfg", "conf", "env", "properties", "plist",
        "log", "sql", "svg", "tex", "srt", "vtt", "eml", "ics", "vcf",
        "swift", "py", "js", "mjs", "cjs", "jsx", "ts", "tsx", "java", "kt", "kts",
        "c", "cc", "cpp", "cxx", "h", "hh", "hpp", "m", "mm", "cs", "go", "rs",
        "rb", "php", "pl", "r", "scala", "sh", "bash", "zsh", "fish", "bat", "ps1",
        "graphql", "gql", "proto", "dockerfile", "makefile", "gradle"
    ]

    private static let textMIMEsByExtension: [String: String] = [
        "txt": "text/plain",
        "text": "text/plain",
        "log": "text/plain",
        "md": "text/markdown",
        "markdown": "text/markdown",
        "csv": "text/csv",
        "tsv": "text/tab-separated-values",
        "json": "application/json",
        "jsonl": "application/json",
        "xml": "application/xml",
        "html": "text/html",
        "htm": "text/html",
        "xhtml": "application/xhtml+xml",
        "css": "text/css",
        "yaml": "text/yaml",
        "yml": "text/yaml",
        "svg": "image/svg+xml",
        "plist": "application/x-plist",
        "rtf": "application/rtf"
    ]

    /// All UTTypes supported by the app (shared with Shortcuts `Ask Siri about [File]`).
    static let supportedContentTypes: [UTType] = {
        var types: [UTType] = [
            // Images
            .jpeg, .png, .heic, .heif, .webP, .gif, .tiff, .bmp,
            // Documents & PDF
            .pdf, .rtf, .rtfd,
            // Plain text, markup, data, & code
            .plainText, .utf8PlainText,
            .commaSeparatedText, .tabSeparatedText,
            .json, .xml, .html, .yaml, .propertyList,
            .sourceCode, .swiftSource, .pythonScript, .javaScript,
            .cSource, .cPlusPlusSource, .cHeader, .objectiveCSource,
            .shellScript, .script, .svg
        ]
        let extraExtensions = [
            "avif", "docx", "xlsx", "pptx", "md", "markdown", "txt", "csv", "tsv",
            "json", "xml", "html", "xhtml", "yaml", "yml", "toml", "ini", "sql", "log",
            "ts", "tsx", "jsx", "css", "scss", "kt", "java", "go", "rs", "rb", "php",
            "r", "tex", "srt", "vtt"
        ]
        for ext in extraExtensions {
            if let type = UTType(filenameExtension: ext), !types.contains(type) {
                types.append(type)
            }
        }
        return types
    }()

    /// Processes a picked file URL (handles security-scoped access automatically).
    static func processFileURL(_ url: URL) throws -> PendingAttachment {
        let accessed = url.startAccessingSecurityScopedResource()
        defer { if accessed { url.stopAccessingSecurityScopedResource() } }

        let filename = url.lastPathComponent.isEmpty ? "file" : url.lastPathComponent
        let ext = url.pathExtension.lowercased()
        let resourceValues = try? url.resourceValues(forKeys: [.contentTypeKey, .isDirectoryKey])
        let contentType = resourceValues?.contentType ?? UTType(filenameExtension: ext)

        // Check video/audio/unsupported before even reading potentially huge files into RAM.
        try validateNotRejectedMedia(contentType: contentType, ext: ext, filename: filename)

        if resourceValues?.isDirectory == true {
            if ext == "rtfd" {
                let attributed = try NSAttributedString(
                    url: url,
                    options: [.documentType: NSAttributedString.DocumentType.rtfd],
                    documentAttributes: nil
                )
                let text = normalizeExtractedText(attributed.string)
                guard !text.isEmpty else { throw MediaAttachmentError.emptyFile(filename) }
                let textData = Data(text.utf8)
                return PendingAttachment(
                    id: UUID(),
                    filename: filename,
                    mimeType: "text/plain",
                    kind: .document,
                    data: textData,
                    extractedText: text,
                    fileExtension: "txt"
                )
            }
            throw MediaAttachmentError.unsupportedFileType(filename)
        }

        // Check file size before loading into memory when possible.
        if let attrs = try? FileManager.default.attributesOfItem(atPath: url.path),
           let fileSize = attrs[.size] as? NSNumber {
            let maxBytes = isImageType(contentType: contentType, ext: ext) ? maxImageInputBytes : maxDocumentBytes
            if fileSize.intValue > maxBytes {
                throw MediaAttachmentError.fileTooLarge(filename, maxMB: maxBytes / (1024 * 1024))
            }
        }

        guard let data = try? Data(contentsOf: url) else {
            throw MediaAttachmentError.unreadableFile(filename)
        }
        return try processData(data, filename: filename, contentType: contentType)
    }

    /// Processes raw bytes + metadata (used by PhotosPicker, IntentFile, and File URLs).
    static func processData(_ data: Data, filename rawFilename: String, contentType rawType: UTType?) throws -> PendingAttachment {
        let trimmedName = rawFilename.trimmingCharacters(in: .whitespacesAndNewlines)
        let extFromName = (trimmedName as NSString).pathExtension.lowercased()
        let contentType = rawType ?? (!extFromName.isEmpty ? UTType(filenameExtension: extFromName) : nil)
        let resolvedExt = !extFromName.isEmpty ? extFromName : (contentType?.preferredFilenameExtension?.lowercased() ?? "")
        let filename: String = {
            if !trimmedName.isEmpty {
                if extFromName.isEmpty, !resolvedExt.isEmpty {
                    return "\(trimmedName).\(resolvedExt)"
                }
                return trimmedName
            }
            return resolvedExt.isEmpty ? "attachment" : "attachment.\(resolvedExt)"
        }()

        // 1. Explicitly reject videos and audio immediately.
        try validateNotRejectedMedia(contentType: contentType, ext: resolvedExt, filename: filename)

        guard !data.isEmpty else {
            throw MediaAttachmentError.emptyFile(filename)
        }

        // 2. Reject legacy binary Office formats with a clear conversion hint.
        if ["doc", "xls", "ppt"].contains(resolvedExt) {
            throw MediaAttachmentError.unsupportedOfficeFormat(filename)
        }

        // 3. Images (PNG, JPEG, WEBP, HEIC/HEIF, GIF, TIFF, BMP, AVIF).
        if isImageType(contentType: contentType, ext: resolvedExt) {
            if data.count > maxImageInputBytes {
                throw MediaAttachmentError.fileTooLarge(filename, maxMB: maxImageInputBytes / (1024 * 1024))
            }
            return try prepareImage(data, filename: filename, ext: resolvedExt, contentType: contentType)
        }

        // Non-image document size guard.
        if data.count > maxDocumentBytes {
            throw MediaAttachmentError.fileTooLarge(filename, maxMB: maxDocumentBytes / (1024 * 1024))
        }

        // 4. PDF (sent directly to Gemini via inlineData).
        if resolvedExt == "pdf" || contentType == .pdf || contentType?.conforms(to: .pdf) == true {
            return PendingAttachment(
                id: UUID(),
                filename: ensureExtension(filename, ext: "pdf"),
                mimeType: "application/pdf",
                kind: .document,
                data: data,
                extractedText: nil,
                fileExtension: "pdf"
            )
        }

        // 5. Modern Microsoft Office documents (extract XML text cleanly in-app).
        if resolvedExt == "docx" || contentType?.identifier == "org.openxmlformats.wordprocessingml.document" {
            let text = try OfficeTextExtractor.extractDOCX(from: data, filename: filename)
            return makeDocumentAttachment(data: data, filename: ensureExtension(filename, ext: "docx"), ext: "docx", mimeType: "application/vnd.openxmlformats-officedocument.wordprocessingml.document", extractedText: text)
        }
        if resolvedExt == "xlsx" || contentType?.identifier == "org.openxmlformats.spreadsheetml.sheet" {
            let text = try OfficeTextExtractor.extractXLSX(from: data, filename: filename)
            return makeDocumentAttachment(data: data, filename: ensureExtension(filename, ext: "xlsx"), ext: "xlsx", mimeType: "application/vnd.openxmlformats-officedocument.spreadsheetml.sheet", extractedText: text)
        }
        if resolvedExt == "pptx" || contentType?.identifier == "org.openxmlformats.presentationml.presentation" {
            let text = try OfficeTextExtractor.extractPPTX(from: data, filename: filename)
            return makeDocumentAttachment(data: data, filename: ensureExtension(filename, ext: "pptx"), ext: "pptx", mimeType: "application/vnd.openxmlformats-officedocument.presentationml.presentation", extractedText: text)
        }

        // 6. RTF.
        if resolvedExt == "rtf" || contentType?.conforms(to: .rtf) == true {
            guard let attributed = try? NSAttributedString(
                data: data,
                options: [.documentType: NSAttributedString.DocumentType.rtf],
                documentAttributes: nil
            ) else {
                throw MediaAttachmentError.unreadableFile(filename)
            }
            let text = normalizeExtractedText(attributed.string)
            guard !text.isEmpty else { throw MediaAttachmentError.emptyFile(filename) }
            return makeDocumentAttachment(data: data, filename: ensureExtension(filename, ext: "rtf"), ext: "rtf", mimeType: "application/rtf", extractedText: text)
        }

        // 7. Text, Markdown, CSV, JSON, XML, HTML, YAML, plist, source code, etc.
        if isTextDocumentType(contentType: contentType, ext: resolvedExt) {
            let text = try decodeText(from: data, filename: filename, ext: resolvedExt)
            let finalExt = resolvedExt.isEmpty ? "txt" : resolvedExt
            let mime = textMIMEsByExtension[finalExt] ?? contentType?.preferredMIMEType ?? "text/plain"
            return makeDocumentAttachment(
                data: data,
                filename: ensureExtension(filename, ext: finalExt),
                ext: finalExt,
                mimeType: mime,
                extractedText: text
            )
        }

        // 8. Anything else is explicitly unsupported.
        throw MediaAttachmentError.unsupportedFileType(filename)
    }

    static func defaultPrompt(for attachments: [PendingAttachment]) -> String {
        guard !attachments.isEmpty else { return "" }
        if attachments.count == 1 {
            return attachments[0].kind == .image
                ? "What is in this image?"
                : "Summarize and analyze this file."
        }
        let allImages = attachments.allSatisfy { $0.kind == .image }
        return allImages ? "What is in these images?" : "Summarize and analyze these files."
    }

    // MARK: - Helpers
    private static func validateNotRejectedMedia(contentType: UTType?, ext: String, filename: String) throws {
        if videoExtensions.contains(ext) {
            throw MediaAttachmentError.videoNotSupported
        }
        if audioExtensions.contains(ext) {
            throw MediaAttachmentError.audioNotSupported
        }
        if let contentType {
            if contentType.conforms(to: .video)
                || contentType.conforms(to: .movie)
                || contentType.conforms(to: .audiovisualContent) {
                throw MediaAttachmentError.videoNotSupported
            }
            if contentType.conforms(to: .audio) {
                throw MediaAttachmentError.audioNotSupported
            }
        }
    }

    private static func isImageType(contentType: UTType?, ext: String) -> Bool {
        if imageMIMEsByExtension[ext] != nil { return true }
        if ext == "svg" { return false } // handled as text/xml
        if let contentType {
            let supportedImages: [UTType] = [.jpeg, .png, .heic, .heif, .webP, .gif, .tiff, .bmp]
            if supportedImages.contains(where: { contentType.conforms(to: $0) }) { return true }
            if contentType.identifier == "public.avif" { return true }
        }
        return false
    }

    private static func isTextDocumentType(contentType: UTType?, ext: String) -> Bool {
        if textExtensions.contains(ext) { return true }
        // Handle files like "Dockerfile" or "Makefile" without extensions
        if ["dockerfile", "makefile", "readme", "license"].contains(ext) { return true }
        if let contentType {
            let textConforming: [UTType] = [
                .plainText, .utf8PlainText, .text,
                .commaSeparatedText, .tabSeparatedText,
                .json, .xml, .html, .yaml, .propertyList,
                .sourceCode, .script, .shellScript, .svg
            ]
            if textConforming.contains(where: { contentType.conforms(to: $0) }) {
                return true
            }
        }
        return false
    }

    private static func ensureExtension(_ filename: String, ext: String) -> String {
        if !(filename as NSString).pathExtension.isEmpty || ext.isEmpty { return filename }
        return "\(filename).\(ext)"
    }

    private static func sniffImageMIMEAndExtension(from data: Data) -> (mimeType: String, ext: String)? {
        let bytes = [UInt8](data.prefix(16))
        guard bytes.count >= 4 else { return nil }
        if bytes.starts(with: [0xFF, 0xD8, 0xFF]) { return ("image/jpeg", "jpg") }
        if bytes.starts(with: [0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A]) { return ("image/png", "png") }
        if bytes.starts(with: [0x47, 0x49, 0x46, 0x38]) { return ("image/gif", "gif") }
        if bytes.count >= 12,
           bytes[0...3] == [0x52, 0x49, 0x46, 0x46],
           bytes[8...11] == [0x57, 0x45, 0x42, 0x50] {
            return ("image/webp", "webp")
        }
        if bytes.starts(with: [0x42, 0x4D]) { return ("image/bmp", "bmp") }
        if bytes.starts(with: [0x49, 0x49, 0x2A, 0x00]) || bytes.starts(with: [0x4D, 0x4D, 0x00, 0x2A]) {
            return ("image/tiff", "tiff")
        }
        if bytes.count >= 12, bytes[4...7] == [0x66, 0x74, 0x79, 0x70] {
            let brand = String(bytes: bytes[8...11], encoding: .ascii)?.lowercased() ?? ""
            if brand == "avif" || brand == "avis" { return ("image/avif", "avif") }
            if ["heic", "heix", "hevc", "hevx"].contains(brand) { return ("image/heic", "heic") }
            if ["heif", "mif1", "msf1"].contains(brand) { return ("image/heif", "heif") }
        }
        return nil
    }

    private static func prepareImage(_ data: Data, filename: String, ext: String, contentType: UTType?) throws -> PendingAttachment {
        let sniffed = sniffImageMIMEAndExtension(from: data)
        let detectedMIME = sniffed?.mimeType ?? imageMIMEsByExtension[ext] ?? contentType?.preferredMIMEType ?? "image/jpeg"
        let detectedExt = sniffed?.ext ?? (!ext.isEmpty ? ext : (contentType?.preferredFilenameExtension?.lowercased() ?? "jpg"))
        guard let uiImage = UIImage(data: data) else {
            throw MediaAttachmentError.unreadableFile(filename)
        }

        let maxDim = max(uiImage.size.width * uiImage.scale, uiImage.size.height * uiImage.scale)
        let shouldReencode = !nativeGeminiImageMIMEs.contains(detectedMIME)
            || data.count > maxInlineImageBytes
            || maxDim > maxImagePixelDimension

        if !shouldReencode {
            let baseName = (filename as NSString).deletingPathExtension
            let resolvedFilename = baseName.isEmpty ? "photo.\(detectedExt)" : "\(baseName).\(detectedExt)"
            return PendingAttachment(
                id: UUID(),
                filename: resolvedFilename,
                mimeType: detectedMIME,
                kind: .image,
                data: data,
                extractedText: nil,
                fileExtension: detectedExt
            )
        }

        let resized = downscaleImageIfNeeded(uiImage, maxPixelDimension: maxImagePixelDimension)
        guard let jpegData = resized.jpegData(compressionQuality: 0.85)
                ?? resized.jpegData(compressionQuality: 0.7) else {
            throw MediaAttachmentError.unreadableFile(filename)
        }

        let finalData: Data
        if jpegData.count > maxInlineImageBytes, let compressed = resized.jpegData(compressionQuality: 0.65) {
            finalData = compressed
        } else {
            finalData = jpegData
        }

        guard finalData.count <= maxDocumentBytes else {
            throw MediaAttachmentError.fileTooLarge(filename, maxMB: maxDocumentBytes / (1024 * 1024))
        }

        let baseName = (filename as NSString).deletingPathExtension
        let newName = baseName.isEmpty ? "image.jpg" : "\(baseName).jpg"
        return PendingAttachment(
            id: UUID(),
            filename: newName,
            mimeType: "image/jpeg",
            kind: .image,
            data: finalData,
            extractedText: nil,
            fileExtension: "jpg"
        )
    }

    private static func downscaleImageIfNeeded(_ image: UIImage, maxPixelDimension: CGFloat) -> UIImage {
        let pixelWidth = image.size.width * image.scale
        let pixelHeight = image.size.height * image.scale
        let largest = max(pixelWidth, pixelHeight)
        guard largest > maxPixelDimension, largest > 0 else { return image }

        let ratio = maxPixelDimension / largest
        let newSize = CGSize(width: floor(pixelWidth * ratio), height: floor(pixelHeight * ratio))
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        format.opaque = true
        return UIGraphicsImageRenderer(size: newSize, format: format).image { _ in
            image.draw(in: CGRect(origin: .zero, size: newSize))
        }
    }

    private static func decodeText(from data: Data, filename: String, ext: String) throws -> String {
        let decoded: String?
        if let utf8 = String(data: data, encoding: .utf8) {
            decoded = utf8
        } else if ext == "plist",
                  let plist = try? PropertyListSerialization.propertyList(from: data, format: nil),
                  let xmlData = try? PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0),
                  let xmlString = String(data: xmlData, encoding: .utf8) {
            decoded = xmlString
        } else if let utf16 = String(data: data, encoding: .utf16) {
            decoded = utf16
        } else if let latin1 = String(data: data, encoding: .isoLatin1) {
            decoded = latin1
        } else {
            decoded = nil
        }

        guard let text = decoded else {
            throw MediaAttachmentError.unreadableFile(filename)
        }
        let normalized = normalizeExtractedText(text)
        guard !normalized.isEmpty else {
            throw MediaAttachmentError.emptyFile(filename)
        }
        return normalized
    }

    private static func makeDocumentAttachment(
        data: Data,
        filename: String,
        ext: String,
        mimeType: String,
        extractedText: String
    ) -> PendingAttachment {
        PendingAttachment(
            id: UUID(),
            filename: filename,
            mimeType: mimeType,
            kind: .document,
            data: data,
            extractedText: extractedText,
            fileExtension: ext
        )
    }

    fileprivate static func normalizeExtractedText(_ raw: String) -> String {
        let cleaned = raw
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        if cleaned.count <= maxExtractedCharacters {
            return cleaned
        }
        let index = cleaned.index(cleaned.startIndex, offsetBy: maxExtractedCharacters)
        return String(cleaned[..<index]) + "\n\n[Truncated due to length]"
    }

    fileprivate static var zipEntryLimit: Int { maxZipEntryBytes }
}

// MARK: - Minimal Office Document Text Extractor (DOCX / XLSX / PPTX)
private nonisolated enum OfficeTextExtractor {
    static func extractDOCX(from data: Data, filename: String) throws -> String {
        guard let zip = MiniZIPReader(data: data),
              let documentXML = zip.entryData(named: "word/document.xml") else {
            throw MediaAttachmentError.unreadableFile(filename)
        }
        let parser = SimpleXMLTextParser(textTag: "t", paragraphEndTags: ["p"], lineBreakTags: ["br", "cr"], tabTags: ["tab"])
        let text = MediaAttachmentProcessor.normalizeExtractedText(parser.parse(documentXML))
        guard !text.isEmpty else { throw MediaAttachmentError.emptyFile(filename) }
        return text
    }

    static func extractPPTX(from data: Data, filename: String) throws -> String {
        guard let zip = MiniZIPReader(data: data) else {
            throw MediaAttachmentError.unreadableFile(filename)
        }
        let slideNames = zip.entryNames
            .filter { $0.hasPrefix("ppt/slides/slide") && $0.hasSuffix(".xml") }
            .sorted { $0.localizedStandardCompare($1) == .orderedAscending }
        guard !slideNames.isEmpty else {
            throw MediaAttachmentError.unreadableFile(filename)
        }

        var sections: [String] = []
        for (idx, name) in slideNames.enumerated() {
            guard let xml = zip.entryData(named: name) else { continue }
            let parser = SimpleXMLTextParser(textTag: "t", paragraphEndTags: ["p"], lineBreakTags: ["br"], tabTags: [])
            let body = parser.parse(xml).trimmingCharacters(in: .whitespacesAndNewlines)
            if !body.isEmpty {
                sections.append("Slide \(idx + 1):\n\(body)")
            }
        }
        let combined = MediaAttachmentProcessor.normalizeExtractedText(sections.joined(separator: "\n\n"))
        guard !combined.isEmpty else { throw MediaAttachmentError.emptyFile(filename) }
        return combined
    }

    static func extractXLSX(from data: Data, filename: String) throws -> String {
        guard let zip = MiniZIPReader(data: data) else {
            throw MediaAttachmentError.unreadableFile(filename)
        }
        let sharedStrings: [String]
        if let sharedData = zip.entryData(named: "xl/sharedStrings.xml") {
            sharedStrings = XLSXSharedStringsParser().parse(sharedData)
        } else {
            sharedStrings = []
        }

        let sheetNames = zip.entryNames
            .filter { $0.hasPrefix("xl/worksheets/sheet") && $0.hasSuffix(".xml") }
            .sorted { $0.localizedStandardCompare($1) == .orderedAscending }
        guard !sheetNames.isEmpty else {
            throw MediaAttachmentError.unreadableFile(filename)
        }

        var sheets: [String] = []
        for (idx, name) in sheetNames.enumerated() {
            guard let xml = zip.entryData(named: name) else { continue }
            let rows = XLSXSheetParser(sharedStrings: sharedStrings).parse(xml)
            if !rows.isEmpty {
                sheets.append("Sheet \(idx + 1):\n" + rows.joined(separator: "\n"))
            }
        }
        let combined = MediaAttachmentProcessor.normalizeExtractedText(sheets.joined(separator: "\n\n"))
        guard !combined.isEmpty else { throw MediaAttachmentError.emptyFile(filename) }
        return combined
    }
}

private nonisolated final class MiniZIPReader {
    private struct Entry {
        let compressionMethod: UInt16
        let compressedSize: Int
        let uncompressedSize: Int
        let localHeaderOffset: Int
    }

    private let bytes: [UInt8]
    private var entries: [String: Entry] = [:]

    var entryNames: [String] { Array(entries.keys) }

    init?(data: Data) {
        let bytes = [UInt8](data)
        guard bytes.count >= 22 else { return nil }
        self.bytes = bytes
        guard parseCentralDirectory() else { return nil }
    }

    func entryData(named name: String) -> Data? {
        guard let entry = entries[name] else { return nil }
        let local = entry.localHeaderOffset
        guard local + 30 <= bytes.count, readUInt32(at: local) == 0x04034b50 else { return nil }
        let nameLen = Int(readUInt16(at: local + 26))
        let extraLen = Int(readUInt16(at: local + 28))
        let dataStart = local + 30 + nameLen + extraLen
        let dataEnd = dataStart + entry.compressedSize
        guard dataEnd <= bytes.count, entry.uncompressedSize <= MediaAttachmentProcessor.zipEntryLimit else {
            return nil
        }

        if entry.compressionMethod == 0 {
            return Data(bytes[dataStart..<dataEnd])
        } else if entry.compressionMethod == 8 {
            let expectedSize = max(entry.uncompressedSize, 1)
            var output = [UInt8](repeating: 0, count: expectedSize)
            let decodedCount: Int = bytes[dataStart..<dataEnd].withUnsafeBufferPointer { src in
                guard let srcBase = src.baseAddress else { return 0 }
                return output.withUnsafeMutableBufferPointer { dst in
                    guard let dstBase = dst.baseAddress else { return 0 }
                    return compression_decode_buffer(
                        dstBase,
                        expectedSize,
                        srcBase,
                        src.count,
                        nil,
                        COMPRESSION_ZLIB
                    )
                }
            }
            guard decodedCount > 0 else { return nil }
            return Data(output.prefix(decodedCount))
        }
        return nil
    }

    private func parseCentralDirectory() -> Bool {
        let searchStart = max(0, bytes.count - 65_557)
        var eocdOffset: Int?
        var i = bytes.count - 22
        while i >= searchStart {
            if readUInt32(at: i) == 0x06054b50 {
                eocdOffset = i
                break
            }
            i -= 1
        }
        guard let eocd = eocdOffset, eocd + 22 <= bytes.count else { return false }

        let entryCount = Int(readUInt16(at: eocd + 10))
        let cdOffset = Int(readUInt32(at: eocd + 16))
        guard cdOffset < bytes.count else { return false }

        var offset = cdOffset
        for _ in 0..<entryCount {
            guard offset + 46 <= bytes.count, readUInt32(at: offset) == 0x02014b50 else { break }
            let method = readUInt16(at: offset + 10)
            let compressedSize = Int(readUInt32(at: offset + 20))
            let uncompressedSize = Int(readUInt32(at: offset + 24))
            let nameLen = Int(readUInt16(at: offset + 28))
            let extraLen = Int(readUInt16(at: offset + 30))
            let commentLen = Int(readUInt16(at: offset + 32))
            let localHeaderOffset = Int(readUInt32(at: offset + 42))

            let nameStart = offset + 46
            let nameEnd = nameStart + nameLen
            guard nameEnd <= bytes.count else { break }

            if let name = String(bytes: bytes[nameStart..<nameEnd], encoding: .utf8) {
                entries[name] = Entry(
                    compressionMethod: method,
                    compressedSize: compressedSize,
                    uncompressedSize: uncompressedSize,
                    localHeaderOffset: localHeaderOffset
                )
            }
            offset = nameEnd + extraLen + commentLen
        }
        return !entries.isEmpty
    }

    private func readUInt16(at offset: Int) -> UInt16 {
        UInt16(bytes[offset]) | (UInt16(bytes[offset + 1]) << 8)
    }

    private func readUInt32(at offset: Int) -> UInt32 {
        UInt32(bytes[offset])
            | (UInt32(bytes[offset + 1]) << 8)
            | (UInt32(bytes[offset + 2]) << 16)
            | (UInt32(bytes[offset + 3]) << 24)
    }
}

private nonisolated final class SimpleXMLTextParser: NSObject, XMLParserDelegate {
    private let textTag: String
    private let paragraphEndTags: Set<String>
    private let lineBreakTags: Set<String>
    private let tabTags: Set<String>

    private var insideText = false
    private var output = ""

    init(textTag: String, paragraphEndTags: Set<String>, lineBreakTags: Set<String>, tabTags: Set<String>) {
        self.textTag = textTag
        self.paragraphEndTags = paragraphEndTags
        self.lineBreakTags = lineBreakTags
        self.tabTags = tabTags
    }

    func parse(_ data: Data) -> String {
        output = ""
        let parser = XMLParser(data: data)
        parser.delegate = self
        parser.parse()
        return output
    }

    private func localName(_ elementName: String) -> String {
        if let colon = elementName.lastIndex(of: ":") {
            return String(elementName[elementName.index(after: colon)...])
        }
        return elementName
    }

    func parser(_ parser: XMLParser, didStartElement elementName: String, namespaceURI: String?, qualifiedName qName: String?, attributes attributeDict: [String: String] = [:]) {
        let local = localName(elementName)
        if local == textTag { insideText = true }
        else if lineBreakTags.contains(local) { output.append("\n") }
        else if tabTags.contains(local) { output.append("\t") }
    }

    func parser(_ parser: XMLParser, foundCharacters string: String) {
        if insideText { output.append(string) }
    }

    func parser(_ parser: XMLParser, didEndElement elementName: String, namespaceURI: String?, qualifiedName qName: String?) {
        let local = localName(elementName)
        if local == textTag { insideText = false }
        else if paragraphEndTags.contains(local) {
            if !output.hasSuffix("\n") { output.append("\n") }
        }
    }
}

private nonisolated final class XLSXSharedStringsParser: NSObject, XMLParserDelegate {
    private var strings: [String] = []
    private var current = ""
    private var insideItem = false
    private var insideText = false

    func parse(_ data: Data) -> [String] {
        strings = []
        let parser = XMLParser(data: data)
        parser.delegate = self
        parser.parse()
        return strings
    }

    private func localName(_ name: String) -> String {
        name.split(separator: ":").last.map(String.init) ?? name
    }

    func parser(_ parser: XMLParser, didStartElement elementName: String, namespaceURI: String?, qualifiedName qName: String?, attributes attributeDict: [String: String] = [:]) {
        let local = localName(elementName)
        if local == "si" { insideItem = true; current = "" }
        else if insideItem && local == "t" { insideText = true }
    }

    func parser(_ parser: XMLParser, foundCharacters string: String) {
        if insideText { current.append(string) }
    }

    func parser(_ parser: XMLParser, didEndElement elementName: String, namespaceURI: String?, qualifiedName qName: String?) {
        let local = localName(elementName)
        if local == "t" { insideText = false }
        else if local == "si" {
            strings.append(current)
            insideItem = false
        }
    }
}

private nonisolated final class XLSXSheetParser: NSObject, XMLParserDelegate {
    private let sharedStrings: [String]
    private var rows: [String] = []
    private var currentRow: [String] = []
    private var currentCellType: String?
    private var currentValue = ""
    private var captureValue = false

    init(sharedStrings: [String]) {
        self.sharedStrings = sharedStrings
    }

    func parse(_ data: Data) -> [String] {
        rows = []
        let parser = XMLParser(data: data)
        parser.delegate = self
        parser.parse()
        return rows
    }

    private func localName(_ name: String) -> String {
        name.split(separator: ":").last.map(String.init) ?? name
    }

    func parser(_ parser: XMLParser, didStartElement elementName: String, namespaceURI: String?, qualifiedName qName: String?, attributes attributeDict: [String: String] = [:]) {
        let local = localName(elementName)
        switch local {
        case "row":
            currentRow = []
        case "c":
            currentCellType = attributeDict["t"]
            currentValue = ""
        case "v", "t":
            captureValue = true
        default:
            break
        }
    }

    func parser(_ parser: XMLParser, foundCharacters string: String) {
        if captureValue { currentValue.append(string) }
    }

    func parser(_ parser: XMLParser, didEndElement elementName: String, namespaceURI: String?, qualifiedName qName: String?) {
        let local = localName(elementName)
        switch local {
        case "v", "t":
            captureValue = false
        case "c":
            if currentCellType == "s", let index = Int(currentValue), sharedStrings.indices.contains(index) {
                currentRow.append(sharedStrings[index])
            } else {
                currentRow.append(currentValue)
            }
            currentCellType = nil
        case "row":
            if currentRow.contains(where: { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }) {
                rows.append(currentRow.joined(separator: "\t"))
            }
        default:
            break
        }
    }
}

// MARK: - Persistence Store (iPhone only, keyed by chatID + turnIndex like EntityExtractionStore)
@MainActor
final class ChatAttachmentStore: ObservableObject {
    static let shared = ChatAttachmentStore()

    @Published private(set) var entries: [String: [ChatAttachment]] = [:]

    private let documentsURL: URL
    private let attachmentsDirURL: URL
    private let indexFileURL: URL

    private init() {
        documentsURL = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        attachmentsDirURL = documentsURL.appendingPathComponent("chat_attachments", isDirectory: true)
        indexFileURL = documentsURL.appendingPathComponent("chat_attachments_index.json")
        try? FileManager.default.createDirectory(at: attachmentsDirURL, withIntermediateDirectories: true)
        load()
    }

    static func storageKey(chatID: UUID, turnIndex: Int) -> String {
        "\(chatID.uuidString)|\(turnIndex)"
    }

    func attachments(forChatID chatID: UUID, turnIndex: Int) -> [ChatAttachment] {
        entries[Self.storageKey(chatID: chatID, turnIndex: turnIndex)] ?? []
    }

    func savePending(_ pending: [PendingAttachment], forChatID chatID: UUID, turnIndex: Int) {
        guard !pending.isEmpty else { return }
        try? FileManager.default.createDirectory(at: attachmentsDirURL, withIntermediateDirectories: true)

        var saved: [ChatAttachment] = []
        for item in pending {
            let ext = item.fileExtension.isEmpty ? (item.kind == .image ? "jpg" : "dat") : item.fileExtension
            let localName = "\(item.id.uuidString).\(ext)"
            let fileURL = attachmentsDirURL.appendingPathComponent(localName)
            guard (try? item.data.write(to: fileURL, options: .atomic)) != nil else { continue }

            var textFileName: String?
            if let extracted = item.extractedText, !extracted.isEmpty {
                let sidecarName = "\(item.id.uuidString).extracted.txt"
                let sidecarURL = attachmentsDirURL.appendingPathComponent(sidecarName)
                if (try? Data(extracted.utf8).write(to: sidecarURL, options: .atomic)) != nil {
                    textFileName = sidecarName
                }
            }

            saved.append(
                ChatAttachment(
                    id: item.id,
                    filename: item.filename,
                    mimeType: item.mimeType,
                    kind: item.kind,
                    localFileName: localName,
                    extractedTextFileName: textFileName,
                    byteCount: item.byteCount,
                    createdAt: Date()
                )
            )
        }

        guard !saved.isEmpty else { return }
        entries[Self.storageKey(chatID: chatID, turnIndex: turnIndex)] = saved
        saveIndex()
    }

    func fileURL(for attachment: ChatAttachment) -> URL {
        attachmentsDirURL.appendingPathComponent(attachment.localFileName)
    }

    func image(for attachment: ChatAttachment) -> UIImage? {
        guard attachment.kind == .image else { return nil }
        return UIImage(contentsOfFile: fileURL(for: attachment).path)
    }

    func geminiMedia(forChatID chatID: UUID, turnIndex: Int) -> [GeminiInlineMedia] {
        let items = attachments(forChatID: chatID, turnIndex: turnIndex)
        return items.compactMap { attachment in
            let url = fileURL(for: attachment)
            guard let data = try? Data(contentsOf: url) else { return nil }
            let extractedText: String? = attachment.extractedTextFileName.flatMap { name in
                let textURL = attachmentsDirURL.appendingPathComponent(name)
                return try? String(contentsOf: textURL, encoding: .utf8)
            }
            return GeminiInlineMedia(
                mimeType: attachment.mimeType,
                data: data,
                displayName: attachment.filename,
                extractedText: extractedText
            )
        }
    }

    /// Maps indices inside `historySlice` (which is `turns.suffix(maxHistoryTurns)`) to their saved media.
    func historyMedia(forChatID chatID: UUID, totalTurnCount: Int, historyCount: Int) -> [Int: [GeminiInlineMedia]] {
        guard historyCount > 0, totalTurnCount >= historyCount else { return [:] }
        let startOffset = totalTurnCount - historyCount
        var map: [Int: [GeminiInlineMedia]] = [:]
        for sliceIndex in 0..<historyCount {
            let absoluteIndex = startOffset + sliceIndex
            let media = geminiMedia(forChatID: chatID, turnIndex: absoluteIndex)
            if !media.isEmpty {
                map[sliceIndex] = media
            }
        }
        return map
    }

    func removeAttachments(forChatID chatID: UUID) {
        let prefix = "\(chatID.uuidString)|"
        let matchingKeys = entries.keys.filter { $0.hasPrefix(prefix) }
        guard !matchingKeys.isEmpty else { return }

        for key in matchingKeys {
            if let list = entries.removeValue(forKey: key) {
                for item in list {
                    try? FileManager.default.removeItem(at: attachmentsDirURL.appendingPathComponent(item.localFileName))
                    if let textName = item.extractedTextFileName {
                        try? FileManager.default.removeItem(at: attachmentsDirURL.appendingPathComponent(textName))
                    }
                }
            }
        }
        saveIndex()
    }

    private func load() {
        guard let data = try? Data(contentsOf: indexFileURL),
              let decoded = try? JSONDecoder().decode([String: [ChatAttachment]].self, from: data) else { return }
        entries = decoded
    }

    private func saveIndex() {
        guard let data = try? JSONEncoder().encode(entries) else { return }
        try? data.write(to: indexFileURL, options: .atomic)
    }
}

// MARK: - SwiftUI Views (iPhone only)

/// Renders attached photos/files right-aligned ON TOP of a user prompt bubble.
struct MessageAttachmentsPreview: View {
    let attachments: [ChatAttachment]
    var interactive: Bool = true
    var compact: Bool = false

    @State private var previewImageItem: ChatAttachment?
    @State private var quickLookURL: URL?

    private var images: [ChatAttachment] { attachments.filter { $0.kind == .image } }
    private var documents: [ChatAttachment] { attachments.filter { $0.kind == .document } }

    var body: some View {
        HStack {
            Spacer(minLength: compact ? 24 : 48)
            VStack(alignment: .trailing, spacing: 6) {
                if !images.isEmpty {
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 6) {
                            ForEach(images) { item in
                                imageThumbnail(item)
                            }
                        }
                    }
                    .scrollDisabled(images.count == 1)
                }

                ForEach(documents) { item in
                    documentCard(item)
                }
            }
        }
        .sheet(item: $previewImageItem) { item in
            ImagePreviewSheet(attachment: item)
        }
        .sheet(item: Binding(
            get: { quickLookURL.map(QuickLookURLBox.init(url:)) },
            set: { quickLookURL = $0?.url }
        )) { box in
            QuickLookSheet(url: box.url)
        }
    }

    @ViewBuilder
    private func imageThumbnail(_ item: ChatAttachment) -> some View {
        let size: CGFloat = compact ? 110 : (images.count == 1 ? 210 : 126)
        let content = Group {
            if let uiImage = ChatAttachmentStore.shared.image(for: item) {
                Image(uiImage: uiImage)
                    .resizable()
                    .scaledToFill()
            } else {
                ZStack {
                    Color(.secondarySystemBackground)
                    Image(systemName: "photo")
                        .foregroundStyle(.secondary)
                }
            }
        }
        .frame(width: size, height: compact ? 90 : (images.count == 1 ? 170 : 126))
        .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .strokeBorder(Color.primary.opacity(0.08), lineWidth: 0.5)
        )

        if interactive {
            Button { previewImageItem = item } label: { content }
                .buttonStyle(.plain)
                .accessibilityLabel("Preview \(item.filename)")
        } else {
            content
        }
    }

    @ViewBuilder
    private func documentCard(_ item: ChatAttachment) -> some View {
        let card = HStack(spacing: 10) {
            ZStack {
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .fill(item.accentColor.opacity(0.14))
                    .frame(width: 34, height: 34)
                Image(systemName: item.systemImageName)
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(item.accentColor)
            }

            VStack(alignment: .leading, spacing: 1) {
                Text(item.filename)
                    .font(compact ? .caption.weight(.medium) : .subheadline.weight(.medium))
                    .foregroundStyle(.primary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                Text("\(item.fileExtension) · \(item.formattedSize)")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
        .background(
            Color(.secondarySystemBackground),
            in: RoundedRectangle(cornerRadius: 14, style: .continuous)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .strokeBorder(Color.primary.opacity(0.06), lineWidth: 0.5)
        )

        if interactive {
            Button { quickLookURL = ChatAttachmentStore.shared.fileURL(for: item) } label: { card }
                .buttonStyle(.plain)
                .accessibilityLabel("Open \(item.filename)")
        } else {
            card
        }
    }
}

/// Renders in-flight staged attachments on top of the pending prompt bubble.
struct PendingTimelineAttachmentsPreview: View {
    let attachments: [PendingAttachment]

    private var images: [PendingAttachment] { attachments.filter { $0.kind == .image } }
    private var documents: [PendingAttachment] { attachments.filter { $0.kind == .document } }

    var body: some View {
        HStack {
            Spacer(minLength: 48)
            VStack(alignment: .trailing, spacing: 6) {
                if !images.isEmpty {
                    HStack(spacing: 6) {
                        ForEach(images) { item in
                            if let uiImage = UIImage(data: item.data) {
                                Image(uiImage: uiImage)
                                    .resizable()
                                    .scaledToFill()
                                    .frame(width: images.count == 1 ? 210 : 126,
                                           height: images.count == 1 ? 170 : 126)
                                    .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
                            }
                        }
                    }
                }
                ForEach(documents) { item in
                    HStack(spacing: 8) {
                        Image(systemName: item.systemImageName)
                            .foregroundStyle(.blue)
                        Text(item.filename)
                            .font(.subheadline.weight(.medium))
                            .lineLimit(1)
                            .truncationMode(.middle)
                    }
                    .padding(.horizontal, 12)
                    .padding(.vertical, 8)
                    .background(Color(.secondarySystemBackground), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                }
            }
        }
    }
}

/// Horizontal preview strip above the chat input field showing staged photos/files.
struct PendingAttachmentsBar: View {
    let attachments: [PendingAttachment]
    let onRemove: (UUID) -> Void

    var body: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 10) {
                ForEach(attachments) { item in
                    ZStack(alignment: .topTrailing) {
                        if item.kind == .image, let uiImage = UIImage(data: item.data) {
                            Image(uiImage: uiImage)
                                .resizable()
                                .scaledToFill()
                                .frame(width: 64, height: 64)
                                .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                                .overlay(
                                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                                        .strokeBorder(Color.primary.opacity(0.1), lineWidth: 0.5)
                                )
                        } else {
                            HStack(spacing: 8) {
                                Image(systemName: item.systemImageName)
                                    .font(.system(size: 16, weight: .semibold))
                                    .foregroundStyle(.blue)
                                VStack(alignment: .leading, spacing: 1) {
                                    Text(item.filename)
                                        .font(.caption.weight(.medium))
                                        .lineLimit(1)
                                        .truncationMode(.middle)
                                        .frame(maxWidth: 120, alignment: .leading)
                                    Text("\(item.displayExtension) · \(item.formattedSize)")
                                        .font(.caption2)
                                        .foregroundStyle(.secondary)
                                }
                            }
                            .padding(.horizontal, 10)
                            .padding(.vertical, 10)
                            .frame(height: 64)
                            .background(
                                Color(.secondarySystemBackground),
                                in: RoundedRectangle(cornerRadius: 12, style: .continuous)
                            )
                            .overlay(
                                RoundedRectangle(cornerRadius: 12, style: .continuous)
                                    .strokeBorder(Color.primary.opacity(0.08), lineWidth: 0.5)
                            )
                        }

                        Button {
                            onRemove(item.id)
                        } label: {
                            Image(systemName: "xmark.circle.fill")
                                .font(.system(size: 18))
                                .symbolRenderingMode(.palette)
                                .foregroundStyle(.white, .black.opacity(0.75))
                        }
                        .offset(x: 6, y: -6)
                        .accessibilityLabel("Remove \(item.filename)")
                    }
                    .padding(.top, 6)
                    .padding(.trailing, 6)
                }
            }
            .padding(.horizontal, 16)
        }
    }
}

// MARK: - Preview Sheets
private struct QuickLookURLBox: Identifiable {
    let id = UUID()
    let url: URL
}

private struct ImagePreviewSheet: View {
    let attachment: ChatAttachment
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            ZStack {
                Color.black.ignoresSafeArea()
                if let uiImage = ChatAttachmentStore.shared.image(for: attachment) {
                    Image(uiImage: uiImage)
                        .resizable()
                        .scaledToFit()
                        .padding()
                } else {
                    ContentUnavailableView("Image unavailable", systemImage: "photo")
                }
            }
            .navigationTitle(attachment.filename)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Done") { dismiss() }
                }
            }
        }
    }
}

private struct QuickLookSheet: View {
    let url: URL
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            QuickLookPreviewController(url: url)
                .ignoresSafeArea(edges: .bottom)
                .navigationTitle(url.lastPathComponent)
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .topBarTrailing) {
                        Button("Done") { dismiss() }
                    }
                }
        }
    }
}

private struct QuickLookPreviewController: UIViewControllerRepresentable {
    let url: URL

    func makeCoordinator() -> Coordinator { Coordinator(url: url) }

    func makeUIViewController(context: Context) -> QLPreviewController {
        let controller = QLPreviewController()
        controller.dataSource = context.coordinator
        return controller
    }

    func updateUIViewController(_ uiViewController: QLPreviewController, context: Context) {
        context.coordinator.url = url
        uiViewController.reloadData()
    }

    final class Coordinator: NSObject, QLPreviewControllerDataSource {
        var url: URL
        init(url: URL) { self.url = url }

        func numberOfPreviewItems(in controller: QLPreviewController) -> Int { 1 }
        func previewController(_ controller: QLPreviewController, previewItemAt index: Int) -> QLPreviewItem {
            url as NSURL
        }
    }
}
