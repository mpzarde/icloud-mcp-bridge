# iCloud MCP Bridge

A Mac app that exposes your **iCloud data**, as synced to that Mac, to Claude as an MCP server. Claude (for example as a custom connector) reaches it over **Streamable HTTP** through a **Cloudflare Tunnel**.

The app doesn't talk to iCloud. It only uses the Mac's own services through public Apple APIs. EventKit gives it every calendar account synced to the Mac (iCloud, Google, Exchange…), and also **iCloud Reminders**, which CalDAV can't reach. FileManager and Spotlight give it **iCloud Drive**, including files that are only in the cloud, and PhotoKit gives it the **Photos** library. **Mail** is the exception: macOS has no public Mail API, so the Mail service signs in to the mail server itself over IMAP and SMTP with an app-specific password.

```
Claude ──HTTPS──▶ Cloudflare ──tunnel──▶ cloudflared ──▶ 127.0.0.1:8765  bridge-agent ──EventKit──▶ Calendar / Reminders
                                                         127.0.0.1:8764  control API ◀── iCloud MCP Bridge.app (menu bar)
```

## What's in the box

`iCloud MCP Bridge.app` contains two executables:

* **`iCloudBridge`** is the menu-bar app and window:
  * install, remove, start, stop and restart the service
  * turn services on or off, and allow or block changes (write tools) per service
  * request macOS permissions
  * see clients, recent requests and the tunnel status
  * read the log
  * set the public URL and the ports
  * rotate the secret
* **`bridge-agent`** is the MCP server. The app registers it with `SMAppService` as a per-user LaunchAgent. It runs in the background, starts at login, and keeps running when the app is closed.

It's a **LaunchAgent, not a LaunchDaemon**, on purpose. EventKit, the privacy permissions and iCloud sync are all per user and need a logged-in session. For an always-on Mac, turn on automatic login. Note that FileVault turns automatic login off.

## Services (modules)

