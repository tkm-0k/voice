# Voice

Offline dictation for Apple silicon Macs. Speak into a text field, transcribe a file or turn a recording into a Markdown note. The same dictionary and history follow you across apps.

I wanted to dictate into different editors without managing a separate subscription or vocabulary for each one. Voice splits speech at pauses and starts processing completed sections while you are talking. This reduces the work left after you stop.

## Insights

See how much you dictate, how your speaking pace compares with typing, and which models you use. The screenshots below show sample data.

![Voice Insights with dictation totals, speaking speed, daily activity and model usage](docs/insights.png)

## History

Search previous recordings, copy or edit the transcript, and replay saved audio.

![Voice History with searchable English and Japanese transcripts](docs/history.png)

## General

Choose a speech model, language, keyboard shortcuts and microphone.

![Voice General settings for transcription, shortcuts and audio input](docs/general.png)

## Install from source

Requires macOS 15 or later on Apple silicon, a recent Xcode toolchain with the Metal compiler and CMake. Check `xcrun --find swiftc`, `xcrun --find metal` and `cmake --version` before building.

```sh
git clone https://github.com/tkm-0k/voice.git
cd voice
./build.sh --install
```

Launch Voice from Applications. It lives in the menu bar. To update, quit Voice and move the previous app aside before installing. The [preview DMG](https://github.com/tkm-0k/voice/releases) is signed ad hoc and **not notarized**. macOS may block it. Building locally is the recommended installation method.

## Use

1. Choose **Set Up Voice**. Download [Cohere Transcribe 2.0 Q8](https://huggingface.co/handy-computer/cohere-transcribe-2.0-gguf) (2.35 GB), or select a compatible local GGUF file. The download is optional and verified against a pinned SHA-256 checksum. Choosing a local file copies it to the models folder.
2. Allow microphone access for recording. Enable Input Monitoring for global shortcuts. Accessibility enables automatic pasting and keeping Escape inside Voice during recording. Without automatic paste, use Command–V. Restart if macOS requests it.
3. Focus a text field and press **Fn + Left Control**. Speak, then repeat the shortcut to stop. Press **Escape twice** to cancel. Change shortcuts in General.

| While recording | Result |
| --- | --- |
| Fn + Left Control | Transcribe, copy and paste where permitted |
| Fn + Left Option | Save to History, copy and export a Markdown note without pasting |

To start Voice in the menu bar when you log in, select **General → Startup → Open at Login**. If macOS opens System Settings, allow Voice under Login Items.

Use General to choose a notes folder, import or export a UTF-8 dictionary (`heard => preferred` per line), or change audio retention. Imported corrections are appended. To remove a model, switch models, quit Voice and remove the file from the model folder. Word timestamps and language options depend on the model.

## Dictation and corrections

In **General → Dictation**, both features work locally. Neither changes the speech model or the original transcript in History. They apply to live dictation with English or automatic language selection. File transcription and Markdown voice notes keep their existing formatting.

- **English Cleanup** downloads [Hex Cleanup Tagger 3.1](https://github.com/anomalyco/hex/releases/tag/model-cleanup-tagger-3) (30 MB, Apache 2.0) from GitHub when requested. Voice verifies the archive before loading it. Its Core ML adapter uses the action scores to remove likely fillers and exact repeated starts. It leaves factual corrections alone. It skips multiline, non-ASCII, long and code-like inputs. While the model warms up, or if processing takes over 100 ms, dictation proceeds with the usual cleanup. Turn it off to unload it. To reclaim storage, quit Voice and remove only `models/cleanup/hex-v3.zip`.
- **Learn from edits** is off by default. Change a short English spelling in History and choose **Save**, or correct it in the destination field. Two matching changes in different records activate a correction. Conflicting changes pause it. Use **Review** to forget one or all. To add a rule immediately, choose **Save & Add Correction** in History. Manual rules take priority.

With learning enabled and Accessibility access, Voice checks for an empty text field before pasting. It verifies the inserted text and checks that same field for a stable edit for up to 45 seconds. Switching fields or apps ends observation. Secure fields, unsupported editors and multiline pastes are skipped. For an editor without this support, edit the copy in History instead. Voice saves only the spelling pairs, up to two record IDs per pair and conflict status in `data/corrections.json`. Turning learning off pauses both observation and automatic corrections. Deleting an individual transcript does not erase learned rules.

**General → Personal Dictionary** accepts plain text and Hex Words v1 files. Choose **Import** to append a `.hexwords` file from Hex. Existing entries win. Voice reports duplicates and entries it cannot represent, including multiline replacements. Choose **Export Hex** to send the dictionary back via a file. Including active learned fixes is optional. Plain text export always contains only the manual dictionary.

## Data on your Mac

- Recognition runs locally. The optional model download contacts Hugging Face and its download hosts. The first source build fetches [transcribe.cpp](https://github.com/handy-computer/transcribe.cpp). Neither needs your recordings.
- New installations default to **Never Save** for audio. Recording uses temporary files. A failed save may leave recovery audio. Transcripts, raw text and usage statistics are stored locally. Dictation replaces the system clipboard, which other apps and clipboard features may read.
- Data lives under `~/Library/Application Support/Voice/` in `settings.json`, `dictionary.txt`, `data/`, `models/` and `notes/`. Treat this folder as private. The database is not separately encrypted. Deleting a history entry does not remove independent Markdown exports or input files.
- Adaptive particle colour is optional and off by default. Enabling it samples the screen behind the recording indicator and can trigger macOS screen capture permission.
- To uninstall, quit the menu bar app and move Voice to Trash. Keep the data directory for reinstalling or back it up before deleting it. Revoke permissions in System Settings as appropriate.

## Command line and tests

```sh
./build.sh
./test-recognition.sh
build.noindex/voice.app/Contents/MacOS/voice --transcribe recording.wav
```

The tests use isolated data. For the optional Core ML regression cases and timing, run `VOICE_TEST_CLEANUP=/path/to/hex-v3.zip ./test-recognition.sh` with the verified archive. The regular tests need no model. For a timing check, prefix the transcription command with `time`. A 3.54-second synthetic English clip took 5.33, 1.16 and 1.04 seconds in three consecutive local CLI runs on Apple silicon with Cohere Q8. These include process and model startup. They do not measure dictation stop-to-paste latency.

`./rebuild-runtime.sh` builds a pinned engine from source. `./package.sh` creates a local test image. Development builds can use an ignored `local.json` with absolute `dataRoot` and optional `notesFolder` paths. Keep all personal configuration and binaries out of commits.

## Licence

Voice code is [MIT licensed](license). The [pinned engine](https://github.com/handy-computer/transcribe.cpp/tree/fcdf11ce393741db1bf7a84c9d3b6d74c6684866) and its third-party notices are included in the built app under Contents/Resources. Models are downloaded separately and keep their respective terms, including [Apache 2.0 for the suggested model](https://huggingface.co/handy-computer/cohere-transcribe-2.0-gguf).
