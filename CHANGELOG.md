# Changelog

## 0.1.1 (2026-12-01)

- Initializing with a different app key or base URL than the last register (for example a build switched from the development key to the staging key) now registers the device at once. Before, the device registered with the new environment only when its state changed or after 24 hours, so that environment could not reach it until then. The SDK stores a SHA-256 of the key and URL, never the key. After this update every device registers once more on its next start.

## 0.1.0 (2026-11-29)

- First release: device registration, customer link, consent, logout.
- `ApptorPush` for the app; `ApptorPushExtension` for the notification service extension (image attachment, `received` receipt).
- Tap handling: records `opened` and gives the link to `ApptorOptions.urlHandler`. The SDK never opens a URL itself (no `UIApplication.shared.open`); with no handler, or one returning false, a tap only brings the app to the foreground. Provide `urlHandler` to route links.
- Distribution: Swift Package Manager (by git tag) and CocoaPods from the same git tag (`ApptorPush/Core`, `ApptorPush/Extension`; not on trunk). `Apptor.sdkVersion` is the version the SDK reports.
- Example app sources and integration guide in `Example/`.
- `Apptor.refreshPermission()`, and a permission re-check whenever the app becomes active.
- The push API address is built in: every `ApptorEnvironment` uses the public gateway `https://apptor-apim.azure-api.net/push/v1`, which picks the environment from the app key's prefix, so `baseURL` is no longer needed (it still overrides the gateway). `ApptorOptions.environment` is kept and has no effect.
- A `429` (the gateway's per app key and IP rate limit) or `503` with `Retry-After` keeps the request queued and sends nothing until the wait has passed (capped at an hour), however much is enqueued meanwhile; without the header the queue's backoff applies. Neither is ever dropped. The extension saves such a receipt for the app to send.
- `Apptor.installationId` (`String?`, thread-safe): this install's lower-case installation id, the one registers carry and test pushes are sent to; `nil` before `initialize`. Shown, with a copy button, in the Example app.
