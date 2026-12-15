# Providers

This document defines how every edition (the Tauri app and the PowerShell script) reads quota.
Keep the editions in line with it. When you add or change a provider, update this file first.

None of these endpoints are public, documented APIs. Treat every field as optional.

## Common rules

- **Read-only.** Credentials are read from the files (or macOS Keychain) the official tools maintain.
  They are never refreshed or written back. If a token has expired, tell the user to open the tool once.
- **Send tokens only to their issuer:** Anthropic tokens go to `api.anthropic.com`, OpenAI tokens to `chatgpt.com`.
- **On demand.** Fetch once at startup, then only when the popup opens and the data is older than 2 minutes,
  or when the user asks. Background polling is optional, and if enabled the interval is at least 5 minutes.
- **On HTTP 429**, don't ask that provider again until `Retry-After` has passed: at least 300 s, 600 s if no header.
  Keep showing the last good data with a note.
- **On 401/403**, show "Login expired - open <tool> once to refresh it".
- **Not installed** (no credentials file, no binary): hide the provider.
- Each limit is shown as `{ group?, label, remaining % (0-100), resetsAt? }`.

## Claude Code

| | |
|---|---|
| Credentials | `$CLAUDE_CONFIG_DIR/.credentials.json`, default `~/.claude/.credentials.json`. On macOS: Keychain item with service `Claude Code-credentials` (`security find-generic-password -s "Claude Code-credentials" -w`) |
| Token | `.claudeAiOauth.accessToken` (also `expiresAt` in ms, `subscriptionType`) |
| Request | `GET https://api.anthropic.com/api/oauth/usage` with `Authorization: Bearer <token>` and `anthropic-beta: oauth-2025-04-20` |

Response (trimmed):

```json
{
  "five_hour": { "utilization": 11.0, "utilization_precise": 11.0, "resets_at": "2026-12-15T18:59:59.69+00:00" },
  "seven_day": { "utilization": 51.0, "utilization_precise": 50.7, "resets_at": "2026-12-20T03:59:59.69+00:00" },
  "seven_day_opus": null,
  "seven_day_sonnet": null
}
```

`utilization` is the **used** percentage, so remaining = `100 - (utilization_precise ?? utilization)`.

| Key | Label |
|---|---|
| `five_hour` | `5-hour` |
| `seven_day` | `Weekly` |
| `seven_day_opus` | `Weekly (Opus)` |
| `seven_day_sonnet` | `Weekly (Sonnet)` |

Keys that are `null` are skipped. This endpoint rate-limits aggressively, so respect the rules above.

## Codex

| | |
|---|---|
| Credentials | `$CODEX_HOME/auth.json`, default `~/.codex/auth.json` |
| Token | `.tokens.access_token` and `.tokens.account_id`. API-key mode has no plan quota. |
| Request | `GET https://chatgpt.com/backend-api/wham/usage` with `Authorization: Bearer <token>`, `ChatGPT-Account-Id: <account_id>` and `User-Agent: codex-cli` |

Response (trimmed):

```json
{
  "plan_type": "free",
  "rate_limit": {
    "primary_window":   { "used_percent": 23, "limit_window_seconds": 2592000, "reset_after_seconds": 2400061, "reset_at": 1799747773 },
    "secondary_window": null
  },
  "additional_rate_limits": null
}
```

- Remaining = `100 - used_percent`.
- Label comes from `limit_window_seconds`: 18000 → `5-hour`, 604800 → `Weekly`, whole days → `N-day`, otherwise `N-hour`.
- `reset_at` is in unix seconds. Use `reset_after_seconds` as a fallback.
- `additional_rate_limits[]` entries are `{ limit_name, rate_limit: { primary_window, secondary_window } }`, with `limit_name` as the group.

## Antigravity (`agy`)

| | |
|---|---|
| Binary | `agy` on `PATH`, else `%LOCALAPPDATA%\agy\bin\agy.exe` (Windows) or `~/.local/bin`, `/opt/homebrew/bin`, `/usr/local/bin`, then the login shell's `command -v agy` (macOS) |
| Request | Run `agy usage --json` with no console window and a 45 s timeout |

Response (trimmed):

```json
{
  "status": "SUCCESS",
  "command": { "data": { "groups": [
    { "name": "Gemini Models", "buckets": [
      { "window": "weekly", "remaining_fraction": 0.997, "reset_time": "2026-12-22T14:38:38Z" },
      { "window": "5h",     "remaining_fraction": 0.988, "reset_time": "2026-12-15T20:06:44Z" }
    ]},
    { "name": "Claude and GPT models", "buckets": [
      { "window": "weekly", "remaining_fraction": 1 },
      { "window": "5h",     "remaining_fraction": 1 }
    ]}
  ]}}
}
```

- Remaining = `remaining_fraction * 100`.
- Group = `name` without a trailing ` models`.
- Show the `5h` bucket before `weekly`.
- A missing `reset_time` with 100% remaining means "not used yet".
