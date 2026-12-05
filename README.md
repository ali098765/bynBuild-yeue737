# ALAD PRO — System Audio + Floating Translator

## Build
Push the project to GitHub and run Actions → Build ALAD PRO APK. Download `ALAD-PRO-APK` from Artifacts.

## Features in this source
- Android playback capture (Android 10+), with Android system consent.
- Arabic output: Modern Standard Arabic or Iraqi dialect.
- Gemini audio translation and manual text translation (requires the user's own Gemini API key and internet).
- Draggable floating translation window above other apps, with collapse, close, copy, session timer and translated-chunk counter.
- In-app counters: elapsed capture time, translated chunks and translated word count.
- Floating window requires the user to enable “Display over other apps” in Android settings.

## Limitations
- Some apps disable playback capture, especially protected/DRM media.
- Audio translation is chunk-based; network and model latency apply.
- Whisper, Parakeet and Zipformer are not integrated in this build.
- Android requires RECORD_AUDIO permission as a prerequisite for AudioPlaybackCapture, but this implementation reads playback-capture audio and does not open a microphone input source.
