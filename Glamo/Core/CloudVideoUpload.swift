import CryptoKit
import Foundation

@MainActor final class TransferPause {
    private(set) var paused = false
    private weak var current: URLSessionTask?
    private var waiter: CheckedContinuation<Void, Never>?

    func attach(_ task: URLSessionTask) {
        guard current !== task, task.state == .running || task.state == .suspended else { return }
        current = task
        if paused { task.suspend() }
    }

    func setPaused(_ value: Bool) {
        guard value != paused else { return }
        paused = value
        if value {
            current?.suspend()
        } else {
            if current?.state == .suspended { current?.resume() }
            let pending = waiter
            waiter = nil
            pending?.resume()
        }
    }

    func checkpoint() async throws {
        while paused {
            try Task.checkCancellation()
            await withCheckedContinuation { waiter = $0 }
        }
        try Task.checkCancellation()
    }
}

enum TransferRestriction: Error {
    case upload, sharing
}

struct TransferLimits {
    static let freeDownloadRate = 300_000
    let rate: Int?
    let maximum: Int64?
    let activeLinks: Int?

    init(plus: Bool, policy: CloudStoragePolicy?) {
        rate = plus ? nil : policy?.uploadBytesPerSecond ?? 37_500
        maximum = plus ? nil : Int64(policy?.uploadMaxBytes ?? 2_000_000_000)
        activeLinks = plus ? nil : policy?.maxActiveShareLinks ?? 3
    }

    func checkUpload(size: Int64) throws {
        guard let maximum else { return }
        guard size <= maximum, let rate, rate > 0 else { throw TransferRestriction.upload }
    }
}

enum CloudVideoUploadError: LocalizedError {
    case invalidFile
    case changedFile
    case invalidStorageResponse
    case storageRejected
    case recordRejected(String?)
    case confirmationUncertain

    var errorDescription: String? {
        switch self {
        case .invalidFile: return "Choose a nonempty file that fits the upload limit."
        case .changedFile: return "This file changed during upload. Please try again."
        case .invalidStorageResponse: return "Ecloud returned invalid upload details. Please try again."
        case .storageRejected: return "Couldn’t upload to Ecloud"
        case .recordRejected(let message): return message ?? "Couldn’t upload to Ecloud"
        case .confirmationUncertain: return "Ecloud couldn’t confirm this upload."
        }
    }
}

struct UploadReceipt: Codable, Identifiable {
    enum Status: String, Codable {
        case interrupted, failed, cancelled, uncertain, completed

        var title: String {
            switch self {
            case .interrupted: "Upload interrupted. Select the file again."
            case .failed: "Couldn’t upload to Ecloud"
            case .cancelled: "Cancelled"
            case .uncertain: "Ecloud couldn’t confirm this upload."
            case .completed: "Uploaded to Ecloud"
            }
        }
    }

    let id: UUID
    let name: String
    let date: Date
    let status: Status
    var failed: Bool { status != .completed && status != .cancelled }

    static func key(_ owner: ServiceID) -> String { "Ecloud.uploadHistory.v1." + owner.value }
}

final class UploadFolder: Sendable {
    let root: URL
    let directories: [URL]
    let files: [URL]
    private let scoped: Bool

    init(_ root: URL) throws {
        self.root = root
        scoped = root.startAccessingSecurityScopedResource()
        do {
            let keys: Set<URLResourceKey> = [.isDirectoryKey, .isRegularFileKey, .isSymbolicLinkKey, .isPackageKey, .isAliasFileKey]
            let info = try root.resourceValues(forKeys: keys)
            guard info.isDirectory == true, info.isSymbolicLink != true, info.isAliasFile != true,
                  info.isPackage != true, root.lastPathComponent != "/" else { throw CloudVideoUploadError.invalidFile }
            var directories = [root]
            var files = [URL]()
            var index = 0
            while index < directories.count {
                try Task.checkCancellation()
                let entries = try FileManager.default.contentsOfDirectory(at: directories[index],
                    includingPropertiesForKeys: Array(keys), options: [.skipsHiddenFiles])
                for url in entries.sorted(by: { $0.lastPathComponent < $1.lastPathComponent }) {
                    try Task.checkCancellation()
                    let values = try url.resourceValues(forKeys: keys)
                    guard values.isSymbolicLink != true, values.isAliasFile != true, values.isPackage != true else { continue }
                    if values.isDirectory == true { directories.append(url) }
                    else if values.isRegularFile == true { files.append(url) }
                }
                index += 1
            }
            self.directories = directories
            self.files = files
        } catch {
            if scoped { root.stopAccessingSecurityScopedResource() }
            throw error
        }
    }

