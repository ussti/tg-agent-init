---
name: groq-voice
description: Transcribe an audio file (voice message, recording) to text via Groq Whisper. Use when the user sends audio or asks to transcribe a voice note / audio file. Not for a YouTube link — use youtube-transcript. Requires GROQ_API_KEY.
---

# Groq Voice — audio transcription

Transcribes audio to text using Groq's hosted Whisper. Fast and cheap.

## Setup (one-time)

The owner adds a free key (https://console.groq.com/keys) in the server terminal:

```bash
agent-keys add groq
```

Without the key the skill is inert: the script says so and exits 1. Tell the owner that
exact command; never ask for the key in chat.

## Usage

```bash
bash scripts/transcribe.sh /path/to/voice.oga            # default model, Russian
bash scripts/transcribe.sh /path/to/audio.mp3 whisper-large-v3
GROQ_VOICE_LANG=en bash scripts/transcribe.sh talk.m4a    # other language
GROQ_VOICE_LANG=auto bash scripts/transcribe.sh talk.m4a  # let Whisper detect it
```

- Language defaults to `ru`: auto-detection often misfires on short voice notes and
  returns a wrong-language guess. Set `GROQ_VOICE_LANG` when the speaker uses another language.
- Telegram voice notes come as `.oga`. Groq rejects that extension, so the script uploads
  the same bytes under an `.ogg` name; nothing to convert by hand.
- Other formats Whisper accepts: m4a, mp3, mp4, wav, ogg, opus, webm, flac.
- Output is plain text on stdout. On an API error it prints «Groq request failed» and exits 1:
  quote that to the owner instead of guessing.
