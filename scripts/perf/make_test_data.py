#!/usr/bin/env python3
"""Builds two test copies of Hobola's data folder for HOBOLA_DATA_DIR runs.

    python3 -I make_test_data.py                 # build real + x4, then validate both
    python3 -I make_test_data.py --validate-only # just validate what's there

real: a clone of the live folder (APFS clones, so audio costs no disk), with
      sharing state emptied (published.json = {}), and without Runs/ (agent
      scratch) and Workspace/ (the notes server's copy for the signed-in
      account; pass --keep-workspace to keep it).
x4:   real plus three replicas of every day, one, two and three spans of
      the data (rounded up to 32 days) earlier in local time, with fresh segment, call and recording IDs and
      topics renumbered to +3000, +2000 and +1000.

The source is only ever read. Files are copied in dependency order (things
that refer to others first) so a copy taken while the app is writing stays
consistent; the real copy is rebuilt if validation finds it wasn't.
"""

import argparse
import json
import os
import random
import re
import shutil
import subprocess
import sys
import uuid
from datetime import date, datetime, timedelta, timezone
from zoneinfo import ZoneInfo

SOURCE = os.path.expanduser("~/Library/Application Support/Hobola")
DEST = os.path.join(os.environ.get("PERF_DIR", os.path.expanduser("~/hobola-perf")), "data")

# Replica shift in spans of the data -> topic ID offset. Older replicas get
# lower IDs, so IDs rise with time within the replicas.
REPLICAS = [(1, 3000), (2, 2000), (3, 1000)]