    deinit { if scoped { root.stopAccessingSecurityScopedResource() } }

    func relativePath(_ file: URL) -> String {
        file.pathComponents.dropFirst(max(0, root.pathComponents.count - 1)).joined(separator: "/")
    }
}

struct CloudUploadCheckpoint {
    let owner: ServiceID
    let name: String
    let md5: String
    let sessionID: String
    let fileKey: String
    var confirmed: Bool
}

extension APIClient {
    func uploadCloudFile(file: URL, name: String, owner: ServiceID, parentID: Int64 = 0, limits: TransferLimits, available: Int64, pause: TransferPause? = nil,
                         checkpoint: CloudUploadCheckpoint?, remember: (CloudUploadCheckpoint) -> Void,
                         preflight: (Int64) async throws -> Void,
                         transferred: @escaping @MainActor @Sendable (Int64) -> Void,
                         progress: @escaping @MainActor @Sendable (Double) -> Void) async throws {
        guard session?.userId == owner else { throw GlamoError.unauthorized }
        guard let name = name.nilIfBlank else { throw CloudVideoUploadError.invalidFile }
        let input = try CloudUploadFile(file)
        let size = input.size
        try limits.checkUpload(size: size)
        guard size <= available else { throw CloudSpaceError.insufficientSpace }
        let md5 = try await input.checksum(progress: progress)
        try await pause?.checkpoint()
        var state: CloudUploadCheckpoint
        if let checkpoint, checkpoint.owner == owner, checkpoint.name == name, checkpoint.md5 == md5 {
            state = checkpoint
        } else {
            let initial: CloudUploadInitialization = try await cloudUploadRequest(
                "/s3/multipart/init/presign/get", owner: owner,
                query: ["md5": md5, "fileName": name, "fileSize": String(size)]
            )
            guard let key = initial.fileKey.nilIfBlank, let sessionID = initial.sessionId.value.nilIfBlank else {
                throw CloudVideoUploadError.invalidStorageResponse
            }
            if !initial.instantUpload {
                guard initial.initMethod == "POST", let url = initial.initUrl?.nilIfBlank else {
                    throw CloudVideoUploadError.invalidStorageResponse
                }
                try await putCloudParts(input, md5: md5, key: key, url: url, owner: owner,
                                        rate: limits.rate, pause: pause, transferred: transferred, progress: progress)
            }
            state = CloudUploadCheckpoint(owner: owner, name: name, md5: md5, sessionID: sessionID,
                                          fileKey: key, confirmed: initial.instantUpload)
            remember(state)
        }
        try Task.checkCancellation()
        try await pause?.checkpoint()
        if !state.confirmed {
            let body = try JSONSerialization.data(withJSONObject: ["sessionId": state.sessionID, "fileKey": state.fileKey])
            let confirmed: String = try await cloudUploadRequest("/s3/tvm/complete", owner: owner, method: "POST", body: body)
            guard confirmed == state.fileKey else { throw CloudVideoUploadError.invalidStorageResponse }
            state.confirmed = true
            remember(state)
        }
        progress(0.99)
        try await preflight(size)
        try Task.checkCancellation()
        guard session?.userId == owner else { throw GlamoError.unauthorized }
        let payload: [String: Any] = ["parentId": parentID, "sessionId": state.sessionID, "url": state.fileKey,
                                      "fileName": name, "coverFile": false]
        let body = try JSONSerialization.data(withJSONObject: payload)
        do {
            let record: CloudUploadRecord = try await cloudUploadRequest("/net-disk/createFile", owner: owner,
                                                                        method: "POST", body: body)
            guard session?.userId == owner, let id = Int64(record.ecloudId.value), id > 0, record.exist != false,
                  Int64(record.parentId.value) == parentID, Int64(record.fileSize.value) == size else {
                throw CloudVideoUploadError.confirmationUncertain
            }
            confirmedCloudSizes.record(owner: owner, id: id, parentID: parentID, flowID: record.id?.value, bytes: size)
            try confirmCloudDriveChange(owner: owner)
            progress(1)
        } catch let error as TransferRestriction { throw error }
        catch let error as CloudSpaceError { throw error }
        catch CloudVideoUploadError.recordRejected(let reason) { throw CloudVideoUploadError.recordRejected(reason) }
        catch {
            throw CloudVideoUploadError.confirmationUncertain
        }
    }

