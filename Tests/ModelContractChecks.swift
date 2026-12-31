import Foundation

@main
enum ModelContractChecks {
    @MainActor static func main() throws {
        let decoder = JSONDecoder()
        for raw in ["file:///private/token", "javascript:alert(1)", "relative/path", ""] {
            precondition(WebAddress.media(raw) == nil)
        }
        let seconds = try decoder.decode(UserRights.self, from: Data(#"{"rightExpireTime":1710000000}"#.utf8))
        let millis = try decoder.decode(UserRights.self, from: Data(#"{"rightExpireTime":"1710000000000"}"#.utf8))
        let iso = try decoder.decode(UserRights.self, from: Data(#"{"rightExpireTime":"2024-03-09T16:00:00Z"}"#.utf8))
        precondition(seconds.expiration == millis.expiration && seconds.expiration == iso.expiration)
        let ad = try decoder.decode(AdConfiguration.self, from: Data(#"{"adType":1,"advertiser":"google","config":{"appId":"demo","adUnitId":"demo"},"displayInterval":5,"adOrder":"15","showIntervalRows":null,"maxHourlyImps":"0"}"#.utf8))
        precondition(ad.displayInterval == 5)
        let interstitial = try decoder.decode(AdConfiguration.self, from: Data(#"{"adType":3,"advertiser":"google","config":{},"displayInterval":"2.5","maxHourlyImps":"3"}"#.utf8))
        let release = ReleaseConfiguration(adList: [ad, interstitial])
        let appOpenInterval = release.appOpenConfiguration?.displayInterval
        let interstitialInterval = release.interstitialConfiguration?.displayInterval
        precondition(appOpenInterval == 5 && interstitialInterval == 2.5)
        precondition(release.interstitialConfiguration?.maxHourlyImps == 3)
        precondition(release.appOpenConfiguration?.maxHourlyImps == 0)
        try checkAdFrequencyLimits(decoder: decoder)
        try checkCloudPolicy(decoder: decoder)
        try checkUploadParts(decoder: decoder)
        try checkFolderUploads(decoder: decoder)
        try checkCloudDownloadSources(decoder: decoder)
        try checkDownloadResponses()
        try checkCloudSizes(decoder: decoder)
        try checkPurchaseRecovery(decoder: decoder)
        let missingInterval = try decoder.decode(AdConfiguration.self, from: Data(#"{"adType":1,"config":{}}"#.utf8))
        precondition(missingInterval.maxHourlyImps == nil)
        let now = Date(timeIntervalSince1970: 1000)
        precondition(!AdDisplayTiming.isDue(intervalSeconds: missingInterval.displayInterval, lastShown: nil, now: now))
        precondition(AdDisplayTiming.isDue(intervalSeconds: appOpenInterval, lastShown: nil, now: now))
        precondition(!AdDisplayTiming.isDue(intervalSeconds: appOpenInterval, lastShown: now.addingTimeInterval(-4), now: now))
        precondition(AdDisplayTiming.isDue(intervalSeconds: appOpenInterval, lastShown: now.addingTimeInterval(-5), now: now))
        precondition(!AdDisplayTiming.isDue(intervalSeconds: interstitialInterval, lastShown: now.addingTimeInterval(-2), now: now))
        precondition(AdDisplayTiming.isDue(intervalSeconds: interstitialInterval, lastShown: now.addingTimeInterval(-2.5), now: now))
        precondition(AdDisplayTiming.isDue(intervalSeconds: 0, lastShown: now, now: now))
        precondition(!AdDisplayTiming.isDue(intervalSeconds: -1, lastShown: nil, now: now))
        precondition(!AdDisplayTiming.isDue(intervalSeconds: .infinity, lastShown: nil, now: now))
        precondition(!AdDisplayTiming.isDue(intervalSeconds: 1, lastShown: now.addingTimeInterval(1), now: now))
        for json in [#"{}"#, #"{"iosVerifyShareKey":null}"#, #"{"iosVerifyShareKey":"  "}"#] {
            let billing = try decoder.decode(IOSBillingConfiguration.self, from: Data(json.utf8))
            let payload = try JSONSerialization.jsonObject(with: JSONSerialization.data(withJSONObject: billing.verificationFields)) as! [String: Any]
            precondition(payload["iosVerifyShareKey"] == nil && payload["sandBoxTest"] as? Bool == false)
        }
        let noBilling = try decoder.decode(ReleaseConfiguration.self, from: Data(#"{"ios":null}"#.utf8))
        let fallback = noBilling.ios ?? .empty
        precondition(fallback.verificationFields["iosVerifyShareKey"] == nil)
        let originalBilling = try decoder.decode(IOSBillingConfiguration.self,
            from: Data(#"{"iosVerifyShareKey":"test-verification-key","sandBoxTest":true}"#.utf8))
        let restoredBilling = try decoder.decode(IOSBillingConfiguration.self, from: JSONEncoder().encode(originalBilling))
        precondition(restoredBilling.verificationFields["iosVerifyShareKey"] as? String == "test-verification-key")
        precondition(restoredBilling.verificationFields["sandBoxTest"] as? Bool == true)
        print("PASS: URL schemes, entitlement timestamps, ad intervals, rolling ad limits, cloud uploads and downloads, optional billing configuration")
    }

    static func checkFolderUploads(decoder: JSONDecoder) throws {
        let files = FileManager.default
        let base = files.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? files.removeItem(at: base) }
        let root = base.appendingPathComponent("Trip", isDirectory: true)
        try files.createDirectory(at: root.appendingPathComponent("Sub/Empty"), withIntermediateDirectories: true)
        for path in ["Day.txt", "Sub/Day.txt", ".hidden"] {
            try Data(path.utf8).write(to: root.appendingPathComponent(path))
        }
        try files.createSymbolicLink(at: root.appendingPathComponent("Loop"), withDestinationURL: root)
        let selection = try UploadFolder(root)
        precondition(selection.files.map(selection.relativePath) == ["Trip/Day.txt", "Trip/Sub/Day.txt"])
        precondition(selection.directories.map(selection.relativePath) == ["Trip", "Trip/Sub", "Trip/Sub/Empty"])
        let empty = try UploadFolder(root.appendingPathComponent("Sub/Empty", isDirectory: true))
        precondition(empty.files.isEmpty && empty.directories.count == 1)
        let records = selection.files.map {
            UploadReceipt(id: UUID(), name: selection.relativePath($0), date: Date(), status: .completed)
        } + [UploadReceipt(id: UUID(), name: "Pending.txt", date: Date(), status: .interrupted)]
        let encoded = try JSONEncoder().encode(records)
        let restored = try decoder.decode([UploadReceipt].self, from: encoded)
        precondition(restored.map(\.id) == records.map(\.id))
        precondition(restored.map(\.name) == ["Trip/Day.txt", "Trip/Sub/Day.txt", "Pending.txt"])
        precondition(restored.map(\.failed) == [false, false, true])
        precondition(UploadReceipt.key(ServiceID("1")) != UploadReceipt.key(ServiceID("2")))
    }

    private static func checkUploadParts(decoder: JSONDecoder) throws {
        func parts(_ numbers: [String], count: Int, base: String = "https://example.invalid") throws -> [CloudUploadPart] {
            let rows = numbers.enumerated().map { index, number in
                #"{"partNumber":\#(number),"url":"\#(base)/\#(index)?key=a%2Bb%2F"}"#
            }
            let json = #"{"code":0,"data":[\#(rows.joined(separator: ","))],"msg":""}"#
            let result = try decoder.decode(APIEnvelope<[CloudUploadPart]>.self, from: Data(json.utf8))
            return try CloudUploadPart.ordered(result.data ?? [], count: count)
        }
        let single = try parts([#""1""#], count: 1)
        precondition(single.first?.partNumber == 1)
        let mixed = try parts([#""2""#, "1", #""3""#], count: 3)
        precondition(mixed.map(\.partNumber) == [1, 2, 3])
        precondition(mixed.first?.url == "https://example.invalid/1?key=a%2Bb%2F")
        for invalid in ["0", "-1", "10001", "true", "null", #""1.5""#, #""""#, #""abc""#] {
            precondition((try? parts([invalid], count: 1)) == nil)
        }
        for invalid in [["1"], ["1", #""1""#], ["1", "3"], ["1", "2", "3"]] {
            precondition((try? parts(invalid, count: 2)) == nil)
        }
        precondition((try? parts(["1"], count: 1, base: "http://example.invalid")) == nil)
    }

    private static func checkPurchaseRecovery(decoder: JSONDecoder) throws {
        let legacy = Data(#"{"id":"binding","orderID":"order","productID":"monthly","owner":{"userId":"first","accessToken":"token"},"apiHost":"https://example.invalid","billing":{"iosVerifyShareKey":"key"},"transactionIDs":[],"confirmedIDs":[],"abandoned":false}"#.utf8)
        var order = try decoder.decode(PurchaseRecord.self, from: legacy)
        let deferred = try unwrapPending(order)
        precondition(deferred.transactionIDs.isEmpty)
        precondition(order.afterDeleting(ownerID: "second")?.owner?.accessToken == "token")
        let awaiting = order.afterDeleting(ownerID: "first")
        precondition(awaiting?.id == order.id && awaiting?.owner == nil)
        precondition(awaiting?.afterRestoring(transactionID: "approved") == nil)
        order.abandoned = true
        precondition(order.afterDeleting(ownerID: "first") == nil)
        order.abandoned = false
        order.transactionIDs = ["prior", "paid", "renewal"]
        order.confirmedIDs = ["prior"]
        order.originalTransactionID = "prior"
        let charged = try unwrapPending(order)
        precondition(!Set([charged]).isSubset(of: [deferred]))
        precondition(charged.transactionIDs == ["paid", "renewal"])
        order.failure = PurchaseFailure(status: "error", transactionID: "other", receipt: "receipt")
        let data = try JSONEncoder().encode(order.afterDeleting(ownerID: "first"))
        let saved = try decoder.decode(PurchaseRecord.self, from: data)
        precondition(saved.owner == nil && saved.failure == nil && saved.billing.iosVerifyShareKey == nil)
        precondition(saved.orderID == order.orderID && saved.originalTransactionID == "prior")
        precondition(saved.confirmedIDs.isEmpty && saved.transactionIDs == charged.transactionIDs)
        precondition(saved.afterDeleting(ownerID: "first")?.pending == charged)
        let remaining = saved.afterRestoring(transactionID: "paid")
        precondition(remaining?.transactionIDs == ["renewal"])
        precondition(remaining?.afterRestoring(transactionID: "renewal") == nil)
        order.confirmedIDs = order.transactionIDs
        precondition(order.pending == nil && order.afterDeleting(ownerID: "first") == nil)
    }

    private static func unwrapPending(_ order: PurchaseRecord) throws -> PendingPurchase {
        guard let pending = order.pending else { throw GlamoError.invalidResponse }
        return pending
    }

    private static func checkCloudPolicy(decoder: JSONDecoder) throws {
        let wire = #"""
        {
          "quotaConfig": {"dailyWatchLimit":"4","firstAdRewardWatchCount":7,"favoriteBaseLimit":"12"},
          "adList": [null, {"adType":"bad"}, {"adType":"1","advertiser":"google","displayInterval":"0","maxHourlyImps":"2"}],
          "lcList":{"us":1}
        }
        """#
        let release = try decoder.decode(ReleaseConfiguration.self, from: Data(wire.utf8))
        precondition(release.cloudStoragePolicy?.baseGB == 12)
        precondition(release.cloudStoragePolicy?.dailyRewardLimit == 4)
        precondition(release.cloudStoragePolicy?.rewardGB == 7)
        precondition(release.appOpenConfiguration?.displayInterval == 0)
        precondition(release.appOpenConfiguration?.maxHourlyImps == 2)
        let encoded = #"{"quotaConfig":"{\"dailyWatchLimit\":\"0\",\"favoriteBaseLimit\":0,\"firstAdRewardWatchCount\":\"\"}"}"#
        let zero = try decoder.decode(ReleaseConfiguration.self, from: Data(encoded.utf8))
        precondition(zero.cloudStoragePolicy?.baseGB == 0)
        precondition(zero.cloudStoragePolicy?.dailyRewardLimit == 0)
        precondition(zero.cloudStoragePolicy?.rewardGB == 0)
        precondition(zero.cloudStoragePolicy?.capacityBytes(isPlus: false, rewardCount: 1) == 0)

        let empty = try decoder.decode(ReleaseConfiguration.self, from: Data("{}".utf8))
        precondition(empty.cloudStoragePolicy?.baseGB == 5)
        precondition(empty.cloudStoragePolicy?.dailyRewardLimit == 3)
        precondition(empty.cloudStoragePolicy?.rewardGB == 2)
        precondition(empty.cloudStoragePolicy?.capacityBytes(isPlus: false, rewardCount: 0) == 5_000_000_000)
        precondition(empty.cloudStoragePolicy?.capacityBytes(isPlus: false, rewardCount: 1) == 7_000_000_000)

        func policy(_ fields: String) throws -> CloudStoragePolicy {
            try decoder.decode(CloudStoragePolicy.self, from: Data(fields.utf8))
        }
        let sample = try policy(#"{"favoriteBaseLimit":5,"dailyWatchLimit":5,"firstAdRewardWatchCount":3}"#)
        precondition(sample.capacityBytes(isPlus: false, rewardCount: 5) == 20_000_000_000)
        precondition(sample.capacityBytes(isPlus: true, rewardCount: 5) == 10_000_000_000_000)
        precondition(sample.capacityBytes(isPlus: nil, rewardCount: 0) == nil)
        let expiry = Date(timeIntervalSince1970: 1_800_000_000)
        let gift = CloudStorageAccess.plus(until: expiry)
        let before = expiry.addingTimeInterval(-1)
        let after = expiry.addingTimeInterval(1)
        precondition(sample.capacityBytes(isPlus: gift.isPlus(at: before), rewardCount: 0) == 10_000_000_000_000)
        precondition(sample.capacityBytes(isPlus: gift.isPlus(at: expiry), rewardCount: 0) == 5_000_000_000)
        precondition(sample.capacityBytes(isPlus: gift.isPlus(at: after), rewardCount: 2) == 11_000_000_000)
        let paid = CloudStorageAccess.plus(until: expiry.addingTimeInterval(3600))
        precondition(sample.capacityBytes(isPlus: paid.isPlus(at: after), rewardCount: 0) == 10_000_000_000_000)
        precondition(CloudStorageAccess.unknown.isPlus(at: after) == nil)
        precondition(CloudStorageAccess.free.isPlus(at: before) == false)
        let padded = try policy(#"{"favoriteBaseLimit":" 1.00 ","dailyWatchLimit":"1.0","firstAdRewardWatchCount":" 2 "}"#)
        precondition(padded.baseGB == 1 && padded.dailyRewardLimit == 1 && padded.rewardGB == 2)
        precondition(padded.capacityBytes(isPlus: gift.isPlus(at: expiry), rewardCount: 0) == 1_000_000_000)
        precondition(padded.capacityBytes(isPlus: gift.isPlus(at: after), rewardCount: 1) == 3_000_000_000)
        let legacy = try policy(#"{"favoriteBaseLimit":null,"unlimitedAfterAdCount":"8","dailyWatchLimit":null}"#)
        precondition(legacy.baseGB == 8 && legacy.dailyRewardLimit == 3)
        let changed = try policy(#"{"favoriteBaseLimit":0,"unlimitedAfterAdCount":8,"firstAdRewardWatchCount":4}"#)
        precondition(changed.baseGB == 0)
        precondition(sample.capacityBytes(isPlus: false, rewardCount: 2) == 11_000_000_000)
        precondition(changed.capacityBytes(isPlus: false, rewardCount: 2) == 8_000_000_000)
        let invalid = try policy(#"{"favoriteBaseLimit":-1,"unlimitedAfterAdCount":9,"dailyWatchLimit":true,"firstAdRewardWatchCount":1.5}"#)
        precondition(invalid.baseGB == nil && invalid.dailyRewardLimit == 0 && invalid.rewardGB == 0)
        precondition(invalid.capacityBytes(isPlus: false, rewardCount: 0) == nil)
        precondition(sample.capacityBytes(isPlus: false, rewardCount: Int.max) == nil)
    }

    private static func checkCloudDownloadSources(decoder: JSONDecoder) throws {
        func node(_ fields: String) throws -> CloudDriveNode {
            let data = #"{"id":1,"parentId":0,"isFolder":false,"externalLinks":"clip",\#(fields)}"#
            return try decoder.decode(CloudDriveNode.self, from: Data(data.utf8))
        }
        let batch = #"{"netDiskInfo":{"isFolder":false,"flow_virtual_net_disk":"clip","fileSize":1200,"originUrl":"https://example.invalid/detail.mp4"}}"#
        let detail = try decoder.decode(LandingResource.self, from: Data(batch.utf8)).collection(id: "clip")
        let full = try node(#""fileSize":1400,"fileUrl":"https://example.invalid/tree.mp4""#).withFlowDetail(detail)
        precondition(full.originalURL?.lastPathComponent == "tree.mp4" && full.displayFileSize == 1400)
        let complete = try node(#""name":"clip.mp4","length":"00:01:07","fileSize":1400,"fileUrl":"https://example.invalid/tree.mp4","coverUrl":"https://example.invalid/cover.jpg""#)
        precondition(complete.supplementalLink == nil && complete.videoDuration == 67)
        let incomplete = try node(#""fileSize":1400,"m3u8Url":"https://example.invalid/index.m3u8""#)
        precondition(incomplete.supplementalLink == "clip" && incomplete.originalURL == nil)
        let empty = try node(#""fileSize":0,"originUrl":null,"fileUrl":"""#).withFlowDetail(detail)
        precondition(empty.originalURL?.lastPathComponent == "detail.mp4" && empty.displayFileSize == 1200)
        let nested = try node(#""originUrl":"https://example.invalid/index.m3u8","netDiskInfo":{"fileSize":42,"originUrl":"https://example.invalid/nested.mp4?token=one%2Btwo"}"#)
        precondition(nested.originalURL?.absoluteString == "https://example.invalid/nested.mp4?token=one%2Btwo")
        precondition(nested.displayFileSize == 42)
        let alternatives = try node(#""originUrl":"https://example.invalid/one.mp4","fileUrl":"https://example.invalid/two.mp4","netDiskInfo":{"fileUrl":"https://example.invalid/two.mp4"}"#)
        precondition(alternatives.treeFileURLs.map(\.lastPathComponent) == ["one.mp4", "two.mp4"])
        let stream = try node(#""fileUrl":"https://example.invalid/video.M3U8?x=1","previewUrl":"https://example.invalid/cover.jpg""#)
        precondition(stream.originalURL == nil)
        let mixed = #"{"netDiskInfo":{"isFolder":false,"originUrl":""},"fileUrl":"https://example.invalid/mixed.mp4"}"#
        let mixedItem = try decoder.decode(LandingResource.self, from: Data(mixed.utf8)).collection(id: "clip")
        precondition(mixedItem?.fileURL?.lastPathComponent == "mixed.mp4")
        precondition(incomplete.treePlaylist?.pathExtension == "m3u8")
        precondition(stream.treePlaylist?.pathExtension == "M3U8")
        let hls = #"{"netDiskInfo":{"isFolder":false,"fileSize":5888912,"landingPage":"clip","name":"Video.mp4","fileUrl":"https://example.invalid/master.m3u8","originUrl":"https://example.invalid/master.m3u8"}}"#
        let video = try decoder.decode(LandingResource.self, from: Data(hls.utf8)).collection(id: "clip")
        precondition(video?.fileURL == nil && video?.downloadPlaylist?.lastPathComponent == "master.m3u8")
        precondition(video?.byteCount == 5_888_912)
        let preview = try node(#""previewUrl":"https://example.invalid/teaser.m3u8""#)
        precondition(preview.treePlaylist == nil)
        let pending = #"{"id":2,"flowNetDiskId":"42","parentId":0,"name":"photo.png","isFolder":false,"fileSize":null,"externalLinks":null,"m3u8Url":null}"#
        let upload = try decoder.decode(CloudDriveNode.self, from: Data(pending.utf8))
        precondition(upload.needsPreviewRefresh && upload.needsDownloadRefresh)
        precondition(upload.downloadActionTitle == "Download file")
        for name in ["video.mp4", "note.pdf"] {
            let raw = pending.replacingOccurrences(of: "photo.png", with: name)
            let file = try decoder.decode(CloudDriveNode.self, from: Data(raw.utf8))
            precondition(file.downloadActionTitle == "Download file" && file.needsPreviewRefresh && file.needsDownloadRefresh)
        }
        let folder = try decoder.decode(CloudDriveNode.self, from: Data(#"{"id":3,"parentId":0,"isFolder":true}"#.utf8))
        precondition(folder.downloadActionTitle == nil && !folder.needsPreviewRefresh && !folder.needsDownloadRefresh)
        precondition(incomplete.downloadActionTitle == "Download video")
        precondition(complete.downloadActionTitle == "Download file")
        let pdf = try node(#""name":"note.pdf","fileUrl":"https://example.invalid/note.pdf""#)
        precondition(pdf.documentURL != nil && !pdf.needsPreviewRefresh && !pdf.needsDownloadRefresh)
        let image = try node(#""name":"photo.png","netDiskInfo":{"previewUrl":"https://example.invalid/preview.png"}"#)
        precondition(image.photoURL?.lastPathComponent == "preview.png" && image.originalURL == nil)
        precondition(!image.needsDownloadRefresh && !image.needsPreviewRefresh)
        let ready = pending.dropLast() + #","originUrl":"https://example.invalid/full.png"}"#
        let available = try decoder.decode(CloudDriveNode.self, from: Data(ready.utf8))
        precondition(available.photoURL == available.originalURL && !available.needsDownloadRefresh && !available.needsPreviewRefresh)
        precondition(WebAddress.downloadPlaylist([WebAddress.media("https://user@example.invalid/private.m3u8")]) == nil)
    }

    private static func checkDownloadResponses() throws {
        func response(_ status: Int, length: Int, range: String? = nil) -> HTTPURLResponse {
            var headers = ["Content-Length": String(length)]
            headers["Content-Range"] = range
            return HTTPURLResponse(url: URL(string: "https://example.invalid/clip.mp4")!, statusCode: status,
                                   httpVersion: "HTTP/1.1", headerFields: headers)!
        }
        let full = response(200, length: 1200)
        try CloudDownloadError.validate(full, expectedBytes: 1200, received: 1200)
        try CloudDownloadError.validate(response(206, length: 1200, range: "bytes 0-1199/1200"), expectedBytes: nil, received: 1200)
        let partial = response(206, length: 600, range: "bytes 0-599/1200")
        precondition((try? CloudDownloadError.validate(partial, expectedBytes: nil, received: 600)) == nil)
        precondition((try? CloudDownloadError.validate(response(206, length: 600), expectedBytes: nil, received: 600)) == nil)
        precondition((try? CloudDownloadError.validate(full, expectedBytes: 1400, received: 1200)) == nil)
        precondition((try? CloudDownloadError.validate(full, expectedBytes: 1200, received: 100)) == nil)
        precondition((try? CloudDownloadError.validate(response(403, length: 0), expectedBytes: nil)) == nil)
        for invalid in ["\u{FEFF}#EXTM3U", "  <html>", #"{"code":403}"#] {
            precondition((try? CloudDownloadError.validatePrefix(Data(invalid.utf8), video: true, mimeType: "application/octet-stream")) == nil)
        }
        try CloudDownloadError.validatePrefix(Data("{}".utf8), video: false, mimeType: "application/json")
    }

    @MainActor private static func checkCloudSizes(decoder: JSONDecoder) throws {
        let config = #"{"favoriteBaseLimit":"1","dailyWatchLimit":1,"firstAdRewardWatchCount":"2"}"#
        let policy = try decoder.decode(CloudStoragePolicy.self, from: Data(config.utf8))
        precondition(policy.capacityBytes(isPlus: false, rewardCount: 0) == 1_000_000_000)
        precondition(policy.capacityBytes(isPlus: false, rewardCount: 1) == 3_000_000_000)

        let wire = #"""
        {"total":"4","list":[
            {"id":1,"parentId":0,"isFolder":true,"fileSize":"684800000"},
            {"id":2,"parentId":0,"isFolder":false,"fileSize":0,"netDiskInfo":{"fileSize":" 38700000.00 "}},
            {"id":3,"parentId":1,"isFolder":false,"fileSize":123,"netDiskInfo":{"fileSize":456}},
            {"id":4,"parentId":1,"isFolder":false,"fileSize":null}
        ]}
        """#
        let page = try decoder.decode(CloudDrivePage.self, from: Data(wire.utf8))
        precondition(page.list.map(\.fileSize) == [684_800_000, 38_700_000, 123, nil])
        for invalid in ["-1", "1.2", "9223372036854775808", "20 MB", ""] {
            precondition(invalid.cloudFileBytes == nil)
        }
        let listing = #"{"total":2,"list":[{"fileSize":123,"netDiskInfo":{"isFolder":false,"flow_virtual_net_disk":"source","landingPage":"page","fileSize":0}},{"isFolder":true,"landingPage":"folder","fileSize":456}]}"#
        let sharedPage = try decoder.decode(LandingResourcePage.self, from: Data(listing.utf8))
        precondition(!sharedPage.hasMore(after: 1))
        precondition(sharedPage.list[0].listedFile?.link == "source")
        precondition(sharedPage.list[0].listedFile?.bytes == 123)
        precondition(sharedPage.list[0].collection()?.byteCount == 123)
        precondition(sharedPage.list[1].listedFile == nil)
        let hits = #"{"hasMore":true,"nextCursor":"next","list":[{"videoId":1,"shortLink":"folder"},{"videoId":2,"shortLink":"source"},{"videoId":3,"shortLink":"other"}]}"#
        let search = try decoder.decode(LessonFeedPage.self, from: Data(hits.utf8))
        let resolved = search.resolvingShares([
            "source": sharedPage.list[0].collection()!, "folder": sharedPage.list[1].collection()!
        ])
        precondition(resolved.hasMore && resolved.nextCursor == "next")
        precondition(resolved.list[0].resource?.isFolder == true && resolved.list[0].clip == nil)
        precondition(resolved.list[1].resource?.id == "2" && resolved.list[1].resource?.byteCount == 123)
        precondition(resolved.list[2].resource == search.list[2].resource)
        let suite = UUID().uuidString
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let owner = ServiceID("first")
        func node(_ size: String, flow: String = "12", link: String = "clip") throws -> CloudDriveNode {
            let json = #"{"id":2,"parentId":0,"flowNetDiskId":"\#(flow)","externalLinks":"\#(link)","isFolder":false,"fileSize":\#(size)}"#
            return try decoder.decode(CloudDriveNode.self, from: Data(json.utf8))
        }
        let bound = try node("0").verifiedBinding(expectedBytes: 155_438)
        let missing = try node("null")
        let conflict = try node("987")
        precondition((try? conflict.verifiedBinding(expectedBytes: 155_438)) == nil)
        precondition((try? missing.verifiedBinding(expectedBytes: 0)) == nil)
        let cache = ConfirmedCloudSizes(defaults: defaults)
        cache.recordBindings([bound], owner: owner)
        precondition(cache.pendingWrites(owner: owner) == [2: 0])
        let restored = ConfirmedCloudSizes(defaults: defaults)
        precondition(restored.size(for: missing, owner: owner) == 155_438)
        precondition(restored.size(for: missing, owner: ServiceID("second")) == nil)
        let changedSource = try node("null", flow: "13")
        let changedLink = try node("null", link: "different")
        precondition(restored.size(for: changedSource, owner: owner) == nil)
        precondition(restored.size(for: changedLink, owner: owner) == nil)
        restored.remove(owner: owner, id: 2)
        precondition(restored.size(for: missing, owner: owner) == nil)
        restored.rememberFiles([bound], owner: owner)
        precondition(restored.pendingWrites(owner: owner).isEmpty)
        precondition(restored.size(for: missing, owner: owner) == 155_438)

        let legacyFile = try node("null", link: "")
        let source = try decoder.decode(LandingResource.self, from: Data(#"{"netDiskInfo":{"id":"12","fileSize":7200000,"isFolder":false}}"#.utf8))
        let nested = try decoder.decode(CloudDriveNode.self, from: Data(#"{"id":3,"parentId":0,"isFolder":false,"netDiskInfo":{"id":12}}"#.utf8))
        let partial = try decoder.decode(LandingResource.self, from: Data(#"{"id":12,"isFolder":false,"fileSize":0}"#.utf8))
        precondition(partial.listedFile == nil)
        var folderListing = CloudFolderListing()
        folderListing.add(partial.storageFile)
        precondition(folderListing.matches([legacyFile], recovered: [:]))
        precondition(!folderListing.matches([changedSource], recovered: [:]))
        folderListing.add(partial.storageFile)
        precondition(!folderListing.matches([legacyFile, nested], recovered: [:]))
        var sized = CloudFolderListing()
        sized.add(source.storageFile)
        precondition(!sized.matches([legacyFile], recovered: [legacyFile.id: 100]))
        precondition(sized.matches([legacyFile], recovered: [legacyFile.id: 7_200_000]))
        sized.add(nil)
        precondition(!sized.matches([legacyFile], recovered: [:]))
        let data = source.storageFile!
        var index = CloudFileSizeIndex()
        index.add(sourceID: data.sourceID, link: data.link, bytes: data.bytes)
        precondition(index.size(for: legacyFile) == 7_200_000)
        precondition(index.size(for: nested) == 7_200_000)
        precondition(index.size(for: changedSource) == nil)
        index.add(sourceID: "12", link: nil, bytes: 8_000_000)
        precondition(index.size(for: legacyFile) == nil)
        index.add(sourceID: nil, link: "https://example.com/clip", bytes: 7_200_000)
        precondition(index.size(for: missing) == nil)
        let noID = try node("0", flow: "0")
        precondition(index.size(for: noID) == 7_200_000)
        var byLink = CloudFolderListing()
        byLink.add(try decoder.decode(LandingResource.self, from: Data(#"{"isFolder":false,"landingPage":"clip","fileSize":null}"#.utf8)).storageFile)
        precondition(byLink.matches([noID], recovered: [:]))
        precondition(!byLink.matches([changedLink], recovered: [:]))
        restored.rememberFiles([try legacyFile.verifiedBinding(expectedBytes: 7_200_000)], owner: owner)
        let relaunched = ConfirmedCloudSizes(defaults: defaults)
        precondition(relaunched.size(for: legacyFile, owner: owner) == 7_200_000)
        let unidentified = try node("null", flow: "0", link: "")
        precondition(relaunched.size(for: unidentified, owner: owner) == nil)
        precondition(relaunched.size(for: changedSource, owner: owner) == nil)
        precondition(relaunched.size(for: legacyFile, owner: ServiceID("second")) == nil)
    }

    private static func checkAdFrequencyLimits(decoder: JSONDecoder) throws {
        for value in ["2", #""2""#] {
            let json = #"{"adType":1,"config":{},"maxHourlyImps":\#(value)}"#
            let ad = try decoder.decode(AdConfiguration.self, from: Data(json.utf8))
            precondition(ad.maxHourlyImps == 2)
        }
        for value in ["null", "-1", "1.5", #""invalid""#] {
            let json = #"{"adType":1,"config":{},"displayInterval":5,"maxHourlyImps":\#(value)}"#
            let ad = try decoder.decode(AdConfiguration.self, from: Data(json.utf8))
            precondition(ad.maxHourlyImps == nil && ad.displayInterval == 5)
        }

        let suite = "AdFrequencyChecks.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let key = "last-impression"
        let first = Date(timeIntervalSince1970: 3_550)
        defaults.set(first, forKey: key)
        let history = AdImpressionHistory(key: key, defaults: defaults)
        let second = first.addingTimeInterval(60)
        precondition(!history.isDue(intervalSeconds: 5, maxHourlyImps: 1, now: second))
        precondition(history.isDue(intervalSeconds: 5, maxHourlyImps: 2, now: second))
        history.record(at: second)

        let restored = AdImpressionHistory(key: key, defaults: defaults)
        precondition(!restored.isDue(intervalSeconds: 5, maxHourlyImps: 0, now: second))
        precondition(restored.isDue(intervalSeconds: 5, maxHourlyImps: 0, now: second.addingTimeInterval(5)))
        precondition(!restored.isDue(intervalSeconds: 0, maxHourlyImps: 2, now: second))
        precondition(restored.isDue(intervalSeconds: 0, maxHourlyImps: 0, now: second))
        precondition(!restored.isDue(intervalSeconds: 5, maxHourlyImps: 2, now: first.addingTimeInterval(3_599)))
        let boundary = first.addingTimeInterval(3_600)
        precondition(restored.isDue(intervalSeconds: 5, maxHourlyImps: 2, now: boundary))
        precondition(!restored.isDue(intervalSeconds: 3_600, maxHourlyImps: 2, now: boundary))
        restored.record(at: boundary)
        precondition(!restored.isDue(intervalSeconds: 0, maxHourlyImps: 2, now: second.addingTimeInterval(3_599)))
        precondition(restored.isDue(intervalSeconds: 0, maxHourlyImps: 2, now: second.addingTimeInterval(3_600)))

        let trigger = AdImpressionHistory(key: "daily", defaults: defaults)
        let resumed = AdImpressionHistory(key: "daily", defaults: defaults)
        let tomorrow = Calendar.current.date(byAdding: .day, value: 1, to: boundary)!
        precondition(!trigger.claimSecondGuide(owner: "A", at: boundary))
        trigger.recordInterstitial(owner: "A", at: boundary)
        precondition(!resumed.claimSecondGuide(owner: "B", at: boundary))
        precondition(resumed.claimSecondGuide(owner: "A", at: boundary))
        precondition(!trigger.claimSecondGuide(owner: "A", at: boundary))
        resumed.recordInterstitial(owner: "A", at: boundary)
        precondition(!trigger.claimSecondGuide(owner: "A", at: boundary))
        precondition(!trigger.claimSecondGuide(owner: "A", at: tomorrow))
        resumed.recordInterstitial(owner: "A", at: tomorrow)
        precondition(trigger.claimSecondGuide(owner: "A", at: tomorrow))

        let save = AdImpressionHistory(key: "interstitial", defaults: defaults)
        let playback = AdImpressionHistory(key: "interstitial", defaults: defaults)
        precondition(save.isDue(intervalSeconds: 0, maxHourlyImps: 1, now: boundary))
        save.record(at: boundary)
        precondition(!playback.isDue(intervalSeconds: 0, maxHourlyImps: 1, now: boundary))
        precondition(!playback.isDue(intervalSeconds: 10, maxHourlyImps: 0, now: boundary))
        precondition(playback.isDue(intervalSeconds: 0, maxHourlyImps: 0, now: boundary))
        precondition(playback.isDue(intervalSeconds: 10, maxHourlyImps: 2, now: boundary.addingTimeInterval(10)))
        let json = #"{"adList":[{"adType":1,"advertiser":"google","config":{},"displayInterval":0,"maxHourlyImps":"0"},{"adType":3,"advertiser":"google","config":{},"displayInterval":"0","maxHourlyImps":0}]}"#
        let zero = try decoder.decode(ReleaseConfiguration.self, from: Data(json.utf8))
        for config in [zero.appOpenConfiguration, zero.interstitialConfiguration] {
            precondition(config?.displayInterval == 0 && config?.maxHourlyImps == 0)
            precondition(playback.isDue(intervalSeconds: config?.displayInterval, maxHourlyImps: config?.maxHourlyImps, now: boundary))
        }
    }
}
