# AI Quota Tray

A tiny tray / menu bar app that shows how much of your **5-hour** and **weekly** quota is left for
**Claude Code**, **OpenAI Codex** and **Google Antigravity (`agy`)**, all in one place.

<img src="docs/popup.png" width="360" alt="Popup showing remaining quota per tool">

- The tray icon shows your lowest remaining percentage, coloured green, amber or red.
- Click it for every limit, with a progress bar and a reset countdown.
- **Gentle on the APIs.** Quota is fetched at startup and then only when you open the popup, at most every 2 minutes.
  A `429` makes the app back off for at least 5 minutes while it keeps showing the last good numbers.
- **Read-only.** It uses the logins your tools already have, and sends each token only to the company that issued it.
- Tools you don't have installed are skipped.

Two editions, same behaviour (see [docs/providers.md](docs/providers.md)):

| | Platforms | You need |
|---|---|---|
| [`app/`](#app-windows--macos--linux): native tray app (Tauri 2 + Rust) | Windows, macOS, Linux* | Rust |
| [`powershell/`](#powershell-script-windows): single script | Windows | Nothing. PowerShell 5.1 ships with Windows |

\* Linux: not tested yet.

There are no prebuilt binaries on purpose. Read the code, build it, run it.

## App (Windows / macOS / Linux)

### Build

Install [Rust](https://rustup.rs). On Windows you also need the
[MSVC build tools](https://tauri.app/start/prerequisites/#windows). On Linux, install the
[webkit2gtk packages](https://tauri.app/start/prerequisites/#linux).

```sh
cd app/src-tauri
cargo build --release
```

Run the result:

- Windows: `app\src-tauri\target\release\ai-quota-tray.exe`
- macOS / Linux: `app/src-tauri/target/release/ai-quota-tray`

The app appears in the tray or menu bar only, with no window or Dock icon. Left-click it for the popup.
Right-click it for **Refresh now**, **Start at login** and **Quit**.

> Windows often hides new tray icons behind the `^` arrow. Drag it onto the taskbar to keep it visible.

#### Optional: installer or macOS `.app` bundle

You need [Node.js](https://nodejs.org) for this:

```sh
cd app
npm install
npm run build              # all bundle types for your OS
npm run build -- --bundles app   # macOS: just AI Quota Tray.app
```

#### macOS notes

- The first time it runs, macOS asks whether *AI Quota Tray* may read the **Claude Code-credentials** Keychain item.
  Choose **Always Allow**.
- An app you built yourself isn't signed. If macOS blocks it, right-click it, choose **Open**, then **Open** again.

## PowerShell script (Windows)

No build step. Double-click `powershell\Start-QuotaTray.vbs`, or run:

```powershell
powershell -ExecutionPolicy Bypass -STA -File powershell\QuotaTray.ps1
```

| Parameter | Default | Description |
|---|---|---|
| `-MinAgeSeconds` | `120` | Opening the popup refetches only if the data is older than this. |
| `-IntervalSeconds` | `0` (off) | Optional background refresh (min 300). Required for low-quota notifications. |
| `-IconSource` | `lowest` | Number on the icon: `lowest`, `claude`, `codex` or `agy`. |
| `-AlertAt` | `20,5` | Remaining-% thresholds that trigger a notification. |
| `-Once` | | Print the current quota as JSON and exit. Handy for scripts and status lines. |
| `-Install` / `-Uninstall` | | Add or remove the autostart shortcut. |

## Where the numbers come from

| Tool | Credentials | Source |
|---|---|---|
| Claude Code | `~/.claude/.credentials.json`, or the macOS Keychain | `api.anthropic.com/api/oauth/usage`, the endpoint behind `/usage` |
| Codex | `~/.codex/auth.json` | `chatgpt.com/backend-api/wham/usage` |
| Antigravity | — | `agy usage --json` |

Details and response formats are in [docs/providers.md](docs/providers.md).

**Caveat:** the Claude and Codex endpoints are not public, documented APIs and may change without notice.
If one breaks, the others keep working and the popup shows the error.

## Privacy

- Tokens are read, never written or refreshed.
- Each token is sent only to its own vendor: Anthropic or OpenAI.
- There is no telemetry, no analytics and no other network traffic.
- The popup's web view can't reach the network: its CSP only allows the app's own files.

## Contributing

Issues and PRs are welcome, especially new providers. Add them to `docs/providers.md` first.

## License

[MIT](LICENSE). Not affiliated with Anthropic, OpenAI or Google.

---

### Türkçe özet

Claude Code, Codex ve Antigravity (`agy`) için kalan 5 saatlik ve haftalık kotayı tepside ya da menü çubuğunda gösteren küçük bir uygulama.
Hazır dosya yok, kodu kendin derleyip çalıştırıyorsun: `cd app/src-tauri && cargo build --release`.
Windows'ta hiçbir şey kurmadan kullanmak istersen `powershell\Start-QuotaTray.vbs` dosyasına çift tıklaman yeterli.
Token'lar sadece okunur ve yalnızca onları veren firmaya gönderilir.