    private func putCloudParts(_ input: CloudUploadFile, md5: String, key: String, url: String,
                               owner: ServiceID, rate: Int?, pause: TransferPause?, transferred: @escaping @MainActor @Sendable (Int64) -> Void,
                               progress: @escaping @MainActor @Sendable (Double) -> Void) async throws {
        try Task.checkCancellation()
        let size = input.size
        let count = Int((size - 1) / Int64(CloudUploadFile.partSize)) + 1
        let storage = CloudUploadStorage(rate: rate, pause: pause)
        let uploadID = try await storage.begin(at: url)
        let uploadQuery = ["uploadId": uploadID, "fileKey": key]
        var partQuery = uploadQuery
        partQuery["partCount"] = String(count)
        let presigned: [CloudUploadPart] = try await cloudUploadRequest(
            "/s3/multipart/part/presign/get", owner: owner, query: partQuery
        )
        let parts = try CloudUploadPart.ordered(presigned, count: count)

        var tags: [String] = []
        var uploaded: Int64 = 0
        progress(0.20)
        for part in parts {
            try await pause?.checkpoint()
            guard session?.userId == owner else { throw GlamoError.unauthorized }
            let bytes = try await input.readPart(min(CloudUploadFile.partSize, Int(size - uploaded)))
            let base = uploaded
            let tag = try await storage.upload(bytes, to: part.url) { sent in
                transferred(min(base + sent, size))
                progress(0.20 + 0.77 * Double(base + sent) / Double(size))
            }
            try await pause?.checkpoint()
            tags.append(tag)
            uploaded += Int64(bytes.count)
            transferred(uploaded)
            progress(0.20 + 0.77 * Double(uploaded) / Double(size))
        }
        try await input.verifyUploadedBytes(md5: md5)
        let completion: CloudUploadCompletion = try await cloudUploadRequest(
            "/s3/multipart/complete", owner: owner, query: uploadQuery
        )
        try Task.checkCancellation()
        guard session?.userId == owner else { throw GlamoError.unauthorized }
        guard completion.completeMethod == "POST" else { throw CloudVideoUploadError.invalidStorageResponse }
        try await storage.complete(at: completion.completeUrl, tags: tags)
    }
}

private struct CloudUploadRecord: Decodable {
    let id: ServiceID?
    let ecloudId: ServiceID
    let parentId: ServiceID
    let fileSize: ServiceID
    let exist: Bool?
}

private struct CloudUploadInitialization: Decodable {
    let fileKey: String
    let sessionId: ServiceID
    let initUrl: String?
    let initMethod: String?
    let instantUpload: Bool

    private enum CodingKeys: String, CodingKey {
        case fileKey, sessionId, initUrl, initMethod
        case instantUpload = "InstantUpload"
    }
}

struct CloudUploadPart: Decodable {
    let partNumber: Int
    let url: String

    private enum CodingKeys: String, CodingKey { case partNumber, url }

