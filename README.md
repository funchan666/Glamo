# Ecloud

Ecloud is a local video library for iPhone. Import videos from Files or Photos, organize them in folders, and browse by name or date in grid or list view. Files supports selecting multiple videos.

Open a file to play it. The player shares its queue and position with the in-app mini player. Activity shows local import and export results.

Home opens directly to search, with recent searches and support for file names, shared URLs, and short codes. Shared URLs and codes open a result list through the guest session, with playback available from a selected video.

Open `Glamo.xcodeproj` and select the shared `Glamo` scheme. The minimum deployment target is iOS 17. The Duo layout paths use the iOS 27.1 SDK. The app supports portrait and landscape.

## Storage and purchases

- Imported videos are copied into the app's local library. Existing files are read from the same index. Folders, file names, and viewing positions live in that index.
- Ecloud Plus removes ads. The first release design also includes up to 10 TB of cloud storage and previews of unsaved shared photos and videos. Cloud space uses the guest’s saved file sizes. Free accounts have 5 GB and can claim 2 GB of temporary space once per day after finishing a rewarded ad. The daily reset is 04:00 UTC. Saving shared files is available in this version. Uploading local files to the cloud is deferred. Open Plus to see available plans and restore purchases.
- The app uses the production API. StoreKit supplies product metadata and local prices for the existing product IDs. The purchase distribution channel and server receipt configuration determine sandbox behavior.

## Service configuration

Both Debug and Release use `https://rnzxsw.ecloud.website`. The website, privacy policy, and terms point to `https://www.ecloud.website`. The app uses Ecloud's AdMob App ID and takes the app-open, interstitial, and rewarded units from the production `getV2` response.

## Verification

Source, project settings, asset references and localization tables were reviewed. Builds, import and playback on iPhone, rotation and folding behavior, and Apple Sandbox transactions remain to be verified.
