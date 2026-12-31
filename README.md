# Ecloud

Ecloud combines a guest cloud drive and a local video library for iPhone. Import videos from Files or Photos, organize them in folders, and browse by name or date in grid or list view. Files supports selecting multiple videos.

Open a file to play it. The player shares its queue and position with the in-app mini player. Activity shows local import and export results.

Home shows recent saves and playback history. Focus the search field for recent searches. Submitting a file name, shared URL or short code sends the original query to search-check. Incoming links open a share list. Free users can select and save files, then open them from Files. Plus includes direct previews of shared photos, audio, videos and supported documents.

Version 1.4.0 adds file uploads and share creation from the cloud drive. See the [1.4.0 integration checklist](docs/Ecloud-1.4.0-对接与验收.md) for the client API mapping and outstanding release checks.

Open `Glamo.xcodeproj` and select the shared `Glamo` scheme. The minimum deployment target is iOS 17. The Duo layout paths use the iOS 27.1 SDK. The app supports portrait and landscape.

## Storage and purchases

- Imported videos are copied into the app's local library. Existing files are read from the same index. Folders, file names, and viewing positions live in that index.
- Ecloud Plus removes ads. Plus also offers up to 10 TB of cloud storage and faster transfers. Cloud space uses the guest’s saved file sizes. The service sets the base storage, daily reward limit and space per reward for free accounts. The daily reset is 04:00 UTC. Local imports stay on the device. Uploading to the cloud requires a separate selection and confirmation. Open Plus to see available plans and restore purchases.
- Both build configurations use the production monthly and yearly Ecloud Plus product IDs in `Glamo/Resources/Commerce.json`. StoreKit supplies the localized prices. The app reads the receipt verification setting from `getV2.ios.sandBoxTest`.

## Service configuration

Debug and Release use `PRODUCT_BUNDLE_IDENTIFIER` from `Config/Glamo.xcconfig` for installation and signing. The 1.5.0 test build uses `im.seex.lobo`. The service package name stays `website.ecloudapp.drivefiles`. Restore the production bundle ID before running the App Store workflow.

Both Debug and Release use `https://rnzxsw.ecloud.website` for the main API and `https://upload.ecloud.website` for upload requests. File parts go directly to the signed storage URLs returned by the upload service. The website, privacy policy, and terms point to `https://www.ecloud.website`.

## AdMob mediation

Debug and Release share `GLAMO_ADS_TEST_MODE` in `Config/Glamo.xcconfig`. With `YES`, Google demo units show only Google ads. With `NO`, Ecloud uses its AdMob App ID and the Google units in `getV2.adList`. Keep one Google unit per format. Configure the partner mappings in AdMob for the bundle ID of the distributed app.

| Ad source | Adapter / SDK | AdMob mapping | Formats used by Ecloud |
| --- | --- | --- | --- |
| [Pangle](https://developers.google.com/admob/ios/mediation/pangle) | 8.5.0.6.0 / 8.5.0.6 | App ID and Ad Placement ID, separate US, KR and ROW bidding mappings | Interstitial, rewarded, app open except US bidding |
| [Liftoff Monetize (Vungle)](https://developers.google.com/admob/ios/mediation/liftoff-monetize) | 7.8.1.0 / 7.8.1 | Application ID and Placement Reference ID | Interstitial, rewarded, app open |
| [Unity Ads](https://developers.google.com/admob/ios/mediation/unity) | 4.22.0.0 / 4.22.0 | Game ID and Placement ID for bidding | Interstitial and rewarded |

- Include Pangle DSP, Liftoff and Unity Ads in the applicable AdMob privacy partner lists. The adapters consume UMP consent signals. Before AdMob starts, the app disables Pangle personalized ads, opts out of data sale for Vungle and requests opt-out and contextual ads for Unity. Review the privacy disclosures against the distributed SDKs and dashboard settings.
- To [test mediation](https://developers.google.com/admob/ios/test-ads#testing_with_mediation), register a test device and enable test mode on each partner **before** using Ecloud's own units. In Ad Inspector, test each source separately. Check that a completed rewarded ad grants storage once and that skipping it grants none.
- Ecloud waits for AdMob initialization before loading ads. Each format shares one request per account and ad unit. App open ads expire after four hours. Interstitial and rewarded ads expire after one hour. Reward preloading starts when an eligible reward action appears. The user must tap the action to play the ad.
- Keep the same lowercase IDs in `SKAdNetworkItems` and `AdNetworkIdentifiers` in `Glamo/Resources/Info.plist`. [Apple supports both ID suffixes in both frameworks](https://developer.apple.com/documentation/adattributionkit/adattributionkit-skadnetwork-interoperability). Refresh the lists from [Google](https://developers.google.com/admob/ios/privacy/strategies), [Pangle](https://www.pangleglobal.com/integration/ios14-readiness), [Liftoff](https://vungle-static-assets.s3.amazonaws.com/dashboard/admin/prod/skadnetworkids.xml) and [Unity](https://skan.mz.unity3d.com/v3/partner/skadnetworks.plist.json).
