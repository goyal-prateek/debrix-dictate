# Debrix Dictate

Offline dictation for Apple silicon Macs. Hold **Globe / Fn** to speak, then release to insert the text.

TinyASR transcribes speech. Qwen handles clear spoken corrections in English with **Smart Dictation**. Both run locally. Turn off Smart Dictation in **Settings** for the raw transcript.

## Install

Requires Xcode 27 or later.

```sh
brew tap goyal-prateek/tap
brew trust --formula goyal-prateek/tap/debrix-dictate
brew install goyal-prateek/tap/debrix-dictate
debrix-dictate
```

Smart Dictation uses a one-time download. [Apache 2.0](LICENSE)