    init(from decoder: Decoder) throws {
        let fields = try decoder.container(keyedBy: CodingKeys.self)
        let raw = try fields.decode(ServiceID.self, forKey: .partNumber).value
        guard let number = Int(raw.trimmingCharacters(in: .whitespacesAndNewlines)), (1...10_000).contains(number) else {
            throw DecodingError.dataCorruptedError(forKey: .partNumber, in: fields, debugDescription: "Invalid upload part number")
        }
        partNumber = number
        url = try fields.decode(String.self, forKey: .url)
    }

    static func ordered(_ parts: [Self], count: Int) throws -> [Self] {
        guard count > 0, parts.count == count else { throw CloudVideoUploadError.invalidStorageResponse }
        let sorted = parts.sorted { $0.partNumber < $1.partNumber }
        for (index, part) in sorted.enumerated() {
            guard part.partNumber == index + 1, CloudUploadStorage.secureURL(part.url) != nil else {
                throw CloudVideoUploadError.invalidStorageResponse
            }
        }
        return sorted
    }
}

private struct CloudUploadCompletion: Decodable {
    let completeUrl: String
    let completeMethod: String
}

private actor CloudUploadFile {
    static let partSize = 8 * 1_024 * 1_024
    let size: Int64
    private let handle: FileHandle
    private var partHash = Insecure.MD5()

    init(_ file: URL) throws {
        guard file.isFileURL,
              try file.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile == true else {
            throw CloudVideoUploadError.invalidFile
        }
        let handle = try FileHandle(forReadingFrom: file)
        let length = try handle.seekToEnd()
        guard length > 0, length <= UInt64(Self.partSize) * 10_000 else {
            throw CloudVideoUploadError.invalidFile
        }
        try handle.seek(toOffset: 0)
        self.handle = handle
        size = Int64(length)
    }

    deinit { try? handle.close() }

    func checksum(progress: @MainActor @Sendable (Double) -> Void) async throws -> String {
        var hash = Insecure.MD5()
        var readBytes: Int64 = 0
        var reportedPercent = 0
        while readBytes < size {
            try Task.checkCancellation()
            let bytes = try readExactly(min(1_024 * 1_024, Int(size - readBytes)))
            hash.update(data: bytes)
            readBytes += Int64(bytes.count)
            let percent = Int(15 * Double(readBytes) / Double(size))
            if percent != reportedPercent {
                reportedPercent = percent
                await progress(Double(percent) / 100)
            }
        }
        guard try handle.read(upToCount: 1)?.isEmpty ?? true else { throw CloudVideoUploadError.changedFile }
        try handle.seek(toOffset: 0)
        return Self.hex(hash.finalize())
    }

    func readPart(_ count: Int) throws -> Data {
        try Task.checkCancellation()
        let bytes = try readExactly(count)
        partHash.update(data: bytes)
        return bytes
    }

    func verifyUploadedBytes(md5: String) throws {
        guard Self.hex(partHash.finalize()) == md5,
              try handle.read(upToCount: 1)?.isEmpty ?? true else {
            throw CloudVideoUploadError.changedFile
        }
    }

    private func readExactly(_ count: Int) throws -> Data {
        var bytes = Data()
        bytes.reserveCapacity(count)
        while bytes.count < count {
            try Task.checkCancellation()
            guard let chunk = try handle.read(upToCount: count - bytes.count), !chunk.isEmpty else {
                throw CloudVideoUploadError.changedFile
            }
            bytes.append(chunk)
        }
        return bytes
    }

    private static func hex(_ digest: Insecure.MD5Digest) -> String {
        digest.map { String(format: "%02x", $0) }.joined()
    }
}

private final class CloudUploadStorage: Sendable {
    private let session: URLSession
    private let rate: Int?

    private let pause: TransferPause?

