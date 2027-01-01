# Debrix Dictate

Offline dictation for Apple silicon Macs. Hold **Globe / Fn** to speak, then release to insert the text.

TinyASR transcribes speech. Qwen handles clear spoken corrections in English with **Smart Dictation**. Both run locally. Turn off Smart Dictation in **Settings** for the raw transcript.

## Smart Dictation accuracy

In our offline English correction tests, the updated prompt matched the expected text in 41 of 44 regression cases, up from 39. It matched 8 of 12 fresh examples. We’re working to improve accuracy further, especially for longer dictation with several corrections.

## Install

Requires Xcode 27 or later.

```sh
brew tap goyal-prateek/tap
brew trust --formula goyal-prateek/tap/debrix-dictate
brew install goyal-prateek/tap/debrix-dictate
debrix-dictate
```

Smart Dictation uses a one-time download. [Apache 2.0](LICENSE)
