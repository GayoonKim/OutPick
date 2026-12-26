import CryptoKit
import Foundation

/// 아직 캐시에 없는 사진만 모아 같은 메시지의 연속 구간을 한 번에 읽는다.
@MainActor
final class ChatThumbnailDownloads {
    private struct Pending {
        let request: ChatMediaURLRequest
        let resource: ChatOriginalResource
        let continuation: CheckedContinuation<Data, Error>
        var batch: UUID?
    }

    private weak var service: ChatMediaSignedDownloadService?
    private var pending: [UUID: Pending] = [:]
    private var batches: [UUID: Task<Void, Never>] = [:]
    private var scheduler: Task<Void, Never>?

    init(service: ChatMediaSignedDownloadService) {
        self.service = service
    }

    func download(_ request: ChatMediaURLRequest, resource: ChatOriginalResource) async throws -> Data {
        let id = UUID()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                guard !Task.isCancelled else {
                    continuation.resume(throwing: CancellationError())
                    return
                }
                pending[id] = Pending(request: request, resource: resource, continuation: continuation)
                schedule()
            }
        } onCancel: {
            Task { @MainActor in self.finish(id, .failure(CancellationError())) }
        }
    }

    func remove(_ path: String) {
        for id in pending.keys where pending[id]?.resource.path == path {
            finish(id, .failure(ChatVideoPlaybackError.unavailable))
        }
    }

    func cancelAll() {
        scheduler?.cancel()
        scheduler = nil
        batches.values.forEach { $0.cancel() }
        batches.removeAll()
        for id in pending.keys { finish(id, .failure(CancellationError())) }
    }

    private func finish(_ id: UUID, _ result: Result<Data, Error>) {
        guard let item = pending.removeValue(forKey: id) else { return }
        item.continuation.resume(with: result)
        if let batch = item.batch, !pending.values.contains(where: { $0.batch == batch }) {
            batches.removeValue(forKey: batch)?.cancel()
        }
    }

    private func schedule() {
        guard scheduler == nil else { return }
        scheduler = Task { [weak self] in
            // 한 화면 갱신에서 시작한 캐시 미스들을 한 요청으로 모은다.
            try? await Task.sleep(nanoseconds: 5_000_000)
            guard !Task.isCancelled, let self else { return }
            scheduler = nil
            let groups = Dictionary(grouping: pending.keys.filter { pending[$0]?.batch == nil }) { id in
                let request = pending[id]!.request
                return [request.roomID, request.messageID]
            }
            for ids in groups.values {
                let batch = UUID()
                for id in ids { pending[id]?.batch = batch }
                batches[batch] = Task { [weak self] in await self?.run(ids) }
            }
        }
    }

    private func run(_ ids: [UUID]) async {
        for attempt in 0...1 {
            let items = ids.compactMap { pending[$0] }
            guard !items.isEmpty, let service else { break }
            let requests = Array(Set(items.map(\.request))).sorted { $0.attachmentID < $1.attachmentID }
            do {
                try Task.checkCancellation()
                let result = try await service.repository.issueThumbnails(requests)
                try Task.checkCancellation()
                switch result {
                case .files(let files):
                    for id in ids {
                        guard let item = pending[id] else { continue }
                        guard let ticket = files[item.request.attachmentID] else {
                            finish(id, .failure(ChatVideoPlaybackError.unavailable))
                            continue
                        }
                        do {
                            let data = try await service.downloadThumbnail(item.resource, ticket: ticket)
                            finish(id, .success(data))
                        } catch { finish(id, .failure(error)) }
                    }
                case .bundle(let ticket, let size, let entries):
                    try await read(ticket, size: size, entries: entries, ids: ids, service: service)
                }
                return
            } catch {
                // 완성된 사진은 이미 개별 캐시로 넘겼으므로 남은 항목만 다시 발급한다.
                if attempt == 0, error is ChatStorageURLExpired { continue }
                if attempt == 0, let reason = error as? ChatVideoPlaybackError,
                   reason == .temporarilyUnavailable || reason == .unavailable { continue }
                for id in ids { finish(id, .failure(error)) }
                return
            }
        }
        for id in ids { finish(id, .failure(CancellationError())) }
    }

    private func read(_ ticket: ChatMediaURLTicket, size: Int, entries: [ChatThumbnailEntry],
                      ids: [UUID], service: ChatMediaSignedDownloadService) async throws {
        guard ticket.urlExpiresAt.timeIntervalSince(service.now()) <= 60,
              ticket.urlExpiresAt <= ticket.mediaExpiresAt else { throw ChatVideoPlaybackError.invalidResponse }
        var ranges: [[ChatThumbnailEntry]] = []
        for entry in entries {
            guard ids.contains(where: { pending[$0]?.request.attachmentID == entry.attachmentID }) else { continue }
            if ranges.last?.last?.range.upperBound == entry.range.lowerBound {
                ranges[ranges.count - 1].append(entry)
            } else {
                ranges.append([entry])
            }
        }
        for range in ranges {
            guard ticket.urlExpiresAt.timeIntervalSince(service.now()) >= 5 else {
                throw ChatVideoPlaybackError.temporarilyUnavailable
            }
            let request = ChatStorageRange(ticket: ticket,
                range: range[0].range.lowerBound...(range[range.count - 1].range.upperBound - 1),
                maximumSize: size, bundleSize: size)
            var checked = false
            var index = 0
            var data = Data()
            try await request.read(stream: service.stream, now: service.now) { event in
                try Task.checkCancellation()
                switch event {
                case .response(let response):
                    guard !checked else { throw ChatVideoPlaybackError.invalidResponse }
                    _ = try request.validate(response)
                    checked = true
                case .bytes(let bytes):
                    guard checked else { throw ChatVideoPlaybackError.invalidResponse }
                    var remaining = bytes[...]
                    while !remaining.isEmpty {
                        guard index < range.count else { throw ChatVideoPlaybackError.invalidResponse }
                        let entry = range[index]
                        let count = min(remaining.count, entry.range.count - data.count)
                        data.append(contentsOf: remaining.prefix(count))
                        remaining = remaining.dropFirst(count)
                        if data.count == entry.range.count {
                            try self.deliver(data, entry: entry, ticket: ticket, ids: ids, service: service)
                            data = Data()
                            index += 1
                        }
                    }
                }
            }
            guard index == range.count else { throw ChatVideoPlaybackError.temporarilyUnavailable }
        }
        guard !ids.contains(where: { pending[$0] != nil }) else { throw ChatVideoPlaybackError.invalidResponse }
    }

    private func deliver(_ data: Data, entry: ChatThumbnailEntry, ticket: ChatMediaURLTicket,
                         ids: [UUID], service: ChatMediaSignedDownloadService) throws {
        let digest = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
        for id in ids {
            guard let item = pending[id], item.request.attachmentID == entry.attachmentID else { continue }
            do {
                guard digest == entry.sha256 else { throw ChatVideoPlaybackError.invalidResponse }
                try service.validate(item.resource)
                guard item.resource.version == entry.generation,
                      let expiry = item.resource.mediaExpiresAt,
                      abs(ticket.mediaExpiresAt.timeIntervalSince(expiry)) < 0.001 else {
                    throw ChatVideoPlaybackError.invalidResponse
                }
                finish(id, .success(data))
            } catch { finish(id, .failure(error)) }
        }
    }
}
