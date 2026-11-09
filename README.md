# Call recording: end-to-end evidence

Screenshots, logs and track timings from testing the call recording PR on a macOS 15.7 VM.
Calls were stand-ins only: a local WebRTC test page (`call.html`) in Chrome and Safari, and Zoom's
own test meeting. Synthetic speech from `make_audio.py` (macOS `say`) played into a BlackHole
virtual device stood in for the microphone. No real person or number was called.

- `app-log-excerpt.txt`: Hobola's log, timestamped
- `transcript-lines.txt`: every saved line: time, call, track (mic / remote / in-person), speaker, text
- `calls.json`: the call records
- `track-silences.txt`: speech/silence boundaries in each saved track (ffmpeg silencedetect, -40 dB)
- `notes.md`: the notes written for each call