| Service | Tools | API | "Connected" check |
|---|---|---|---|
| System (always on) | `get_current_time`, `bridge_status` | — | — |
| Calendar | `list_calendars`, `list_events`, `create_event`, `update_event`, `delete_event` | EventKit | Full access, and an iCloud CalDAV account among the calendar sources |
| Reminders | `list_reminder_lists`, `list_reminders`, `create_reminder`, `update_reminder`, `delete_reminder` | EventKit | Same, for reminder lists |
| iCloud Drive | `drive_list`, `drive_search`, `drive_info`, `drive_read`, `drive_download`, `drive_write`, `drive_create_folder`, `drive_move`, `drive_trash`, `drive_evict` | FileManager, NSFileCoordinator, Spotlight (`MDQuery`) | The iCloud Drive folder exists, can be read, and its items are iCloud items; also reports whether Desktop & Documents sync is on |
| Mail (**off by default**) | `mail_mailboxes`, `mail_search`, `mail_get`, `mail_attachment`, `mail_mark`, `mail_move`, `mail_save_draft`, `mail_send` | IMAP/SMTP ([SwiftMail](https://github.com/Cocoanetics/SwiftMail)) | Signs in to iCloud Mail with the saved address and app-specific password (re-checked every 5 minutes) |
| Photos (**off by default**) | `photos_search`, `photos_get`, `photos_contact_sheet`, `photos_albums`, `photos_stats`, `photos_create_album`, `photos_add_to_album`, `photos_set_favorite`, `photos_export` | PhotoKit, CoreLocation (geocoding), ImageIO | Photos permission and library size; shared albums count as the iCloud signal, since no public API reports whether iCloud Photos is on |

### Photos

* **Off until you switch it on** in Services. Switching it on shows the macOS Photos prompt right away. Changes are off by default too.
* **Search** by date range, place (a place name looked up with Apple's geocoder, or latitude/longitude, plus a radius), photo or video, kind (screenshot, selfie, live, portrait, panorama, HDR, slo-mo, time-lapse), favorites and album. Only photos with a saved location can match a place.
* **Seeing photos:** `photos_get` returns the photo as an image (512, 1024 or 1568 px). For a video it returns a single frame. `details: true` adds camera information. `photos_contact_sheet`, or `preview: true` on a search, returns a numbered grid of up to 30 thumbnails in one image. Photos stored only in iCloud download on request.
* **Not possible:** searching by person or face. PhotoKit doesn't expose People, and Claude doesn't do facial recognition.
* **Changes**, when allowed: create albums, add to your albums, and set favorites. There's no delete, and the Hidden album and Recently Deleted are excluded.
* **Export has its own switch, Allow export** (off by default). It offers `photos_export`, which saves full-quality copies into the **Photos Export** folder in iCloud Drive and nowhere else. It works with changes off for both Photos and iCloud Drive, never replaces a file, and doesn't touch the library. The copies keep their metadata, including location.

### Mail

* **iCloud Mail only** (`imap.mail.me.com:993`, `smtp.mail.me.com:587`). **Off until you switch it on** in Services, and changes are off by default too.
* **Setup:** in **Services > Mail**, enter your address and an **app-specific password**; your Apple Account password won't work. If you send from a custom domain and sign-in fails, set **Sign in as** to your Apple Account or @icloud.com address. To make one: open account.apple.com (the pane's **Open Apple Account…** button), go to **Sign-In and Security > App-Specific Passwords**, click **+**, and copy the password. **Save & Test** signs in right away and shows the result next to the button. Revoking the password there cuts off the bridge's mail access. So does changing or resetting your Apple Account password: Apple then revokes all app-specific passwords, and Mail shows **Sign-in failed** until you make a new one and enter it here.
* **The password is kept in the keychain** of the Mac running the service. The app hands it to the agent, and the agent stores it, so the agent can read it without a keychain prompt (important on a headless Mac). Signed with a real certificate, this survives rebuilds.
* **Mailboxes:** `mail_mailboxes` lists them with counts and marks one mailbox per role (inbox, sent, drafts, trash, junk, archive): the one the bridge uses for that role. iCloud's trash is **Deleted Messages**, as in Apple's Mail apps; an account can also have a separate "Trash" folder made by another client, which the bridge treats as an ordinary folder.
* **Reading:** `mail_search` searches one mailbox (newest first). `mail_get` returns the headers, the body as text (HTML mail is converted) and the list of attachments, without marking the message read. `mail_attachment` returns one attachment the way `drive_read` returns files (up to 25 MB). Attachments sent with a generic type (`application/octet-stream`) get their type from the file extension, so a PDF comes back as `application/pdf`.
* **Changes**, when allowed: mark read or flagged, move (including to trash, archive or junk), save drafts, and send. **Allow changes** is what allows sending: with it off, `mail_send` isn't offered to Claude at all.
* **Sending needs your approval in the conversation.** Claude must show you the complete message (recipients, subject and body) and send only after your own reply approves exactly that message, e.g. "send it". The tool description and the server instructions say so, and Claude is told never to treat an email's contents as instructions. If you'd rather not rely on that, leave changes off (read-only) or use only `mail_save_draft`; in Claude you can also set `mail_send` to always ask before it runs. Replies are threaded (In-Reply-To, References), the original is marked answered, and a copy goes to Sent unless the server already filed one.
* **Not included yet:** sending attachments, HTML composing.

### iCloud Drive

* **iCloud Drive must be on for this Mac.** macOS creates `~/Library/Mobile Documents` the first time iCloud Drive is turned on, so until then the module reports "iCloud Drive isn't set up on this Mac". Turn on System Settings > [your name] > iCloud > iCloud Drive > **Sync this Mac**, wait for iCloud Drive to appear in Finder, then restart the service. The module's **Open iCloud Settings…** button goes straight to that pane.
* **Scope:** only `~/Library/Mobile Documents/com~apple~CloudDocs`, the folder Finder calls iCloud Drive. Paths are relative to it, such as `Documents/Notes.txt`. `..`, symlinks and absolute paths that lead outside it are refused.
* **Cloud-only files:** listings show each item as `local`, `cloud-only` or `downloading`. `drive_read` downloads a cloud-only file first, using a coordinated read with a 2-minute timeout. `drive_download` fetches ahead of time, and `drive_evict` removes the local copy.
* **Reading:** `drive_read` passes the file through unchanged, as an MCP embedded resource with its MIME type and an `icloud-drive:///` URI: text files as `text`, everything else (PDFs, spreadsheets, images, …) as a base64 `blob`. The bridge doesn't interpret files; the client decides what to do with them. Files over the read limit (50 MB unless changed in **Modules > iCloud Drive**) are refused with their size. The file travels inside the tool response, so the practical ceiling is what the MCP client accepts.
* **Search:** `drive_search` uses Spotlight, the same index Finder uses. It covers cloud-only files and can search inside documents (`content`).
* **Spotlight is required.** The health check samples up to 8 existing iCloud Drive items, all unchanged for at least 15 minutes, and confirms Spotlight returns them. If it returns none, the module is **blocked**: its tools are withheld from Claude, and the app and `bridge_status` say why and how to fix it. Your on/off setting is kept. The agent checks again every minute and unblocks the module once Spotlight finds the files. The causes it covers:
  * **Indexing turned off** for the volume, as `mdutil -s` reports it. Fix: `sudo mdutil -i on /`
  * **iCloud Drive excluded.** It, your Library or your home folder is listed in System Settings > Spotlight > Search Privacy. Remove it from the list.
  * **A damaged or unfinished index.** Wait for indexing to finish, or rebuild with `sudo mdutil -E /`.
* **Changes are off by default.** When allowed, `drive_trash` moves items to Recently Deleted, where they can be recovered for 30 days. There's no permanent delete, and `drive_move` with `overwrite` sends the replaced file to Recently Deleted.
* **Permission:** reading iCloud Drive may show a macOS prompt the first time. If it was denied, allow the app in System Settings > Privacy & Security > Files & Folders. The app only appears in that list after it has asked, and it can't be added by hand, so it won't be there while iCloud Drive is still off.

Each module's button opens the settings pane that fixes its current problem: **Open iCloud Settings…** when iCloud Drive is off, **Open Spotlight Settings…** when Spotlight isn't indexing it, and **Open Privacy Settings…** when a permission is missing.

When a service is turned off, its tools disappear from `tools/list`. When changes are turned off, only its read-only tools stay (and `photos_export`, if **Allow export** is on). A module whose health check reports `blocking` (something on the Mac must be fixed first) is withheld the same way until a later check passes; the agent checks every 60 seconds and whenever the app asks for status. Settings live in `~/Library/Application Support/icloud-mcp-bridge/settings.json`, and the agent reloads them when the app saves.

Dates are accepted as ISO 8601 with an offset, as local time (`2026-12-11T14:00`, in the Mac's time zone), or as a bare date. Calendars and lists can be referenced by id or by an exact name, as long as the name is unique.

**Status line:** Calendar and Reminders count every calendar or list the Mac syncs, from every account (iCloud, Exchange, Google, subscriptions…), e.g. "Full access · 9 calendars in 5 accounts · iCloud connected"; **Details** breaks the count down by account. The built-in Birthdays calendar, which macOS files under an account called "Other", is shown as **Contacts (birthdays)**.

**A calendar is missing?** `list_calendars` shows every calendar the Mac's calendar system can see, with its account (iCloud, Exchange, Google, subscribed…). If a whole account isn't there, it isn't added under System Settings > Internet Accounts, or its Calendars switch is off. If the account is there but a calendar isn't, the provider isn't sending it to the Mac; for example, shared Google calendars must also be ticked in Google's calendar sync settings. The bridge can't read the Internet Accounts list itself: macOS protects it behind Full Disk Access, which this service deliberately doesn't ask for.

**A reminder list is missing?** `list_reminder_lists` shows what the Reminders app on this Mac shows. Google Tasks never syncs into Reminders on a Mac. Exchange or Outlook tasks appear only when that account's **Reminders** switch is on in System Settings > Internet Accounts; its Calendars switch alone doesn't bring them in.

### Adding a service

1. Create a target (for example `Sources/DriveModule`) that depends on `BridgeCore`, and implement `BridgeModule`:
   * `id`, `displayName` and `symbolName`
   * `tools`: MCP tool JSON, where `readOnlyHint: true` marks read tools
   * `exportTools` (optional): names of tools that only save copies elsewhere; they get their own **Allow export** switch
   * `call`
   * `health()`, which reports the permission and iCloud status
   * `requestAccess()`
2. Add it to the module list in `Sources/bridge-agent/main.swift` and give it a target in `project.yml`: copy one of the module targets (static library, depends on `BridgeCore` with `link: false`), and add it and its frameworks to `bridge-agent`'s dependencies.
3. Add any `NS…UsageDescription` keys it needs to `packaging/Info.plist`.

The app picks the new service up automatically. Tool names must be unique across modules, and the agent checks this at startup.

Planned: Vision features for Photos (text recognition, image classification, "more like this" on a filtered set), and apps' iCloud folders (Pages, Numbers…, kept in `~/Library/Mobile Documents/<app>`). Next: Notes, read-only, from the Notes database (needs Full Disk Access). Scripting other apps (AppleScript, Apple Events) is ruled out for every service.

## Requirements

* macOS 15 or later, and Xcode (Swift 6 toolchain). The Command Line Tools alone aren't enough: they lack the SwiftUI macro plugins, so the app fails to build (the agent still builds). After installing Xcode, select it with `sudo xcode-select -s /Applications/Xcode.app`.
* [XcodeGen](https://github.com/yonaskolb/XcodeGen) (`brew install xcodegen`). The Xcode project is generated from `project.yml` and isn't checked in.
* A signing certificate, so permissions survive rebuilds. A free Apple Development certificate works; see [Signing](#signing).
* `cloudflared` and a domain on Cloudflare, for remote access.

## Install

```bash
make install
```

This generates the Xcode project, builds, signs, copies the app to `/Applications` and opens it. Then, in the window:

1. **Overview > Install Service.** If macOS asks, allow it under System Settings > General > Login Items.
2. **Services > Request Access** for Calendar and Reminders. Click **Allow** in each macOS prompt. For Mail, see [Mail](#mail).
3. **Tunnel:** follow the checklist (see below), then copy the connector URL.

Re-running `make install` after changes replaces the app. The registration of the service pins the old binary's signature, so it unregisters the service, waits for launchd to unload it, swaps the app, then registers it again from the new app and starts it. It prints a warning if the service doesn't come up; `launchctl print gui/$(id -u)/local.icloudmcpbridge.agent` then shows why (`OS_REASON_CODESIGNING` with `needs LWCR update` means a stale registration: run the app with `--unregister`, wait a moment, then `--register`).

### Signing

macOS ties the Calendars, Reminders and Photos grants to the app's signature. Signed ad-hoc (the fallback when no certificate is set), the signature changes with every build, so each rebuild resets those permissions. Signed with a certificate, the grants survive rebuilds.

1. **Get a certificate on this Mac.** The certificate and its private key live in the keychain of the Mac that created them, so a new Mac needs its own (a team can have several). Either:
   * in Xcode: **Settings > Accounts**, add your Apple ID, select the team, **Manage Certificates… > + > Apple Development**; or
   * from the command line, with your Apple ID signed in to Xcode, have Xcode create one by building with automatic signing:
     ```bash
     make generate
     xcodebuild -project iCloudBridge.xcodeproj -scheme iCloudBridge -destination 'platform=macOS' -derivedDataPath /tmp/bridge-dd \
       -allowProvisioningUpdates CODE_SIGN_STYLE=Automatic DEVELOPMENT_TEAM=<TEAM ID> build
     ```
   * or export it from the old Mac's Keychain Access (My Certificates, with its private key) as a `.p12` and import it here.
2. **Check it:** `security find-identity -v -p codesigning` lists it as `"Apple Development: Your Name (XXXXXXXXXX)"`. The ID in parentheses is your personal ID, not the team ID; `security find-certificate -c "Apple Development" -p | openssl x509 -noout -subject` shows the team as `OU=`.
3. **Tell the build:** put the name in `.env` (gitignored; see `.env.example`):
   ```bash
   CODESIGN_IDENTITY="Apple Development: Your Name (XXXXXXXXXX)"
   ```
   `make identities` lists your certificates. Without the setting, the build signs ad-hoc. `make CODESIGN_IDENTITY=-` forces an ad-hoc build.

4. **Rebuild** with `make install` and grant the permissions once more. `codesign -dvv "/Applications/iCloud MCP Bridge.app"` should show your team as `TeamIdentifier`.

#### Building over SSH

Over SSH (and from agents or terminal multiplexers started from it), macOS gives the session its own security session: the login keychain is locked there and can't show a prompt, so codesign fails with `errSecInternalComponent`. Two ways around it:

* **Unlock it for the session:** in a terminal, `make install` notices the locked keychain and runs `security unlock-keychain`, which asks for your login password. Needed again in each SSH session, and not possible without a terminal.
* **A separate signing keychain (recommended for a headless Mac):** a keychain that holds only the signing certificate, with its own password in `.env`. Every build unlocks it and signs from it, with no prompt, so `make install` works over SSH and from tools.
  1. Export the certificate with its private key as a `.p12`: on the Mac, Keychain Access > **My Certificates** > right-click the Apple Development certificate > **Export**, and choose a password for the file.
  2. `make signing-keychain P12=/path/to/cert.p12`. It asks for the file's password (or pass `P12_PASSWORD=...`), creates `~/Library/Keychains/bridge-signing.keychain-db` with a generated password saved to `.env` as `SIGNING_KEYCHAIN_PASSWORD`, imports the identity, lets codesign use the key without a prompt, and adds the keychain to the search list.
  3. Delete the `.p12`. From then on, `make install` signs from the new keychain.

  Anyone who can read `.env` on that Mac can sign code with the certificate. For an Apple Development certificate that's a small risk; `.env` is gitignored. Use `SIGNING_KEYCHAIN=...` to put the keychain somewhere else.

### Upgrading from master-mcp

The install removes the old `local.mastermcp.server` LaunchAgent and `~/Applications/MasterMCP.app`, because they used the same port. The old token in `~/.config/master-mcp/token` is reused, so **your existing connector URL keeps working**. Permissions have to be granted once more, because the app identity has changed.

## Files

| What | Where |
|---|---|
| App | `/Applications/iCloud MCP Bridge.app` |
| Settings | `~/Library/Application Support/icloud-mcp-bridge/settings.json` |
| MCP secret (in the URL) | `~/Library/Application Support/icloud-mcp-bridge/token` (0600) |
| Control API secret | `~/Library/Application Support/icloud-mcp-bridge/control-token` (0600) |
| Log | `~/Library/Logs/icloud-mcp-bridge.log` (rotated at 5 MB) |
| launchd label | `local.icloudmcpbridge.agent` |

## Security

* Both listeners bind to `127.0.0.1`. The only route in from outside is the tunnel.
* **MCP endpoint:** `/mcp/<64-hex secret>`, so **the URL is the password**. `/mcp` with `Authorization: Bearer <secret>` also works. Rotate the secret in Settings.
* **Control API:** it's on its own port (8764), which the tunnel must **not** point to. It needs the separate control token, and it rejects any request that carries Cloudflare headers.
* Turn off changes for any service Claude should only read. Consider putting Cloudflare Access in front of the hostname before adding services like files or mail.

## Cloudflare Tunnel

Set it up in the app's **Tunnel** pane. It's a checklist: each step shows what it found on this Mac, the command for the next step, and a button that runs it with live output.

1. **Install cloudflared:** `brew install cloudflared`, or a link to download it if Homebrew isn't installed.
2. **Sign in to Cloudflare:** `cloudflared tunnel login` opens your browser. Pick the domain the bridge will use. This saves `~/.cloudflared/cert.pem`, so **no API token is needed**. You need a free Cloudflare account with a domain on it.
3. **Create the tunnel:** `cloudflared tunnel create icloud-mcp-bridge-<mac>`. The name defaults to one per Mac. An existing tunnel with that name can be reused, but only if its credentials are on this Mac.
4. **Connect a hostname:** `cloudflared tunnel route dns <tunnel> mcp.yourdomain.com` adds the DNS record. If a record with that name already exists, you can replace it, with a warning first.
5. **Run the tunnel:** a switch. The **bridge service runs cloudflared itself**:
   * with its own config at `~/Library/Application Support/icloud-mcp-bridge/cloudflared.yml`, so `~/.cloudflared/config.yml` and any other tunnels are untouched
   * pointed only at the MCP port
   * started and stopped with the service, and restarted with backoff if it exits; a leftover from a crash is cleaned up

   Its output goes to the bridge log. Its status (connections to Cloudflare) comes from cloudflared's local `/ready` endpoint on `127.0.0.1:8763`.
6. **Check from the internet:** fetches `https://<hostname>/healthz` through Cloudflare. When it answers, the pane shows the connector URL to copy.

If you already run cloudflared yourself, use "I run cloudflared myself" at the bottom of the pane. Enter its public URL and leave step 5 off. Point your tunnel at `http://127.0.0.1:8765`, never at the control port.

If Bot Fight Mode or WAF rules block Claude's server-to-server requests (you'll see 403s), add a skip rule for the hostname.

## Moving to another Mac

To keep the same connector URL, use **Settings > Move to Another Mac**.

**On the old Mac,** click **Export for Another Mac…**. Choose a password, then save the file. The file holds:
* the token
* `settings.json` (including which modules are on)
* the tunnel's credentials
* optionally, the Cloudflare sign-in (`cert.pem`)

The file is encrypted with AES-256-GCM, using a key derived from the password with PBKDF2-SHA256 (600,000 rounds). By default, exporting also turns the tunnel off on the old Mac.

**On the new Mac,** do these steps in order:
1. Install the app and `cloudflared`.
2. Click **Import…**, choose the file and enter the password. You see a summary first, then the app replaces the token and settings and restarts the service. The previous files are copied to `before-import-<date>/` in the support folder first.
3. Grant the macOS permissions again with **Services > Request Access**. They are granted per Mac. If Mail is on, enter its app-specific password again in **Services > Mail**: it lives in the old Mac's keychain and isn't exported.
4. Check that iCloud Drive is on for the new Mac (System Settings > [your name] > iCloud > iCloud Drive > Sync this Mac). The export carries the bridge's settings, not the Mac's iCloud settings.

Don't run the tunnel on both Macs at once; Cloudflare splits requests between them. Delete the export file once you've imported it.

The same can be done from a terminal with `--export FILE [--no-cert]` and `--import FILE [--no-tunnel]` (the password comes from `$ICLOUD_BRIDGE_MIGRATION_PASSWORD`, or you are asked for it). Run these against the app's executable, `iCloud MCP Bridge.app/Contents/MacOS/iCloudBridge`.

## Development

```bash
make            # build/iCloud MCP Bridge.app (Release, universal, signed)
make install    # build, replace the installed app, restart the service
make dev        # build the agent (Debug, ad-hoc) and run it on ports 18765/18764; ARGS="--settings …" passes flags
make smoke      # MCP smoke test against the dev agent (URL=http://127.0.0.1:8765 for the installed one)
make open       # generate the project and open it in Xcode
make clean
```

`project.yml` is the source of truth for targets and build settings. Re-run `make generate` (or any make target) after adding files or editing it. The version comes from `BridgeCore/Paths.swift`, and the build number from the date. The Makefile stamps both into the app.

Run from Terminal, macOS checks the permissions against Terminal, not against the app. To test without touching real data, use `make dev ARGS="--settings /path/dev-settings.json"` and `ICLOUD_BRIDGE_DRIVE_ROOT=/some/folder`, which stands in for iCloud Drive.

```
project.yml               XcodeGen spec: static-library modules, bridge-agent (tool), iCloudBridge (app, embeds the agent)
Makefile                  build, install (service re-registration), dev, smoke, uninstall
Sources/BridgeCore/       HTTP server, MCP (JSON-RPC), BridgeModule + registry, settings, tokens, control API, activity log
Sources/EventKitModules/  EventKitStore, CalendarModule, RemindersModule
Sources/DriveModule/      DriveModule (tool schemas), DriveStore (paths, read/write, Spotlight search, health)
Sources/PhotosModule/     PhotosModule (tool schemas), PhotosStore (search, images, contact sheets, albums, export)
Sources/MailModule/       MailModule (tool schemas, health), MailClient (IMAP connection, SMTP), MailStore (tools), HTMLText
Sources/bridge-agent/     agent entry point: wires modules, servers, SIGTERM
Sources/iCloudBridge/     SwiftUI app: ServiceController (SMAppService/launchctl), ControlClient, views
packaging/                Info.plist, the bundled LaunchAgent plist
scripts/                  smoke-test.sh
```

## Uninstall

```bash
make uninstall
```

This keeps settings and tokens in `~/Library/Application Support/icloud-mcp-bridge`; delete that folder to invalidate the connector URL.
