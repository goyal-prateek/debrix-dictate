<img src="docs/app-icon.png" width="96" height="96" alt="Debrix Dictate icon showing five dots from gray to ivory">

# Debrix Dictate

Hold a key, speak, and paste into the app you’re using. Debrix Dictate, formerly Local Dictation, is a macOS menu bar app for Apple silicon. TinyASR transcribes on your Mac.

- Hold **Globe / Fn** or a custom shortcut to dictate.
- Use bundled English, Russian, and Ukrainian models, or download additional language packs and use automatic language detection.

## Install with Homebrew

On an Apple silicon Mac, install Xcode 27 or later and finish its first-launch setup. Homebrew builds and signs the app locally.

```sh
brew tap goyal-prateek/tap
brew trust --formula goyal-prateek/tap/debrix-dictate
brew install goyal-prateek/tap/debrix-dictate
debrix-dictate
```

The launcher opens the app from your Applications folder. It uses an existing Debrix Dictate installation in `/Applications` if present, or installs it in `~/Applications`.

In **Settings → General**, turn on **Open at Login** to launch when you sign in. **Check for Updates Automatically** checks the latest GitHub release while the app is running. Choose **Install Update…** to build the update through Homebrew and relaunch. Update checks access the network. Recording and transcription run locally.

To update from a terminal, run `brew update` and `brew upgrade goyal-prateek/tap/debrix-dictate`, then quit and run `debrix-dictate` again. macOS may ask you to approve shortcut or paste permissions after an update.

## Upgrade from Local Dictation

Quit Local Dictation and replace it with Debrix Dictate. The app keeps its bundle identifier, preferences, and downloaded language packs. Follow **Finish Setup…** if macOS asks for access on your Mac.

## Dictate

1. Open **Debrix Dictate**. Look for the microphone in the menu bar.
2. If the microphone menu shows **Finish Setup…**, open it and grant the listed permissions in System Settings. **Input Monitoring** lets the app detect the hold shortcut. **System & App Protection Override** (called **Accessibility** on macOS 26 and earlier) allows the app to handle the Globe key and paste into the active app. Relaunch the app if macOS asks.
3. Focus a text field and hold **Globe / Fn**. Allow microphone access on first use. A light sweeps across the dots while the microphone starts. Speak when the sweep stops and the dots turn steady. The bars respond to your voice while you record.
4. Release the key to stop. Debrix Dictate pastes into the active text field when transcription finishes. If there is no text field, it copies the transcript and pastes once into the next editable field you click within 30 seconds. You can also paste from the clipboard yourself. Choose **Cancel Dictation** to discard a take.

Under **Settings → Shortcuts**, click the current hold shortcut to record one modifier or function key, or a two-key chord with a modifier. When using a modifier with a regular key, press the modifier first. If macOS also responds to Globe, set the Globe/Fn key action to **Do Nothing** under **System Settings → Keyboard**.

The **Control–Shift–Space** toggle and menu controls are also available. A recording stops at 60 seconds. The app keeps a result until the next recording or quit. Paste and Copy Result place text on this Mac’s clipboard, replacing the previous item. The destination app controls what happens to pasted text. Models run from local files. Recordings and transcripts stay in memory.

## Dictation languages

Open **Language** from the microphone menu, search for a language, and click **Use**. English, Russian, and Ukrainian come bundled. For another language, click **Download**, then **Use**. Languages in the same pack share one download. Debrix Dictate verifies each download and saves it under `~/Library/Application Support/Local Dictation/Language Packs`. The internet connection is only used to download the selected model. [TinyASR model packs](https://huggingface.co/TelegramMessenger/TinyASR/tree/0b8ad96c026b90e3d47e20fa2b3d7b0c87a68239/models)

Choose **Indian Languages** to find Assamese, Bengali, Gujarati, Hindi, Kannada, Malayalam, Marathi, Odia, Punjabi, Tamil, Telugu, and Urdu.

Choose **Auto Detect** to select a model per take with the bundled TinyLID model. Download the languages you plan to use first. If the detected pack is missing or the result is unclear, the menu shows what happened. When Auto Detect hears Hindi, it uses **Hindi / Hinglish**, which writes Hindi in Devanagari and can keep spoken English words in Latin script. Choose **Hindi (Devanagari only)** manually for Devanagari output throughout. Choose **Hindi / Hinglish** manually for Hindi-heavy mixed speech if Auto Detect is uncertain.

## Build

Use an Apple silicon Mac with macOS 14 or later, Xcode 27 or later for building, Rust with the `aarch64-apple-darwin` target, and an Apple Development signing identity. Open `LocalDictation.xcodeproj`, set your development team in **Signing & Capabilities**, and run the **Debrix Dictate** scheme.

The repository includes the default TinyASR models. Cargo builds the vendored TinyASR runtime in offline mode.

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

Both test programs run with networking denied. The first checks shortcut handling, paste spacing, TinyASR model loading and silence, recording state, and transcript delivery. The second exercises the standalone Qwen plugin and requires the local GGUF.

The full speech regression suite accepts a local fixture directory through `DICTATION_SPEECH_FIXTURES`. See [speech fixtures](Tests/README.md) for the expected files and format.

## Swap a plugin

`Sources/Contracts.swift` defines the stage interfaces. `DictationAppDelegate` in `Sources/LocalDictationApp.swift` selects the trigger, capture, transcriber, output, and feedback implementations. The session coordinator works through those interfaces. Replace one implementation in the app wiring to try another engine or behavior. The source retains `QwenRewriter` as a standalone implementation of `TranscriptRewriter`.

`Resources/Model-Notices.txt` records the upstream revisions, licenses, and model file checksums.

## Contribute

Open an issue with your macOS version, Debrix Dictate version, and steps to reproduce. Pull requests are welcome. Run the relevant checks above before submitting a change.

## License

Debrix Dictate’s app code is licensed under [Apache License 2.0](LICENSE). The pinned TinyASR runtime, Telegram TinyASR and TinyLID models, and optional Qwen2.5 1.5B Instruct GGUF use Apache 2.0. Silero VAD and llama.cpp use MIT. See [third-party notices](NOTICE) and [upstream versions and model checksums](Resources/Model-Notices.txt).