def span_days(days):
    """How far apart replicas are: the days the data covers, rounded up to 32."""
    covered = (date.fromisoformat(days[-1]) - date.fromisoformat(days[0])).days + 1
    return -(-covered // 32) * 32

DAY_RE = re.compile(r"^\d{4}-\d{2}-\d{2}$")
# TranscriptStore.isoFormatter: internet date time with fractional seconds.
SEG_DATE_RE = re.compile(r"^(\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2})(\.\d+)Z$")
# JSONDecoder.dateDecodingStrategy = .iso8601: no fractional seconds.
ISO_DATE_RE = re.compile(r"^(\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2})Z$")
ANY_DATE_RE = re.compile(r"^(\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2})(\.\d+)?Z$")
UUID_RE = re.compile(r"^[0-9A-F]{8}-[0-9A-F]{4}-[0-9A-F]{4}-[0-9A-F]{4}-[0-9A-F]{12}$")
UUID_ANYCASE_RE = re.compile(r"^[0-9A-Fa-f]{8}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{12}$")
LINK_RE = re.compile(r"\[\[T(\d+)\]\]")


def local_zone():
    """The data's days are local days: TZ when set, else this Mac's zone."""
    if os.environ.get("TZ"):
        return ZoneInfo(os.environ["TZ"])
    target = os.path.realpath("/etc/localtime")
    marker = "/zoneinfo/"
    return ZoneInfo(target.split(marker, 1)[1]) if marker in target else ZoneInfo("UTC")


TZ = local_zone()


# ---------------------------------------------------------------- helpers

def clone(src, dst):
    """APFS clone of a file or folder, keeping times and attributes."""
    flags = "-cpR" if os.path.isdir(src) else "-cp"
    subprocess.run(["cp", flags, src, dst], check=True)


def parse_utc(text):
    m = ANY_DATE_RE.match(text)
    if not m:
        raise ValueError(f"bad date {text!r}")
    return datetime.strptime(m[1], "%Y-%m-%dT%H:%M:%S").replace(tzinfo=timezone.utc), (m[2] or "")


def shift(text, days):
    """Moves a date `days` calendar days earlier in local wall time, so its
    local day changes by exactly that many days across DST. Keeps the
    string's exact format, fractional digits included."""
    dt, fraction = parse_utc(text)
    local = dt.astimezone(TZ)
    moved = (local - timedelta(days=days)).astimezone(timezone.utc)
    return moved.strftime("%Y-%m-%dT%H:%M:%S") + fraction + "Z"


def local_day(text):
    return parse_utc(text)[0].astimezone(TZ).strftime("%Y-%m-%d")


def new_uuid(rng):
    return str(uuid.UUID(int=rng.getrandbits(128), version=4)).upper()


def write_json(path, obj, pretty=True):
    tmp = path + ".tmp"
    with open(tmp, "w", encoding="utf-8") as f:
        if pretty:
            json.dump(obj, f, ensure_ascii=False, indent=2, sort_keys=True)
        else:
            json.dump(obj, f, ensure_ascii=False, separators=(",", ":"))
    os.replace(tmp, path)


def load_json(path):
    with open(path, encoding="utf-8") as f:
        return json.load(f)


def du_kb(path):
    out = subprocess.run(["du", "-sk", path], check=True, capture_output=True, text=True).stdout
    return int(out.split()[0])


def free_kb(path):
    st = os.statvfs(path)
    return st.f_bavail * st.f_frsize // 1024


# ---------------------------------------------------------------- real copy

SKIP_TOP = {"Runs", "Workspace", "published.json"}
# Things that refer to others are copied before what they refer to.
FIRST = ["vocabulary.json", "briefs.json", "notes.json", "topics.json"]
AFTER_RECORDINGS = ["calls.json", "Calls", "speakers.json"]


def build_real(source, dest, keep_workspace):
    tmp = dest + ".building"
    shutil.rmtree(tmp, ignore_errors=True)
    os.makedirs(tmp)
    done = set()

    def take(name):
        src = os.path.join(source, name)
        if name in done or not os.path.lexists(src):
            return
        clone(src, os.path.join(tmp, name))
        done.add(name)

    for name in FIRST:
        take(name)

    # Per day: transcript before audio, since a line's audio is written before the line.
    rec_src = os.path.join(source, "Recordings")
    rec_dst = os.path.join(tmp, "Recordings")
    os.makedirs(rec_dst)
    for day in sorted(os.listdir(rec_src)):
        src_day = os.path.join(rec_src, day)
        if not os.path.isdir(src_day):
            clone(src_day, os.path.join(rec_dst, day))
            continue
        dst_day = os.path.join(rec_dst, day)
        os.makedirs(dst_day)
        names = sorted(os.listdir(src_day), key=lambda n: (n != "transcript.jsonl", n))
        for name in names:
            clone(os.path.join(src_day, name), os.path.join(dst_day, name))
    done.add("Recordings")

    for name in AFTER_RECORDINGS:
        take(name)

    skip = set(SKIP_TOP)
    if keep_workspace:
        skip.discard("Workspace")
    for name in sorted(os.listdir(source)):
        if name not in skip:
            take(name)

    # Sharing.init reads published.json as [threadId: Published]; a missing
    # file and {} both mean nothing is published. {} is what Sharing.save()
    # writes for an empty map.
    with open(os.path.join(tmp, "published.json"), "w") as f:
        f.write("{}")

    shutil.rmtree(dest, ignore_errors=True)
    os.rename(tmp, dest)


# ---------------------------------------------------------------- x4 copy

def read_segments(path):
    with open(path, encoding="utf-8") as f:
        return [json.loads(line) for line in f.read().split("\n") if line.strip()]


def build_x4(real, dest):
    tmp = dest + ".building"
    shutil.rmtree(tmp, ignore_errors=True)
    clone(real, tmp)

    rec = os.path.join(tmp, "Recordings")
    days = sorted(d for d in os.listdir(rec) if DAY_RE.match(d) and os.path.isdir(os.path.join(rec, d)))
    segments_by_day = {d: read_segments(os.path.join(rec, d, "transcript.jsonl")) for d in days
                       if os.path.exists(os.path.join(rec, d, "transcript.jsonl"))}

    topics = load_json(os.path.join(tmp, "topics.json"))
    notes_path = os.path.join(tmp, "notes.json")
    notes = load_json(notes_path) if os.path.exists(notes_path) else {"notes": []}
    calls_path = os.path.join(tmp, "calls.json")
    calls = load_json(calls_path) if os.path.exists(calls_path) else []

    real_topic_ids = {t["id"] for t in topics["topics"]}
    real_calls = list(calls)
    real_topics = list(topics["topics"])
    real_assignments = dict(topics["assignments"])
    real_notes = list(notes["notes"])
    used_ids = set(real_topic_ids)

    span = span_days(days)
    for spans_back, offset in REPLICAS:
        days_back = spans_back * span
        rng = random.Random(f"hobola-x4-{days_back}")
        remap_topic = lambda i: None if i is None else i + offset
        replica_ids = {i + offset for i in real_topic_ids}
        assert not (replica_ids & used_ids), f"topic ID range +{offset} collides"
        used_ids |= replica_ids

        # Calls: new ID, folder named the way CallRecord.new names it, audio cloned.
        call_map = {}
        for call in real_calls:
            new = dict(call)
            new["id"] = new_uuid(rng)
            new["startedAt"] = shift(call["startedAt"], days_back)
            if call.get("endedAt"):
                new["endedAt"] = shift(call["endedAt"], days_back)
            started = parse_utc(new["startedAt"])[0].astimezone(TZ)
            new["folder"] = f"Calls/{started:%Y-%m-%d}/{started:%H%M%S}-{new['id'][:8].lower()}"
            src = os.path.join(tmp, call["folder"])
            dst = os.path.join(tmp, new["folder"])
            assert not os.path.exists(dst), dst
            os.makedirs(os.path.dirname(dst), exist_ok=True)
            if os.path.isdir(src):
                clone(src, dst)
            call_map[call["id"]] = new
            calls.append(new)

        # Segments: one new day folder per real day, audio cloned under it.
        seg_map = {}
        rec_map = {}
        for day in days:
            new_day = (date.fromisoformat(day) - timedelta(days=days_back)).isoformat()
            src_day = os.path.join(rec, day)
            dst_day = os.path.join(rec, new_day)
            assert not os.path.exists(dst_day), f"{dst_day} already exists"
            os.makedirs(dst_day)
            for name in os.listdir(src_day):
                if name != "transcript.jsonl":
                    clone(os.path.join(src_day, name), os.path.join(dst_day, name))
            if day not in segments_by_day:
                continue
            lines = []
            for seg in segments_by_day[day]:
                new = dict(seg)
                new["id"] = new_uuid(rng)
                seg_map[seg["id"]] = new["id"]
                new["start"] = shift(seg["start"], days_back)
                new["end"] = shift(seg["end"], days_back)
                assert local_day(new["start"]) == new_day, (seg["start"], new["start"], new_day)
                if seg.get("recordingId"):
                    new["recordingId"] = rec_map.setdefault(seg["recordingId"], new_uuid(rng))
                if seg.get("callId"):
                    call = call_map.get(seg["callId"])
                    if call:
                        new["callId"] = call["id"]
                    else:  # a call missing from calls.json: leave the line in-person
                        new.pop("callId", None)
                        new.pop("track", None)
                lines.append(json.dumps(new, ensure_ascii=False, separators=(",", ":")))
            with open(os.path.join(dst_day, "transcript.jsonl"), "w", encoding="utf-8") as f:
                f.write("\n".join(lines) + ("\n" if lines else ""))

        # Topics: renumbered, closed (only the real open topic stays open), times shifted.
        for t in real_topics:
            new = dict(t)
            new["id"] = t["id"] + offset
            if t.get("continues") is not None:
                new["continues"] = remap_topic(t["continues"])
            for key in ("firstLineAt", "lastLineAt", "createdAt", "updatedAt"):
                new[key] = shift(t[key], days_back)
            new["isClosed"] = True
            if t.get("callId"):
                call = call_map.get(t["callId"])
                if call:
                    new["callId"] = call["id"]
                else:
                    new.pop("callId", None)
            topics["topics"].append(new)

        for key, a in real_assignments.items():
            if key not in seg_map:
                continue  # an assignment for a line not on disk; validation reports it in real
            new = dict(a)
            if a.get("topic") is not None:
                new["topic"] = remap_topic(a["topic"])
            topics["assignments"][seg_map[key]] = new

        for n in real_notes:
            new = dict(n)
            new["topicId"] = n["topicId"] + offset
            new["writtenAt"] = shift(n["writtenAt"], days_back)
            new["body"] = LINK_RE.sub(
                lambda m: f"[[T{int(m[1]) + offset}]]" if int(m[1]) in real_topic_ids else m[0], n["body"])
            notes["notes"].append(new)

    topics["topics"].sort(key=lambda t: t["id"])
    topics["nextTopicId"] = max(topics["nextTopicId"], max(t["id"] for t in topics["topics"]) + 1)
    notes["notes"].sort(key=lambda n: n["topicId"])
    calls.sort(key=lambda c: c["startedAt"])

    write_json(os.path.join(tmp, "topics.json"), topics)
    write_json(notes_path, notes)
    if calls:
        write_json(calls_path, calls)

    shutil.rmtree(dest, ignore_errors=True)
    os.rename(tmp, dest)


# ---------------------------------------------------------------- validation

class Check:
    def __init__(self):
        self.errors = []
        self.notes = []

    def fail(self, msg):
        if len(self.errors) < 200:
            self.errors.append(msg)

    def need(self, ok, msg):
        if not ok:
            self.fail(msg)
        return ok


def is_num(v):
    return isinstance(v, (int, float)) and not isinstance(v, bool)


def validate(root):
    """Strict decode mirroring the Swift Codable models, plus cross-references."""
    c = Check()
    s = {}
    rec = os.path.join(root, "Recordings")
    days = sorted(d for d in os.listdir(rec) if DAY_RE.match(d) and os.path.isdir(os.path.join(rec, d)))
    s["days"] = len(days)
    s["day_range"] = f"{days[0]} .. {days[-1]}" if days else "-"

    seg_ids, seg_calls, speaker_refs = set(), {}, set()
    lines = audio_refs = audio_missing = 0
    audio_on_disk = 0
    for day in days:
        audio_dir = os.path.join(rec, day, "audio")
        if os.path.isdir(audio_dir):
            audio_on_disk += sum(1 for n in os.listdir(audio_dir) if n.endswith(".m4a"))
        path = os.path.join(rec, day, "transcript.jsonl")
        if not os.path.exists(path):
            continue
        raw = open(path, "rb").read()
        c.need(raw == b"" or raw.endswith(b"\n"), f"{day}: transcript doesn't end with a newline")
        for i, line in enumerate(raw.split(b"\n")):
            if not line.strip():
                continue
            where = f"{day}:{i + 1}"
            try:
                seg = json.loads(line)
            except Exception as e:
                c.fail(f"{where}: bad JSON ({e})")
                continue
            lines += 1
            sid = seg.get("id")
            if c.need(isinstance(sid, str) and UUID_RE.match(sid), f"{where}: bad id {sid!r}"):
                c.need(sid not in seg_ids, f"{where}: duplicate id {sid}")
                seg_ids.add(sid)
            for key in ("start", "end"):
                c.need(isinstance(seg.get(key), str) and SEG_DATE_RE.match(seg[key]), f"{where}: bad {key}")
            if isinstance(seg.get("start"), str) and SEG_DATE_RE.match(seg["start"]):
                c.need(local_day(seg["start"]) == day, f"{where}: start {seg['start']} isn't on {day} locally")
            c.need(isinstance(seg.get("text"), str), f"{where}: text")
            c.need(is_num(seg.get("confidence")), f"{where}: confidence")
            af = seg.get("audioFile")
            if c.need(isinstance(af, str), f"{where}: audioFile"):
                audio_refs += 1
                if not os.path.isfile(os.path.join(rec, day, af)):
                    audio_missing += 1
                    c.fail(f"{where}: audio {af} missing")
            for t in seg.get("turns") or []:
                c.need(is_num(t.get("start")) and is_num(t.get("end")) and isinstance(t.get("text"), str),
                       f"{where}: bad turn")
                spk = t.get("speakerId")
                if spk is not None:
                    c.need(isinstance(spk, str) and UUID_ANYCASE_RE.match(spk), f"{where}: bad speakerId")
                    speaker_refs.add(spk.upper())
            for w in seg.get("words") or []:
                c.need(isinstance(w.get("w"), str) and is_num(w.get("s")) and is_num(w.get("e")), f"{where}: bad word")
            for key in ("recordingId", "language", "heardAs", "callId"):
                c.need(seg.get(key) is None or isinstance(seg[key], str), f"{where}: {key}")
            c.need(seg.get("track") in (None, "mic", "remote"), f"{where}: track")
            if seg.get("callId"):
                seg_calls[sid] = seg["callId"]
    s["lines"] = lines
    s["unique_segment_ids"] = len(seg_ids)
    s["audio_refs"] = audio_refs
    s["audio_missing"] = audio_missing
    s["audio_files_on_disk"] = audio_on_disk
    s["lines_on_calls"] = len(seg_calls)

    # calls.json
    calls_path = os.path.join(root, "calls.json")
    call_ids = set()
    if os.path.exists(calls_path):
        calls = load_json(calls_path)
        for call in calls:
            cid = call.get("id")
            c.need(isinstance(cid, str) and cid not in call_ids, f"call: bad/duplicate id {cid}")
            call_ids.add(cid)
            c.need(isinstance(call.get("title"), str) and isinstance(call.get("appIDs"), list), f"call {cid}: fields")
            c.need(isinstance(call.get("startedAt"), str) and ISO_DATE_RE.match(call["startedAt"]), f"call {cid}: startedAt")
            c.need(call.get("endedAt") is None or ISO_DATE_RE.match(call["endedAt"]), f"call {cid}: endedAt")
            c.need(call.get("output") in ("headphones", "speakers", "unknown"), f"call {cid}: output")
            folder = os.path.join(root, call.get("folder", ""))
            c.need(os.path.isdir(folder) and any(n.endswith(".m4a") for n in os.listdir(folder)),
                   f"call {cid}: folder {call.get('folder')} missing or empty")
    s["calls"] = len(call_ids)
    for sid, cid in seg_calls.items():
        c.need(cid in call_ids, f"segment {sid}: callId {cid} not in calls.json")

    # topics.json
    topics = load_json(os.path.join(root, "topics.json"))
    c.need(isinstance(topics.get("nextTopicId"), int), "topics: nextTopicId")
    topic_ids = set()
    open_ids = []
    for t in topics["topics"]:
        tid = t.get("id")
        if c.need(isinstance(tid, int) and tid not in topic_ids, f"topic: bad/duplicate id {tid}"):
            topic_ids.add(tid)
        c.need(isinstance(t.get("title"), str) and isinstance(t.get("description"), str), f"T{tid}: title/description")
        c.need(isinstance(t.get("isClosed"), bool), f"T{tid}: isClosed")
        for key in ("firstLineAt", "lastLineAt", "createdAt", "updatedAt"):
            c.need(isinstance(t.get(key), str) and ISO_DATE_RE.match(t[key]), f"T{tid}: {key}")
        if not t.get("isClosed"):
            open_ids.append(tid)
        if t.get("callId") is not None:
            c.need(t["callId"] in call_ids, f"T{tid}: callId not in calls.json")
    for t in topics["topics"]:
        if t.get("continues") is not None:
            c.need(t["continues"] in topic_ids, f"T{t['id']}: continues T{t['continues']} missing")
    c.need(topics["nextTopicId"] > max(topic_ids, default=0), "topics: nextTopicId not above every ID")
    s["topics"] = len(topic_ids)
    s["topic_id_ranges"] = id_ranges(sorted(topic_ids))
    s["nextTopicId"] = topics["nextTopicId"]
    s["open_topics"] = open_ids
    s["topics_continuing"] = sum(1 for t in topics["topics"] if t.get("continues") is not None)

    assigned_kinds = {"topic": 0, "aside": 0, "noise": 0}
    missing_keys = 0
    for key, a in topics["assignments"].items():
        c.need(UUID_RE.match(key) is not None, f"assignment key {key} isn't an uppercase UUID")
        if key not in seg_ids:
            missing_keys += 1
            c.fail(f"assignment {key}: no such segment")
        kind = a.get("kind")
        if c.need(kind in assigned_kinds, f"assignment {key}: kind {kind}"):
            assigned_kinds[kind] += 1
        if a.get("topic") is not None:
            c.need(a["topic"] in topic_ids, f"assignment {key}: topic T{a['topic']} missing")
        else:
            c.need(kind == "noise", f"assignment {key}: {kind} without a topic")
    s["assignments"] = len(topics["assignments"])
    s["assignment_kinds"] = assigned_kinds
    s["assignment_keys_without_segment"] = missing_keys
    s["segments_unassigned"] = len(seg_ids - set(topics["assignments"]))

    # notes.json
    notes = load_json(os.path.join(root, "notes.json"))["notes"]
    note_ids = set()
    links = bad_links = 0
    for n in notes:
        tid = n.get("topicId")
        c.need(isinstance(tid, int) and tid not in note_ids, f"note: bad/duplicate topicId {tid}")
        note_ids.add(tid)
        c.need(tid in topic_ids, f"note T{tid}: no such topic")
        c.need(isinstance(n.get("title"), str) and isinstance(n.get("body"), str), f"note T{tid}: title/body")
        c.need(isinstance(n.get("writtenAt"), str) and ISO_DATE_RE.match(n["writtenAt"]), f"note T{tid}: writtenAt")
        for m in LINK_RE.finditer(n.get("body", "")):
            links += 1
            if int(m[1]) not in topic_ids:
                bad_links += 1
                c.fail(f"note T{tid}: link [[T{m[1]}]] to a missing topic")
    s["notes"] = len(note_ids)
    s["note_links"] = links
    s["note_links_unresolved"] = bad_links
    s["topics_without_note"] = len(topic_ids - note_ids)

    # The rest only need to parse, plus a few references.
    speakers = load_json(os.path.join(root, "speakers.json"))
    profile_ids = {p["id"].upper() for p in speakers.get("profiles", [])}
    s["speaker_profiles"] = len(profile_ids)
    s["turn_speakers_without_profile"] = len(speaker_refs - profile_ids)
    published = load_json(os.path.join(root, "published.json")) if os.path.exists(os.path.join(root, "published.json")) else {}
    c.need(isinstance(published, dict), "published.json isn't an object")
    s["published"] = len(published)
    if os.path.exists(os.path.join(root, "briefs.json")):
        briefs = load_json(os.path.join(root, "briefs.json"))
        s["briefs"] = len(briefs)
        for b in briefs:
            for nid in b.get("noteIds", []):
                c.need(nid in note_ids, f"brief: note T{nid} missing")
    for name in ("vocabulary.json", "recordings-done.json"):
        if os.path.exists(os.path.join(root, name)):
            load_json(os.path.join(root, name))
    s["top_level"] = sorted(os.listdir(root))
    s["du_kb"] = du_kb(root)
    return s, c


def id_ranges(ids):
    out, start, prev = [], None, None
    for i in ids + [None]:
        if prev is not None and i == prev + 1:
            prev = i
            continue
        if start is not None:
            out.append(f"{start}-{prev}" if start != prev else f"{start}")
        start = prev = i
    return out


def report(name, root):
    stats, check = validate(root)
    print(f"\n== {name}: {root}")
    for key, value in stats.items():
        print(f"  {key}: {value}")
    if check.errors:
        print(f"  ERRORS ({len(check.errors)} shown):")
        for e in check.errors[:40]:
            print("   -", e)
    else:
        print("  OK: no errors")
    return stats, check


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("--source", default=SOURCE)
    parser.add_argument("--dest", default=DEST)
    parser.add_argument("--keep-workspace", action="store_true")
    parser.add_argument("--validate-only", action="store_true")
    args = parser.parse_args()

    real = os.path.join(args.dest, "real")
    x4 = os.path.join(args.dest, "x4")
    os.makedirs(args.dest, exist_ok=True)
    print(f"local time zone: {TZ.key}")

    if not args.validate_only:
        before = free_kb(args.dest)
        for attempt in range(1, 4):
            print(f"building real (attempt {attempt}) at {datetime.now():%Y-%m-%d %H:%M:%S}")
            build_real(args.source, real, args.keep_workspace)
            _, check = validate(real)
            if not check.errors:
                break
            print(f"  real copy inconsistent ({check.errors[0]}); copying again")
        else:
            print("real copy still inconsistent after 3 tries")
        print("building x4")
        build_x4(real, x4)
        print(f"free space used by the build: ~{(before - free_kb(args.dest)) // 1024} MB "
              "(approximate: other processes write too)")

    real_stats, real_check = report("real", real)
    x4_stats, x4_check = report("x4", x4)
    print("\n== x4 / real")
    for key in ("lines", "days", "topics", "assignments", "notes", "audio_files_on_disk", "calls", "lines_on_calls"):
        r, x = real_stats.get(key), x4_stats.get(key)
        print(f"  {key}: {r} -> {x}" + (f"  ({x / r:.2f}x)" if r else ""))
    sys.exit(1 if real_check.errors or x4_check.errors else 0)


if __name__ == "__main__":
    main()
