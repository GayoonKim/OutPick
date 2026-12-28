import Foundation

struct ChatThumbnailEntry {
    let attachmentID: String
    let generation: String
    let range: Range<Int>
    let sha256: String
}

enum ChatThumbnailResponse {
    case files([String: ChatMediaURLTicket])
    case bundle(ChatMediaURLTicket, size: Int, entries: [ChatThumbnailEntry])

    init(_ response: CloudFunctionResponseDecoder, requested: Set<String>) throws {
        var remaining = requested
        if response.dictionary["files"] != nil {
            guard response.dictionary["bundle"] == nil else { throw ChatVideoPlaybackError.invalidResponse }
            var files: [String: ChatMediaURLTicket] = [:]
            for item in try response.dictionaries("files") {
                let decoder = CloudFunctionResponseDecoder(dictionary: item)
                let id = try decoder.string("attachmentID")
                guard remaining.remove(id) != nil else { throw ChatVideoPlaybackError.invalidResponse }
                files[id] = try ChatMediaURLTicket(decoder)
            }
            self = .files(files)
            return
        }
        let bundle = CloudFunctionResponseDecoder(dictionary: try response.nestedDictionary("bundle"))
        let size = try bundle.int("size")
        let maximum = 4 * 1024 * 1024
        guard size > 0, size <= 30 * maximum else { throw ChatVideoPlaybackError.invalidResponse }
        var entries: [ChatThumbnailEntry] = []
        for item in try bundle.dictionaries("entries") {
            let decoder = CloudFunctionResponseDecoder(dictionary: item)
            let id = try decoder.string("attachmentID")
            let offset = try decoder.int("offset")
            let length = try decoder.int("length")
            let hash = try decoder.string("sha256")
            guard remaining.remove(id) != nil, offset >= (entries.last?.range.upperBound ?? 0),
                  length > 0, length <= maximum, offset <= size - length,
                  hash.count == 64, hash.allSatisfy(\.isHexDigit) else {
                throw ChatVideoPlaybackError.invalidResponse
            }
            entries.append(.init(attachmentID: id, generation: try decoder.string("generation"),
                                 range: offset..<(offset + length), sha256: hash))
        }
        guard remaining.isEmpty, !entries.isEmpty else { throw ChatVideoPlaybackError.invalidResponse }
        self = .bundle(try ChatMediaURLTicket(bundle), size: size, entries: entries)
    }
}
