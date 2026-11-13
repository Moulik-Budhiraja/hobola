# make_lines.py <data copy> <out.wav> <seconds> [first day]: real utterances
# from in-person days, in order, each followed by 1.4-2.2 s of silence, so
# the VAD (0.8 s minimum silence) ends a line after each one. Utterances of
# 0.8-5 s only, which gives a line every 3-5 s. 16 kHz mono WAV.
import json, sys, os, subprocess, glob, random, struct, datetime
root, out, target = sys.argv[1], sys.argv[2], float(sys.argv[3])
first = sys.argv[4] if len(sys.argv) > 4 else ''
random.seed(7)
pcm = bytearray(); lines = 0; speech = 0.0
for path in sorted(glob.glob(os.path.join(root, 'Recordings', '*', 'transcript.jsonl'))):
    day = os.path.dirname(path)
    if os.path.basename(day) < first: continue
    for line in open(path):
        s = json.loads(line)
        if s.get('callId') or s.get('recordingId') or not s.get('audioFile'): continue
        t0 = datetime.datetime.fromisoformat(s['start'].replace('Z', '+00:00')).timestamp()
        t1 = datetime.datetime.fromisoformat(s['end'].replace('Z', '+00:00')).timestamp()
        if not 0.8 <= t1 - t0 <= 5 or len(s.get('text', '').split()) < 3: continue
        audio = os.path.join(day, s['audioFile'])
        if not os.path.exists(audio): continue
        raw = subprocess.run(['ffmpeg', '-v', 'error', '-i', audio, '-f', 's16le', '-ac', '1', '-ar', '16000', '-'], capture_output=True).stdout
        if not raw: continue
        pcm += raw; speech += len(raw) / 32000; lines += 1
        pcm += b'\0' * (int(random.uniform(1.4, 2.2) * 16000) * 2)
        if len(pcm) / 32000 >= target: break
    if len(pcm) / 32000 >= target: break
with open(out, 'wb') as f:
    f.write(b'RIFF' + struct.pack('<I', 36 + len(pcm)) + b'WAVEfmt ' + struct.pack('<IHHIIHH', 16, 1, 1, 16000, 32000, 2, 16) + b'data' + struct.pack('<I', len(pcm)))
    f.write(pcm)
print('wrote', out, round(len(pcm) / 32000), 's,', lines, 'utterances,', round(speech), 's of speech')
