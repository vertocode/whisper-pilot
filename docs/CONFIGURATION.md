# Configuration

Every setting Whisper Pilot exposes, where it lives, and what it controls.

## Where settings persist

| Storage | What goes here |
| --- | --- |
| `UserDefaults` (`~/Library/Preferences/com.whisperpilot.app.plist`) | All non-secret preferences below |
| macOS **Keychain** (`com.whisperpilot.app`) | Gemini API key — never written to disk in plaintext |
| `~/Library/Application Support/com.whisperpilot.app/sessions/` | Per-session transcripts and chat history (see [SESSIONS.md](SESSIONS.md)) |

## Settings reference

Every setting below is reachable from the overlay's `…` menu → **Settings**.

### AI Provider tab

| Setting | Default | Notes |
| --- | --- | --- |
| **Gemini API key** | — | Stored in Keychain. Get one at [aistudio.google.com](https://aistudio.google.com/app/apikey). The app works without one for transcription-only mode. |
| **Model** | `gemini-2.0-flash` | `flash` is the right call for first-token latency. `flash-lite` is cheaper. `2.5-pro` is slower but more capable. |

### General tab

| Setting | Default | Notes |
| --- | --- | --- |
| **Response style** | `concise` | One of `concise` / `detailed` / `strategic` / `follow-up`. Tunes the system prompt. |
| **Locale** | system locale | Match the language being spoken. English locales use the high-accuracy Parakeet engine (one-time ~600 MB model download, cached in `~/Library/Application Support/FluidAudio/`); other locales use Apple's locale-bound speech engines. The overlay's **PT \| EN** selector sets this same value (see below). |
| **Auto-send to AI** | `Off` | `Off` / `30 s` / `1 min` / `2 min` / `5 min`. When on, the assistant proactively summarizes recent transcript on every tick. Skipped if no new transcripts since the last send. |

Transcript line-breaking is no longer configurable: lines split automatically at natural utterance boundaries (a ~1.5 s pause), the same cadence Meet/Teams captions use.

### Devices tab

| Setting | Default | Notes |
| --- | --- | --- |
| **Microphone input device** | System default | Picks the Core Audio device used when *Capture microphone* is on. Takes effect on the next ▶ Play. |
| **Active output (display only)** | — | What macOS will mix system audio from. Change it in *System Settings → Sound → Output* — Whisper Pilot can't set this for you, but it tells you what you've selected. Some Bluetooth codecs and virtual aggregate devices bypass the mixdown; use the Audio Test diagnostic to verify. |

### Capture tab

| Setting | Default | Notes |
| --- | --- | --- |
| **Capture microphone** | Off | When on, your own voice goes into the transcript as a separate channel attributed to "ME". When off, only system audio (attributed to "OTHER") is transcribed. |

### Overlay tab

| Setting | Default | Notes |
| --- | --- | --- |
| **Always on top** | On | Sets window level `.floating`. Keeps the overlay above your meeting window without alt-tabbing. |
| **Click-through** | Off | Ignores mouse events on the overlay so clicks pass through to whatever's behind it. Useful when you only want the overlay to be readable, not interactive. |
| **Show CPU usage in overlay** (Appearance) | Off | Appends ` · CPU 37%` to the header's counters line while listening: the whole Mac's CPU usage across all cores (like Activity Monitor's total), not just Whisper Pilot. Sampled about every 2 s from Mach `host_statistics`, only while listening with this on and the full header shown (hidden in compact chrome). When off, nothing is sampled. |

### Meeting language selector (overlay header)

The **PT \| EN** control next to ▶ picks the language spoken in the meeting. It writes the same *Locale* setting as Settings → General, keeping the region you already use (pt-PT stays pt-PT, en-GB stays en-GB; otherwise pt-BR / en-US). If *Locale* is another language, neither half is lit and either can be picked.

- **Not listening:** only the setting changes; the next ▶ starts in that language.
- **Listening:** the switch happens live. Audio capture keeps running and the transcript, chat, session and mute states are untouched. Audio arriving during the swap is held (up to 30 s per channel) and replayed into the new engine, the old engine's model is released before the new one loads (never two at once), and live translation restarts with the new source language. A note confirms the switch. While listening, the highlighted half shows the language actually being transcribed.
- **First switch to English:** if the English model isn't downloaded yet, it is downloaded first (progress notes in the overlay) while transcription continues in the current language; the switch happens once it is cached. If the download fails, the switch is cancelled and the setting reverted.
- **First switch to Portuguese:** if Apple's on-device Portuguese model isn't installed yet, it is downloaded first while transcription continues in the current language.
- **Very rare:** if the old engine can't free its model within a few seconds (extreme CPU load), the new one is not loaded on top of it; transcription stops with a note, and ▶ resumes in the picked language once that model is gone (▶ waits for it; if it still hasn't gone, a note asks you to try again in a few seconds). The same wait applies to any ▶ right after ⏹.
- Apple's speech model is kept in memory only while transcribing, so it is freed on ⏹ or on a switch to English (it reloads on the next ▶, about a second or two).
- Portuguese uses Apple's speech engines, which need the Speech Recognition permission. Without it the switch is refused with a note and transcription continues in the previous language. If the new engine fails to start, the previous language's engine is restored and the setting reverted.

## Resetting everything

```sh
defaults delete com.whisperpilot.app                                 # preferences
security delete-generic-password -a "gemini" -s "com.whisperpilot.app"  # Keychain key
rm -rf ~/Library/Application\ Support/com.whisperpilot.app/sessions   # session data
```

`brew uninstall --cask --zap whisper-pilot` does the first two automatically but leaves session data alone — that's deliberate, since sessions are user data and you probably don't want them wiped silently on an uninstall.
