# Quick Look Preview for Google Drive for Desktop

Press <kbd>Space</kbd> on a Google file in Finder to see its contents. Works with private files.

Fork of [lukeredmore/google-drive-ql-preview](https://github.com/lukeredmore/google-drive-ql-preview). The original loaded the public `/preview` web page, so it only worked for files shared by link. This fork signs in to your Google account (read-only) and shows each file as a native PDF.

| File | Preview |
| --- | --- |
| `.gdoc` Docs | PDF |
| `.gsheet` Sheets | PDF (all sheets) |
| `.gslides` Slides | PDF (one slide per page) |
| `.gdraw` Drawings | PDF |
| `.gform` Forms | Link to open in browser (Google can't export Forms) |

Each export is cached in `~/Library/Application Support/GDriveQL/cache`. The next preview of the same file shows immediately if the file has not changed. When you are offline, you see the last cached copy.

## Build and install

Needs only the Xcode Command Line Tools (`xcode-select --install`).

```sh
./build.sh install
```

This builds `GDrive Preview.app`, copies it to `/Applications`, registers the Quick Look extension and a launchd agent, and opens the app.

macOS gives Quick Look extensions no network access. So the extension only shows saved PDFs and drops a request file. launchd starts the agent (`GDriveQL --serve`) when a request appears; the agent exports the PDF and quits after 60 seconds without requests. Nothing stays running.

If previews do not show, open **System Settings → General → Login Items & Extensions → Quick Look** and turn on **GDrive Preview**.

## One-time setup: Google OAuth client

The app uses your own OAuth client, so no third party sees your files.

1. Go to <https://console.cloud.google.com/projectcreate> and create a project (any name).
2. Enable the **Google Drive API**: <https://console.cloud.google.com/apis/library/drive.googleapis.com>.
3. Open **Google Auth Platform → Branding** (<https://console.cloud.google.com/auth/branding>) and fill in the app name and your email. Audience: **External**.
4. Open **Audience** and click **Publish app** (status: *In production*). In *Testing* status, Google signs you out every 7 days.
5. Open **Clients → Create client**. Application type: **Desktop app**. Click **Download JSON**.
6. In the GDrive Preview app, click **Choose JSON…** and select the downloaded file. Or paste the client ID and secret. For an existing client, open it and use **Add secret** to get a new secret (Google shows old secrets only once).
7. Click **Sign in…**. Your browser opens. Google shows "Google hasn't verified this app": click **Advanced → Go to (app name)**, then allow read-only Drive access.

The app does not need to stay open. The extension refreshes the token itself.

## Files

- `~/Library/Application Support/GDriveQL/client.json`: your OAuth client
- `~/Library/Application Support/GDriveQL/token.json`: refresh token (mode 600)
- `~/Library/Application Support/GDriveQL/cache/`: exported PDFs
- `~/Library/Application Support/GDriveQL/agent.log`: agent errors
- `~/Library/LaunchAgents/com.toto1384.gdrive-ql.agent.plist`: starts the agent

**Sign out** in the app deletes the token and the cache.

## Layout

- `Shared/GDrive.swift`: token storage, token refresh, Drive API calls
- `Shared/Cache.swift`: PDF cache and requests between extension and agent
- `Extension/PreviewViewController.swift`: Quick Look extension (shows cached PDFs)
- `App/Agent.swift`: agent that exports PDFs
- `App/GDriveQLApp.swift`: host app with sign-in (browser + loopback redirect, PKCE)
- `build.sh`: builds and signs (ad hoc) a universal app with `swiftc`
