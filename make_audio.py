import subprocess, os, sys
out = sys.argv[1]
os.makedirs(out, exist_ok=True)
me_voice, a_voice, b_voice = "Samantha", "Daniel", "Karen"
# (start second, voice, track, text)
script = [
  (2,  a_voice, "remote", "Thanks for joining. I wanted to talk about the launch plan for the new billing page."),
  (11, me_voice, "me", "Sure. I think we should ship the billing page next Tuesday after the security review."),
  (20, b_voice, "remote", "From the design side the invoices table still needs a dark mode pass before Tuesday."),
  (29, me_voice, "me", "Okay. I will ask Priya to finish the dark mode work by Monday afternoon."),
  (38, a_voice, "remote", "Great. Let's also email the beta customers on Wednesday with the release notes."),
  (47, me_voice, "me", "Agreed. I'll draft that email and share it in the channel tomorrow morning."),
]
def run(*a): subprocess.run(a, check=True, capture_output=True)
for track in ["me", "remote"]:
    parts = []
    t = 0.0
    for i, (start, voice, tr, text) in enumerate(script):
        if tr != track: continue
        aiff = f"{out}/{track}{i}.aiff"; wav = f"{out}/{track}{i}.wav"
        run("say", "-v", voice, "-o", aiff, text)
        run("sox", aiff, "-r", "48000", "-c", "1", "-b", "16", wav)
        dur = float(subprocess.run(["soxi", "-D", wav], capture_output=True, text=True).stdout)
        sil = f"{out}/{track}{i}-sil.wav"
        run("sox", "-n", "-r", "48000", "-c", "1", "-b", "16", sil, "trim", "0", str(start - t))
        parts += [sil, wav]
        t = start + dur
    tail = f"{out}/{track}-tail.wav"
    run("sox", "-n", "-r", "48000", "-c", "1", "-b", "16", tail, "trim", "0", str(60 - t))
    run("sox", *parts, tail, f"{out}/{track}.wav")
    print(track, subprocess.run(["soxi", "-D", f"{out}/{track}.wav"], capture_output=True, text=True).stdout.strip())
