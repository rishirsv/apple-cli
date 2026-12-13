import AppKit
import Foundation
import Photos

/// PhotoKit fetch results evaluate lazily. Materialize only the requested page.
struct PhotoRows {
    let count: Int
    let row: (Int, Set<String>) -> [String: Any]
}

struct PhotoFilter {
    let album: String?
    let predicate: NSPredicate?

    init(_ query: Query) throws {
        album = query.options["album-id"]
        var filters: [NSPredicate] = []
        if let type = query.options["type"] {
            let types: [String: PHAssetMediaType] = ["image": .image, "video": .video, "audio": .audio]
            guard let type = types[type] else {
                throw CLIError("usage", "Photos --type accepts image, video, or audio.")
            }
            filters.append(NSPredicate(format: "mediaType == %d", type.rawValue))
        }
        if query.flags.contains("favorite") {
            filters.append(NSPredicate(format: "isFavorite == YES"))
        }
        let from = try query.options["from"].map(Self.parseDate)
        let before = try query.options["before"].map(Self.parseDate)
        if let from, let before, from >= before {
            throw CLIError("usage", "Photos --before must be later than --from.")
        }
        if let from { filters.append(NSPredicate(format: "creationDate >= %@", from as NSDate)) }
        if let before { filters.append(NSPredicate(format: "creationDate < %@", before as NSDate)) }
        predicate = filters.isEmpty ? nil : NSCompoundPredicate(andPredicateWithSubpredicates: filters)
    }

    private static func parseDate(_ value: String) throws -> Date {
        if value.count == 10 {
            let format = DateFormatter()
            format.locale = Locale(identifier: "en_US_POSIX")
            format.calendar = Calendar(identifier: .gregorian)
            format.timeZone = .current
            format.dateFormat = "yyyy-MM-dd"
            if let date = format.date(from: value), format.string(from: date) == value { return date }
        } else {
            let format = ISO8601DateFormatter()
            if let date = format.date(from: value) { return date }
            format.formatOptions.insert(.withFractionalSeconds)
            if let date = format.date(from: value) { return date }
        }
        throw CLIError("usage", "Use YYYY-MM-DD or an ISO 8601 timestamp with a time zone for Photos dates.")
    }
}

protocol PhotoSource {
    func authorize() throws
    func albums() -> PhotoRows
    func assets(_ filter: PhotoFilter) throws -> PhotoRows
    func detail(id: String, fields: Set<String>) throws -> [String: Any]
    func thumbnail(id: String, download: Bool) throws -> Data
}

struct SystemPhotoSource: PhotoSource {
    func authorize() throws {
        if PHPhotoLibrary.authorizationStatus(for: .readWrite) == .notDetermined {
            let completed = DispatchSemaphore(value: 0)
            PHPhotoLibrary.requestAuthorization(for: .readWrite) { _ in completed.signal() }
            completed.wait()
        }
        switch PHPhotoLibrary.authorizationStatus(for: .readWrite) {
        case .authorized, .limited: return
        default:
            throw CLIError("permission_denied", "Allow Photos access in System Settings > Privacy & Security > Photos for the CLI or its launcher.")
        }
    }

    func albums() -> PhotoRows {
        var albums: [PHAssetCollection] = []
        for kind: PHAssetCollectionType in [.album, .smartAlbum] {
            let fetch = PHAssetCollection.fetchAssetCollections(with: kind, subtype: .any, options: nil)
            fetch.enumerateObjects { album, _, _ in albums.append(album) }
        }
        albums.sort {
            let comparison = ($0.localizedTitle ?? "").localizedStandardCompare($1.localizedTitle ?? "")
            return comparison == .orderedSame ? $0.localIdentifier < $1.localIdentifier : comparison == .orderedAscending
        }
        return PhotoRows(count: albums.count) { index, fields in
            let album = albums[index]
            var row: [String: Any] = ["id": album.localIdentifier]
            if fields.contains("title") { row["title"] = album.localizedTitle }
            return row
        }
    }

    func assets(_ filter: PhotoFilter) throws -> PhotoRows {
        let options = PHFetchOptions()
        options.predicate = filter.predicate
        options.sortDescriptors = [NSSortDescriptor(key: "creationDate", ascending: false)]
        let fetch: PHFetchResult<PHAsset>
        if let album = filter.album {
            guard let collection = PHAssetCollection.fetchAssetCollections(withLocalIdentifiers: [album], options: nil).firstObject else {
                throw CLIError("not_found", "No accessible Photos album has that ID.")
            }
            fetch = PHAsset.fetchAssets(in: collection, options: options)
        } else {
            fetch = PHAsset.fetchAssets(with: options)
        }
        return PhotoRows(count: fetch.count) { index, fields in
            assetRow(fetch.object(at: index), fields: fields)
        }
    }

    private func asset(_ id: String) throws -> PHAsset {
        guard let asset = PHAsset.fetchAssets(withLocalIdentifiers: [id], options: nil).firstObject else {
            throw CLIError("not_found", "No accessible Photos asset has that ID.")
        }
        return asset
    }

    func detail(id: String, fields: Set<String>) throws -> [String: Any] {
        assetRow(try asset(id), fields: fields)
    }

