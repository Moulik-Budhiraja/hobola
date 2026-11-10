# Hobola ideas

Hobola is a Mac app that records the conversations I have during the day, in person and on calls, and turns them into notes. It is a side project for me and my friends, and everyone using it has agreed to be recorded.

## Always-on capture

Hobola runs in the background all day and records the Mac's microphone, plus the call's own audio during calls. A voice activity detector runs all the time, and the rest of the pipeline only runs when it hears speech. Most of the day is silence, music or typing, so most of the time almost nothing runs.

Recording pauses when the Mac sleeps, the screen locks, the lid closes or the battery is low.

## Calls

Hobola records calls on the Mac by itself, the way Granola does. Core Audio lists every process using audio and says which ones are using the microphone, so Hobola watches that list. An app holding the microphone is only the first sign of a call, because plenty of apps use it for other things. A second sign has to agree:

- Apps that only take the microphone for calls, like Zoom, Teams, Webex and FaceTime, need nothing more.
- Messengers like WhatsApp, Slack, Discord and Telegram also record voice messages, so they must be playing audio as well. A call always does; recording a voice message doesn't.
- A browser must be on a meeting page. Hobola reads the browser's tabs through the Accessibility API: Chrome, Arc, Edge and Brave name the tab that's recording ("Meet - abc-defg-hij - Microphone recording"), and only that tab counts. Safari doesn't, so the tab in front of each window counts. The page counts when its address or title is Meet, Teams, Zoom on the web, a Slack huddle, Jitsi, Webex and so on. Dictation, voice search or a voice note in a browser stay in-person listening. Once a browser call is recording, the other side is everything that browser plays: a browser sends all its tabs' sound through one audio process, so one tab can't be recorded alone. Settings says so.

A call starts once it's confirmed for 2 seconds, stays confirmed while the app keeps the microphone, so switching tabs mid-call doesn't end it, and ends 12 seconds after no call app holds the microphone, so a call can move between apps without splitting.

During a call, in-person listening stops and the call is recorded as two separate tracks:

- the microphone, which is always me
- what the call apps play, captured with a Core Audio process tap on just those apps, which is everyone else

Each track has its own transcriber. The call's track is diarized like in-person speech, except a voice there can never be me. Both tracks are also kept whole, lined up on the same clock.

On speakers, the microphone also hears the other side. Since the call's audio is captured on its own, a microphone line whose words were said on the call's track at the same moment is that echo and is dropped. With headphones there is nothing to drop.

A call is its own note. When it ends it becomes a closed topic straight away, without the segmenter, and the note writer writes it within a few minutes.

## Audio pipeline

We use FluidAudio for the whole audio pipeline. It is a Swift library that runs on the Neural Engine. The parts we use:

- Silero VAD for speech detection
- Parakeet for transcription
- Sortformer for diarization, run once per utterance so quick back-and-forth and overlapping speech get separated
- speaker embeddings for matching voices across conversations

The transcriber outputs words with timestamps and the diarizer outputs time ranges per voice. Each word goes to the voice that was speaking at its timestamp. FluidAudio is Apache 2.0, and we use v0.17.7 with the Parakeet Ultra model.

Transcription is English only for now. We also speak Chinese and Hindi, and we switch between them and English within a single sentence ("kal meeting hai, let's finalize the deck"). Multi-language support later has to handle that mid-sentence switching. Detecting one language per utterance is not enough. No FluidAudio model handles Hindi well. Whisper large-v3-turbo covers all three languages, but it picks one language per stretch of audio, so it would probably mangle mixed sentences. We would need to test models on real mixed recordings of us before picking one, including cloud services built for code-mixed speech.

We keep the compressed audio indefinitely for now. With the audio we can re-run speaker matching after a merge or a rename, and re-transcribe when better models come out.

## Speakers

Speakers get IDs (Speaker 1, Speaker 2, ...) that stay the same across conversations, and I can name any of them. Hobola keeps a global speaker registry with a voice signature per speaker. Diarization only labels voices within one speech burst, so each voice's signature is compared against the registry. A close match gets that speaker's ID, and a voice with no match gets the next number.

One person will sometimes get split into two IDs because of a different room, a cold or distance from the laptop. The UI has an action to merge one speaker into another, and the merged signature improves future matching. Two people under one ID is rarer and harder to fix. The kept audio lets us re-cluster those voices later.

The LLM can call a tool like `flag_speaker_issue(segment, speaker, reason)` when the labels look wrong, for example when one speaker seems to answer their own question. The flag shows up in the UI next to the clip. Even when two people share an ID, the LLM will often follow the conversation anyway.

A voice only gets a permanent number after it has spoken for around 30 seconds in a conversation we kept. Voices that probably don't matter, like strangers in a café, are greyed out, and unnamed voices not heard for a few weeks are removed. Greyed-out voices are still sent to the LLM, marked as low confidence.

I name whichever speaker is me, and that speaker is marked as "me" in the data so the LLM and summaries know who the user is.

## Splitting the day into notes

Granola puts everything into whichever note you opened. That breaks down when the app runs for hours across different people and topics, so Hobola splits the transcript into notes automatically.

A note is a set of transcript segments, and the segments can be hours apart. I often work for 25 minutes, talk, work again, then talk again about the same topic, and those conversations belong in one note. For the same reason, a long silence is not a rule for starting a new note.

When the speech detector sees the end of a burst of talking (about 60 seconds of quiet), the LLM gets the new segment, its speakers, the time since the last talk, and the titles and summaries of recently active notes. It picks one of these actions:

- append to the current note
- reopen an earlier note
- start a new note
- mark the segment as noise, such as a TV or me talking to myself

Calling the LLM once per burst keeps cost and power use low. Splitting and merging notes by hand has to be easy because the automatic splitting will sometimes be wrong. A manual fix is moving segments from one note to another.

## Storage

The first version is local only, in SQLite through GRDB or SwiftData. Every row has a UUID and `createdAt`/`updatedAt` timestamps so we can add sync later.

## Later

Orgs come after the capture, transcription and splitting loop works well. The plan there is personal notes that I can choose to add to an org, plus sync between devices.

## Not decided

- LLM for splitting and summaries: the Claude API per burst, or a local model. I lean toward the API because it makes better splitting calls.