    init(rate: Int?, pause: TransferPause?) {
        self.pause = pause
        self.rate = rate
        let configuration = URLSessionConfiguration.ephemeral
        configuration.httpCookieStorage = nil
        configuration.httpShouldSetCookies = false
        configuration.urlCredentialStorage = nil
        configuration.urlCache = nil
        configuration.timeoutIntervalForRequest = 60
        configuration.timeoutIntervalForResource = max(15 * 60, rate.map { Double(CloudUploadFile.partSize) / Double($0) + 120 } ?? 0)
        session = URLSession(configuration: configuration, delegate: RejectCloudUploadRedirects(), delegateQueue: nil)
    }

    deinit { session.invalidateAndCancel() }

    static func secureURL(_ value: String) -> URL? {
        guard let components = URLComponents(string: value),
              components.scheme?.lowercased() == "https", components.host?.isEmpty == false,
              components.user == nil, components.password == nil, components.fragment == nil else { return nil }
        return URL(string: value)
    }

    func begin(at url: String) async throws -> String {
        let (body, _) = try await request(url, method: "POST", contentType: "application/octet-stream")
        guard let result = CloudUploadXML(body), !result.hasError, result.root == "InitiateMultipartUploadResult",
              let uploadID = result.uploadID.trimmingCharacters(in: .whitespacesAndNewlines).nilIfBlank else {
            throw CloudVideoUploadError.invalidStorageResponse
        }
        return uploadID
    }

    func upload(_ bytes: Data, to url: String, progress: @escaping @MainActor @Sendable (Int64) -> Void) async throws -> String {
        let (_, response) = try await request(url, method: "PUT", contentType: "application/octet-stream",
                                              body: bytes, progress: progress)
        guard let header = response.value(forHTTPHeaderField: "ETag")?.trimmingCharacters(in: .whitespacesAndNewlines),
              let tag = header.trimmingCharacters(in: CharacterSet(charactersIn: "\"")).nilIfBlank else {
            throw CloudVideoUploadError.invalidStorageResponse
        }
        return tag
    }

    func complete(at url: String, tags: [String]) async throws {
        guard Self.secureURL(url) != nil else { throw CloudVideoUploadError.invalidStorageResponse }
        let parts = tags.enumerated().map { index, tag in
            let attribute = tag.replacingOccurrences(of: "&", with: "&amp;")
                .replacingOccurrences(of: "<", with: "&lt;")
                .replacingOccurrences(of: ">", with: "&gt;")
            return "<Part><PartNumber>\(index + 1)</PartNumber><ETag>\"\(attribute)\"</ETag></Part>"
        }.joined()
        let payload = Data("<CompleteMultipartUpload>\(parts)</CompleteMultipartUpload>".utf8)
        let body: Data
        do {
            (body, _) = try await request(url, method: "POST", contentType: "application/xml", body: payload)
        } catch CloudVideoUploadError.storageRejected {
            throw CloudVideoUploadError.storageRejected
        } catch {
            throw CloudVideoUploadError.confirmationUncertain
        }
        guard let result = CloudUploadXML(body) else { throw CloudVideoUploadError.confirmationUncertain }
        if result.hasError { throw CloudVideoUploadError.storageRejected }
        guard result.root == "CompleteMultipartUploadResult" else {
            throw CloudVideoUploadError.confirmationUncertain
        }
    }

    private func request(_ address: String, method: String, contentType: String,
                         body: Data? = nil,
                         progress: (@MainActor @Sendable (Int64) -> Void)? = nil) async throws -> (Data, HTTPURLResponse) {
        guard let url = Self.secureURL(address) else { throw CloudVideoUploadError.invalidStorageResponse }
        try Task.checkCancellation()
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 60)
        request.httpMethod = method
        request.setValue(contentType, forHTTPHeaderField: "Content-Type")
        if method == "PUT", let body {
            let pacer = UploadPacer(rate: rate, pause: pause, progress: progress)
            if let rate {
                request.timeoutInterval = max(60, Double(body.count) / Double(rate) + 60)
            }
            let (data, response) = try await session.upload(for: request, from: body, delegate: pacer)
            guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
                throw CloudVideoUploadError.storageRejected
            }
            try await pacer.finish(bytes: body.count)
            return (data, http)
        }
        request.httpBody = body
        let (bytes, response) = try await session.bytes(for: request)
        guard let response = response as? HTTPURLResponse else { throw CloudVideoUploadError.invalidStorageResponse }
        if (300..<500).contains(response.statusCode) {
            throw CloudVideoUploadError.storageRejected
        }
        guard (200..<300).contains(response.statusCode) else { throw CloudVideoUploadError.invalidStorageResponse }
        var data = Data()
        for try await byte in bytes {
            guard data.count < 128 * 1_024 else { throw CloudVideoUploadError.invalidStorageResponse }
            data.append(byte)
        }
        return (data, response)
    }
}

