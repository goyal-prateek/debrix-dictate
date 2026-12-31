# Local speech fixtures

`Scripts/test.sh` runs without audio fixtures. Set `DICTATION_SPEECH_FIXTURES` to a directory containing the files below to also check speech recognition, startup context, and automatic language detection.

Use mono 16 kHz, little-endian 32-bit float PCM without a file header.

| Filename | Content or expected result |
| --- | --- |
| `speech.pcm` | “Please move the design review to Thursday at 2:30.” |
| `startup-speech.pcm` | “Send it to Maya, no, make that Louise.” The test adds leading silence to cover the first decoding boundary. |
| `auto-english.pcm` | English speech containing “updated report.” |
| `auto-hindi.pcm` | Hindi speech. Selecting Hindi / Hinglish explicitly requires its pack. |

```sh
DICTATION_SPEECH_FIXTURES=/path/to/local/fixtures ./Scripts/test.sh
```
