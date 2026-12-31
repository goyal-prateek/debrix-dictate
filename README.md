<img src="docs/app-icon.png" width="96" height="96" alt="Debrix Dictate icon showing five dots from gray to ivory">

# Debrix Dictate

Hold a key, speak, and paste into the app you’re using. Debrix Dictate, formerly Local Dictation, is a macOS menu bar app for Apple silicon. TinyASR transcribes on your Mac, and optional Qwen cleanup runs on your Mac after you stop recording.

- Hold **Globe / Fn** or a custom shortcut to dictate.
- Use bundled English, Russian, and Ukrainian models, or download additional language packs and use automatic language detection.
- Use optional English cleanup for fillers and spoken corrections.

The [latest release](../../releases/latest) contains source code. [Build a local copy](#build) to try the app.

## Upgrade from Local Dictation

Quit Local Dictation and replace it with Debrix Dictate. The app keeps its bundle identifier, preferences, downloaded language packs, and Qwen model path. Follow **Finish Setup…** if macOS asks for access on your Mac.

## Dictate

1. Open **Debrix Dictate**. Look for the microphone in the menu bar.
2. If the microphone menu shows **Finish Setup…**, open it and grant the listed permissions in System Settings. **Input Monitoring** lets the app detect the hold shortcut. **System & App Protection Override** (called **Accessibility** on macOS 26 and earlier) allows the app to handle the Globe key and paste into the active app. Relaunch the app if macOS asks.
3. Focus a text field and hold **Globe / Fn**. Allow microphone access on first use. A light sweeps across the dots while the microphone starts. Speak when the sweep stops and the dots turn steady. The bars respond to your voice while you record.
4. Release the key to stop. The app runs TinyASR in the selected language, applies any enabled English cleanup, and requests a paste if the original field still has focus. Otherwise, choose **Copy Result** in the menu and paste manually. Choose **Cancel Dictation** in the menu to discard a take.

Under **Settings → Shortcuts**, click the current hold shortcut to record one modifier or function key, or a two-key chord with a modifier. When using a modifier with a regular key, press the modifier first. If macOS also responds to Globe, set the Globe/Fn key action to **Do Nothing** under **System Settings → Keyboard**.

The **Control–Shift–Space** toggle and menu controls are also available. A recording stops at 60 seconds. The app keeps a result until the next recording or quit. Paste and Copy Result place text on this Mac’s clipboard, replacing the previous item. The destination app controls what happens to pasted text. Models run from local files. Recordings and transcripts stay in memory.

## Dictation languages

Open **Language** from the microphone menu, search for a language, and click **Use**. English, Russian, and Ukrainian come bundled. For another language, click **Download**, then **Use**. Languages in the same pack share one download. Debrix Dictate verifies each download and saves it under `~/Library/Application Support/Local Dictation/Language Packs`. The internet connection is only used to download the selected model. [TinyASR model packs](https://huggingface.co/TelegramMessenger/TinyASR/tree/0b8ad96c026b90e3d47e20fa2b3d7b0c87a68239/models)

Choose **Indian Languages** to find Assamese, Bengali, Gujarati, Hindi, Kannada, Malayalam, Marathi, Odia, Punjabi, Tamil, Telugu, and Urdu.

Choose **Auto Detect** to select a model per take with the bundled TinyLID model. Download the languages you plan to use first. If the detected pack is missing or the result is unclear, the menu shows what happened. When Auto Detect hears Hindi, it uses **Hindi / Hinglish**, which writes Hindi in Devanagari and can keep spoken English words in Latin script. Choose **Hindi (Devanagari only)** manually for Devanagari output throughout. Choose **Hindi / Hinglish** manually for Hindi-heavy mixed speech if Auto Detect is uncertain.

## Optional Qwen modes for English

Save the official Qwen2.5 1.5B Instruct Q4_K_M GGUF locally. Under **Settings → Local Text Cleanup**, click **Choose…**, pick the file, then select a mode. Wait for **Loading Qwen…** to clear. [Qwen model files](https://huggingface.co/Qwen/Qwen2.5-1.5B-Instruct-GGUF/tree/91cad51170dc346986eccefdc2dd33a9da36ead9)

- **Off** pastes the TinyASR transcript.
- **Cleanup** removes fillers and adjusts punctuation and capitalization.
- **Smart Dictation** applies one clear spoken edit per take. Try “Send it to Maya, no, make that Luis” or “Meet Tuesday. Scratch that. Meet Thursday.” If “scratch that” withdraws the entire take, the app pastes nothing. Ambiguous edits keep the original wording.

Both Qwen modes run locally after you stop and apply to English takes, including when Auto Detect selects English. If the model is unavailable, exceeds its time budget, or returns unusable text, the app uses the original TinyASR transcript.

## Build

Use an Apple silicon Mac with macOS 14 or later, Xcode 27 or later for building, Rust with the `aarch64-apple-darwin` target, and an Apple Development signing identity. Open `LocalDictation.xcodeproj`, set your development team in **Signing & Capabilities**, and run the **Debrix Dictate** scheme.

The repository includes the default TinyASR models and the macOS llama.cpp framework. Cargo builds the vendored TinyASR runtime in offline mode. Xcode signs the embedded framework with the same identity as the app.

```sh
git clone https://github.com/goyal-prateek/debrix-dictate.git
cd debrix-dictate
rustup target add aarch64-apple-darwin
xcodebuild -project LocalDictation.xcodeproj -scheme 'Debrix Dictate' \
  -configuration Release -derivedDataPath .build/xcode \
  DEVELOPMENT_TEAM=YOUR_TEAM_ID build
```

The app is in `.build/xcode/Build/Products/Release/`.

## Test

```sh
./Scripts/test.sh
./Scripts/test-qwen.sh /path/to/qwen2.5-1.5b-instruct-q4_k_m.gguf
```

Both test programs run with networking denied. The first checks shortcut handling, paste spacing, TinyASR model loading and silence, recording state, and transcript delivery. The second exercises the optional Qwen model and requires the local GGUF.

The full speech regression suite accepts a local fixture directory through `DICTATION_SPEECH_FIXTURES`. See [speech fixtures](Tests/README.md) for the expected files and format.

## Swap a plugin

`Sources/Contracts.swift` defines the stage interfaces. `DictationAppDelegate` in `Sources/LocalDictationApp.swift` selects the trigger, capture, transcriber, rewriter, output, and feedback implementations. The session coordinator works through those interfaces. Replace one implementation in the app wiring to try another engine or behavior. `QwenRewriter` implements the optional `TranscriptRewriter` stage.

`Resources/Model-Notices.txt` records the upstream revisions, licenses, and model file checksums.

## Contribute

Open an issue with your macOS version, Debrix Dictate version, and steps to reproduce. Pull requests are welcome. Run the relevant checks above before submitting a change.

## License

Debrix Dictate’s app code is licensed under [Apache License 2.0](LICENSE). The pinned TinyASR runtime, Telegram TinyASR and TinyLID models, and optional Qwen2.5 1.5B Instruct GGUF use Apache 2.0. Silero VAD and llama.cpp use MIT. See [third-party notices](NOTICE) and [upstream versions and model checksums](Resources/Model-Notices.txt).
