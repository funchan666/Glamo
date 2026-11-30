import CryptoKit
import Foundation

enum CloudVideoUploadError: LocalizedError {
    case invalidFile
    case changedFile
    case invalidStorageResponse
    case storageRejected
    case recordRejected(String?)
    case confirmationUncertain

    var errorDescription: String? {
        switch self {
        case .invalidFile: return "Choose a nonempty video file that fits the upload limit."
        case .changedFile: return "This file changed during upload. Please try again."
        case .invalidStorageResponse: return "Ecloud returned invalid upload details. Please try again."
        case .storageRejected: return "Couldn’t upload to Ecloud"
        case .recordRejected(let message): return message ?? "Couldn’t upload to Ecloud"
        case .confirmationUncertain: return "Ecloud couldn’t confirm this upload."
        }
    }
}

extension APIClient {
    func uploadCloudVideo(file: URL, name: String, progress: @escaping @MainActor (Double) -> Void) async throws -> String {
        try await prepareVisitor()
        guard let owner = session?.userId else { throw GlamoError.unauthorized }
        guard let name = name.nilIfBlank else { throw CloudVideoUploadError.invalidFile }

        let input = try CloudUploadFile(file)
        let md5 = try await input.checksum(progress: progress)
        let size = input.size
        let count = Int((size - 1) / Int64(CloudUploadFile.partSize)) + 1
        let initial: CloudUploadInitialization = try await cloudUploadRequest(
            "/s3/multipart/init/presign/get", owner: owner,
            query: ["md5": md5, "fileName": name]
        )
        if initial.instantUpload == true, initial.shortLink?.nilIfBlank != nil {
            throw CloudVideoUploadError.confirmationUncertain
        }
        guard let fileKey = initial.fileKey?.nilIfBlank,
              let initURL = initial.initUrl?.nilIfBlank else {
            if initial.instantUpload == true { throw CloudVideoUploadError.confirmationUncertain }
            throw CloudVideoUploadError.invalidStorageResponse
        }
        try Task.checkCancellation()
        let storage = CloudUploadStorage()
        let uploadID = try await storage.begin(at: initURL)
        let uploadQuery = ["uploadId": uploadID, "fileKey": fileKey]
        var partQuery = uploadQuery
        partQuery["partCount"] = String(count)
        let presignedParts: [CloudUploadPart] = try await cloudUploadRequest(
            "/s3/multipart/part/presign/get", owner: owner, query: partQuery
        )
        let parts = presignedParts.sorted { $0.partNumber < $1.partNumber }
        guard parts.count == count, parts.enumerated().allSatisfy({ index, part in
            part.partNumber == index + 1 && CloudUploadStorage.secureURL(part.url) != nil
        }) else { throw CloudVideoUploadError.invalidStorageResponse }

        var tags: [String] = []
        var uploadedBytes: Int64 = 0
        progress(0.20)
        for part in parts {
            let bytes = try await input.readPart(min(CloudUploadFile.partSize, Int(size - uploadedBytes)))
            tags.append(try await storage.upload(bytes, to: part.url))
            uploadedBytes += Int64(bytes.count)
            progress(0.20 + 0.77 * Double(uploadedBytes) / Double(size))
        }
        try await input.verifyUploadedBytes(md5: md5)

        let completion: CloudUploadCompletion = try await cloudUploadRequest(
            "/s3/multipart/complete", owner: owner, query: uploadQuery
        )
        try Task.checkCancellation()
        guard session?.userId == owner else { throw GlamoError.unauthorized }
        try await storage.complete(at: completion.completeUrl, tags: tags)
        progress(0.99)

        do {
            // The record can already exist even if its response is lost.
            try Task.checkCancellation()
            let payload: [String: Any] = [
                "name": name, "md5": md5, "size": size, "originUrl": fileKey
            ]
            let body = try JSONSerialization.data(withJSONObject: payload)
            let result: CloudUploadRecord = try await cloudUploadRequest(
                "/video/saveOrUpdate", owner: owner, method: "POST", body: body
            )
            guard let id = result.id.value.nilIfBlank else { throw CloudVideoUploadError.confirmationUncertain }
            try confirmCloudDriveChange(owner: owner)
            progress(1)
            return id
        } catch CloudVideoUploadError.recordRejected(let message) {
            throw CloudVideoUploadError.recordRejected(message)
        } catch {
            throw CloudVideoUploadError.confirmationUncertain
        }
    }
}

private struct CloudUploadInitialization: Decodable {
    let fileKey: String?
    let initUrl: String?
    let instantUpload: Bool?
    let shortLink: String?

    private enum CodingKeys: String, CodingKey {
        case fileKey, initUrl, shortLink
        case instantUpload = "InstantUpload"
    }
}

private struct CloudUploadPart: Decodable {
    let partNumber: Int
    let url: String
}

private struct CloudUploadCompletion: Decodable {
    let completeUrl: String
}

private struct CloudUploadRecord: Decodable {
    let id: ServiceID
}

private actor CloudUploadFile {
    static let partSize = 10 * 1_024 * 1_024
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
        // S3 multipart permits at most 10,000 parts.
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

    init() {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.httpCookieStorage = nil
        configuration.httpShouldSetCookies = false
        configuration.urlCredentialStorage = nil
        configuration.urlCache = nil
        configuration.timeoutIntervalForRequest = 60
        configuration.timeoutIntervalForResource = 15 * 60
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

    func upload(_ bytes: Data, to url: String) async throws -> String {
        let (_, response) = try await request(url, method: "PUT", contentType: "application/octet-stream", body: bytes)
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
        // A completed HTTP status can still carry an S3 Error XML response.
        guard let result = CloudUploadXML(body) else { throw CloudVideoUploadError.confirmationUncertain }
        if result.hasError { throw CloudVideoUploadError.storageRejected }
        guard result.root == "CompleteMultipartUploadResult" else {
            throw CloudVideoUploadError.confirmationUncertain
        }
    }

    private func request(_ address: String, method: String, contentType: String,
                         body: Data? = nil) async throws -> (Data, HTTPURLResponse) {
        guard let url = Self.secureURL(address) else { throw CloudVideoUploadError.invalidStorageResponse }
        try Task.checkCancellation()
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 60)
        request.httpMethod = method
        request.httpBody = body
        request.setValue(contentType, forHTTPHeaderField: "Content-Type")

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