private final class UploadPacer: NSObject, URLSessionTaskDelegate {
    let rate: Int?
    let start = ContinuousClock.now
    let progress: (@MainActor @Sendable (Int64) -> Void)?

    let pause: TransferPause?

    func urlSession(_ session: URLSession, didCreateTask task: URLSessionTask) {
        Task { @MainActor [pause] in pause?.attach(task) }
    }

    init(rate: Int?, pause: TransferPause?, progress: (@MainActor @Sendable (Int64) -> Void)?) {
        self.pause = pause
        self.rate = rate
        self.progress = progress
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didSendBodyData bytesSent: Int64,
                    totalBytesSent: Int64, totalBytesExpectedToSend: Int64) {
        guard task.state == .running else { return }
        guard let rate else {
            Task { @MainActor in progress?(totalBytesSent) }
            return
        }
        let expected = start.advanced(by: .seconds(Double(totalBytesSent) / Double(rate)))
        guard ContinuousClock.now.duration(to: expected) > .milliseconds(40) else {
            Task { @MainActor in progress?(totalBytesSent) }
            return
        }
        task.suspend()
        Task {
            while task.state == .suspended {
                let remaining = ContinuousClock.now.duration(to: expected)
                if remaining <= .zero { break }
                let parts = remaining.components
                let seconds = Double(parts.seconds) + Double(parts.attoseconds) / 1e18
                let sent = max(0, totalBytesSent - Int64(seconds * Double(rate)))
                await progress?(sent)
                try? await Task.sleep(for: min(remaining, .milliseconds(500)))
            }
            if task.state == .suspended { task.resume() }
        }
    }

    func finish(bytes: Int) async throws {
        guard let rate else { return }
        try await Task.sleep(until: start.advanced(by: .seconds(Double(bytes) / Double(rate))), clock: .continuous)
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
        completionHandler(nil)
    }
}

final class RejectCloudUploadRedirects: NSObject, URLSessionTaskDelegate {
    func urlSession(_ session: URLSession, task: URLSessionTask,
                    willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest,
                    completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
        completionHandler(nil)
    }
}

private final class CloudUploadXML: NSObject, XMLParserDelegate {
    private(set) var root = ""
    private(set) var uploadID = ""
    private(set) var hasError = false
    private var elements: [String] = []

    init?(_ data: Data) {
        super.init()
        let parser = XMLParser(data: data)
        parser.delegate = self
        parser.shouldProcessNamespaces = true
        parser.shouldResolveExternalEntities = false
        guard parser.parse() else { return nil }
    }

    func parser(_ parser: XMLParser, didStartElement elementName: String, namespaceURI: String?,
                qualifiedName qName: String?, attributes attributeDict: [String: String]) {
        if elements.isEmpty { root = elementName }
        if elementName == "Error" { hasError = true }
        elements.append(elementName)
    }

    func parser(_ parser: XMLParser, foundCharacters string: String) {
        if elements.count == 2, elements.last == "UploadId" { uploadID += string }
    }

    func parser(_ parser: XMLParser, didEndElement elementName: String, namespaceURI: String?, qualifiedName qName: String?) {
        if !elements.isEmpty { elements.removeLast() }
    }
}
