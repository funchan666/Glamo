# Ecloud

Ecloud combines a guest cloud drive and a local video library for iPhone. Import videos from Files or Photos, organize them in folders, and browse by name or date in grid or list view. Files supports selecting multiple videos.

Open a file to play it. The player shares its queue and position with the in-app mini player. Activity shows local import and export results.

Home shows recent saves and playback history. Focus the search field for recent searches. Submitting a file name, shared URL or short code sends the original query to search-check. Incoming links open a share list. Free users can select and save files, then open them from Files. Plus includes direct previews of shared photos, audio, videos and supported documents.

Version 1.4.0 adds file uploads and share creation from the cloud drive. See the [1.4.0 integration checklist](docs/Ecloud-1.4.0-对接与验收.md) for the client API mapping and outstanding release checks.

Open `Glamo.xcodeproj` and select the shared `Glamo` scheme. The minimum deployment target is iOS 17. The Duo layout paths use the iOS 27.1 SDK. The app supports portrait and landscape.

## Storage and purchases

- Imported videos are copied into the app's local library. Existing files are read from the same index. Folders, file names, and viewing positions live in that index.
- Ecloud Plus removes ads. Plus also offers up to 10 TB of cloud storage and faster transfers. Cloud space uses the guest’s saved file sizes. Free accounts have 5 GB and can claim 2 GB of temporary space once per day after finishing a rewarded ad. The daily reset is 04:00 UTC. Local imports stay on the device. Uploading to the cloud requires a separate selection and confirmation. Open Plus to see available plans and restore purchases.
- The app uses the production API. StoreKit supplies product metadata and local prices for the existing product IDs. The purchase distribution channel and server receipt configuration determine sandbox behavior.

## Service configuration

Both Debug and Release use `https://rnzxsw.ecloud.website` for the main API and `https://upload.ecloud.website` for upload requests. File parts go directly to the signed storage URLs returned by the upload service. The website, privacy policy, and terms point to `https://www.ecloud.website`. The app uses Ecloud's AdMob App ID and takes the app-open, interstitial, and rewarded units from the production `getV2` response.

## Verification

Source, project settings, asset references and localization tables were reviewed. Builds, import and playback on iPhone, rotation and folding behavior, and Apple Sandbox transactions remain to be verified.