    private func assetRow(_ asset: PHAsset, fields: Set<String>) -> [String: Any] {
        var row: [String: Any] = ["id": asset.localIdentifier]
        for field in fields {
            switch field {
            case "date": row[field] = asset.creationDate?.ISO8601Format()
            case "type":
                switch asset.mediaType {
                case .image: row[field] = "image"
                case .video: row[field] = "video"
                case .audio: row[field] = "audio"
                default: row[field] = "unknown"
                }
            case "duration":
                if asset.mediaType == .video || asset.mediaType == .audio { row[field] = asset.duration }
            case "width": row[field] = asset.pixelWidth
            case "height": row[field] = asset.pixelHeight
            case "favorite": row[field] = asset.isFavorite
            case "location":
                if let point = asset.location?.coordinate {
                    row[field] = ["latitude": point.latitude, "longitude": point.longitude]
                }
            case "caption", "keywords", "filename":
                if #available(macOS 27, *) {
                    let metadata = asset.extendedMetadata
                    switch field {
                    case "caption": row[field] = metadata.caption
                    case "keywords": row[field] = metadata.keywords
                    default: row[field] = metadata.originalFilename
                    }
                }
            default: break
            }
        }
        return row
    }

    func thumbnail(id: String, download: Bool) throws -> Data {
        let asset = try asset(id)
        let options = PHImageRequestOptions()
        options.isSynchronous = true
        options.deliveryMode = .highQualityFormat
        options.resizeMode = .exact
        options.isNetworkAccessAllowed = download
        var result: NSImage?
        var information: [AnyHashable: Any]?
        PHImageManager.default().requestImage(for: asset, targetSize: CGSize(width: 512, height: 512),
                                              contentMode: .aspectFit, options: options) { image, info in
            result = image
            information = info
        }
        let failure = information?[PHImageErrorKey] as? NSError
        if !download, result == nil,
           information?[PHImageResultIsInCloudKey] as? Bool == true ||
            (failure?.domain == PHPhotosErrorDomain && failure?.code == PHPhotosError.Code.networkAccessRequired.rawValue) {
            throw CLIError("download_required", "The requested thumbnail is in iCloud. Retry with --download.")
        }
        if let failure { throw CLIError("thumbnail_failed", failure.localizedDescription) }
        guard let result, let cgImage = result.cgImage(forProposedRect: nil, context: nil, hints: nil),
              let data = NSBitmapImageRep(cgImage: cgImage).representation(using: .jpeg, properties: [.compressionFactor: 0.85]) else {
            throw CLIError("thumbnail_failed", "Photos could not supply a JPEG preview for this asset.")
        }
        return data
    }
}

private func writePhotoPreview(_ bytes: Data, to destination: URL) throws {
    let temporary = destination.deletingLastPathComponent().appendingPathComponent(".apple-cli-" + UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: temporary) }
    do {
        try bytes.write(to: temporary, options: .withoutOverwriting)
        guard renamex_np(temporary.path, destination.path, UInt32(RENAME_EXCL)) == 0 else {
            if errno == EEXIST { throw CLIError("file_exists", "Choose an unused thumbnail output path.") }
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
        }
    } catch let error as CLIError {
        throw error
    } catch {
        throw CLIError("write_failed", "Could not save the thumbnail: " + error.localizedDescription)
    }
}

func photos(_ q: Query) throws -> [String: Any] {
    let source = SystemPhotoSource()
    if q.verb == "update", let id = q.args.first {
        try source.authorize()
        guard let asset = PHAsset.fetchAssets(withLocalIdentifiers: [id], options: nil).firstObject,
              asset.localIdentifier == id, asset.canPerform(.properties) else {
            throw CLIError("unavailable", "No editable Photos asset has that ID.")
        }
        let favorite = q.options["state"] == "favorite"
        try PHPhotoLibrary.shared().performChangesAndWait {
            PHAssetChangeRequest(for: asset).isFavorite = favorite
        }
        return ["id": id, "favorite": favorite]
    }
    return try photos(q, source: source)
}

func photos(_ q: Query, source: PhotoSource) throws -> [String: Any] {
    let isDetail = q.verb == "get" || q.verb == "thumbnail"
    guard ["find", "count", "albums", "get", "thumbnail"].contains(q.verb),
          q.args.count == (isDetail ? 1 : 0) else {
        throw CLIError("usage", "Photos accepts albums, find, count, get ID, or thumbnail ID --out PATH.")
    }
    let summary = ["id", "date", "type", "duration"]
    let metadata = summary + ["width", "height", "favorite", "location", "caption", "keywords", "filename"]
    let allowed = q.verb == "albums" ? ["id", "title"] : metadata
    let fields = Set(q.fields.isEmpty ? (q.verb == "albums" ? allowed : summary) : q.fields)
    guard fields.isSubset(of: Set(allowed)) else {
        throw CLIError("usage", "Supported Photos fields: " + allowed.joined(separator: ","))
    }
    let filter = try PhotoFilter(q)
    if q.verb == "thumbnail" {
        guard let path = q.options["out"], !path.isEmpty else {
            throw CLIError("usage", "Specify a JPEG output path with --out.")
        }
        let destination = URL(fileURLWithPath: path).standardizedFileURL
        guard !FileManager.default.fileExists(atPath: destination.path) else {
            throw CLIError("file_exists", "Choose an unused thumbnail output path.")
        }
        try source.authorize()
        let bytes = try source.thumbnail(id: q.args[0], download: q.flags.contains("download"))
        try writePhotoPreview(bytes, to: destination)
        return ["path": destination.path]
    }
    try source.authorize()
    if q.verb == "get" { return try boundedDetail(source.detail(id: q.args[0], fields: fields), q: q) }
    let fetch = q.verb == "albums" ? source.albums() : try source.assets(filter)
    if q.verb == "count" { return ["count": fetch.count] }
    guard q.offset <= fetch.count else {
        throw CLIError("invalid_cursor", "The Photos collection changed. Restart the query.")
    }
    let end = q.offset + min(q.limit, fetch.count - q.offset)
    let rows = (q.offset..<end).map { fetch.row($0, fields) }
    return try q.page(rows, start: q.offset, more: end < fetch.count)
}
