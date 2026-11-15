# make_language_due.py <data copy> <day>...: makes lines due for the
# language pass. Lines it already rewrote from Hindi or Chinese get their
# first transcription back, and every line of 2+ words on the given days
# gets a Devanagari word, which the pass treats as possibly not English.
# Both lose their language, so the pass judges and transcribes them again.
import json, sys, os, glob
root, days = sys.argv[1], set(sys.argv[2:])
restored = marked = 0
for path in sorted(glob.glob(os.path.join(root, 'Recordings', '*', 'transcript.jsonl'))):
    day = os.path.basename(os.path.dirname(path))
    out = []
    changed = False
    for line in open(path):
        if not line.strip(): continue
        s = json.loads(line)
        if s.get('heardAs'):
            s['text'] = s.pop('heardAs'); s.pop('language', None); restored += 1; changed = True
        elif day in days and len(s.get('text', '').split()) >= 2 and not s.get('callId'):
            s['text'] = s['text'] + ' नमस्ते'; s.pop('language', None); marked += 1; changed = True
        out.append(json.dumps(s, ensure_ascii=False, separators=(',', ':')))
    if changed:
        with open(path, 'w') as f: f.write('\n'.join(out) + '\n')
print(root, 'restored', restored, 'marked', marked)
