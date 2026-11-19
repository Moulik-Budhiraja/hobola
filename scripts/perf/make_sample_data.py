#!/usr/bin/env python3
"""Writes a small made-up data folder for looking at the note list.

    python3 -I make_sample_data.py <folder>

Nothing in it comes from anyone's real notes. Today has one long conversation
split into seven notes, which stay separate rows since only calls are grouped,
and the day before has a call that dropped twice, which the list shows as one
session. The account is signed in to
a space with folders, and some private notes have a folder suggested, so the
list and the note page show the dashed pill. One note is already filed.

Open it without a server, on a Mac set aside for agents:

    HOBOLA_DATA_DIR=<folder> HOBOLA_OFFLINE=1 HOBOLA_QUIET=1 \\
    HOBOLA_SERVER=http://127.0.0.1:9 HOBOLA_SERVER_TOKEN=sample HOBOLA_ROUTE=home Hobola

`HOBOLA_ROUTE=note:<id>` opens a note; the IDs are printed. Accepting a
suggestion needs a server, so here the pill puts itself back.
"""

import json
import os
import shutil
import sys
import uuid
from datetime import datetime, timedelta, timezone

REFERENCE = datetime(2001, 1, 1, tzinfo=timezone.utc)
# Marks a folder as this script's, so running it again may replace it.
MARKER = ".hobola-sample"

ME, PRIYA, JONAS, MEI = (str(uuid.UUID(int=n)).upper() for n in (1, 2, 3, 4))
PEOPLE = [(ME, 1, "Alex Morgan", True), (PRIYA, 2, "Priya Nair", False), (JONAS, 3, "Jonas Weber", False),
          (MEI, 4, "Mei Tanaka", False)]

SPACE = "0a000000-0000-4000-8000-000000000001"
READING, DESIGN, HIRING, FINANCE = (f"0f000000-0000-4000-8000-00000000000{n}" for n in (1, 2, 3, 4))

# (days ago, start "HH:MM", minutes, people, title, sections, where)
# The first three are calls: one call that dropped and was picked up twice.
# where: None for private, ("suggest", folder), ("filed", folder) or ("dismissed", folder).
NOTES = [
    (1, "10:05", 14, [JONAS, MEI], "Illustration style for the cover", ["Cover direction", "Next steps"], None),
    (1, "10:19", 9, [JONAS, MEI], "Printing costs and paper stock", ["Quotes", "Decision"], None),
    (1, "10:28", 12, [MEI, JONAS], "Mei's talk at the design meetup", ["The talk", "Slides"], None),
    (1, "15:40", 22, [PRIYA], "Reading streaks and reminders", ["Streak rules", "Reminders"], ("filed", READING)),
    (0, "09:12", 6, [], "Ideas for the newsletter", ["Ideas"], None),
    (0, "11:30", 25, [MEI, JONAS], "Reading app analytics review", ["Retention", "Funnel"], ("suggest", READING)),
    (0, "14:15", 18, [JONAS], "Quarterly taxes and bookkeeping", ["Filing", "Bookkeeping"], None),
    (0, "16:02", 9, [PRIYA], "Onboarding flow for the reading app", ["First run", "Open questions"],
     ("suggest", READING)),
    (0, "16:11", 6, [PRIYA], "Pricing the family plan", ["Options", "Decision"], ("suggest", READING)),
    (0, "16:17", 8, [PRIYA], "Hiring a contract illustrator", ["Who to ask", "Budget"], ("suggest", HIRING)),
    (0, "16:25", 7, [PRIYA], "Priya's move to Lisbon", ["The move"], None),
    (0, "16:32", 10, [PRIYA], "Launch checklist and App Store review", ["Checklist", "Review notes"],
     ("suggest", READING)),
    (0, "16:42", 5, [PRIYA], "Weekend hike plans", ["Plan"], None),
    (0, "16:47", 6, [PRIYA], "Podcast recommendations", ["Shows"], None),
]

BULLETS = {
    "First run": ["Three screens, skip on every one", "Ask for a reading goal before the library"],
    "Open questions": ["Sign in before or after the first book", "@S2 to test both with five readers"],
    "Options": ["Family plan at 1.5 times the single price", "Up to five readers"],
    "Decision": ["Go with the simpler option", "Revisit after a month of numbers"],
    "Who to ask": ["Two illustrators from the last cover round", "@S2 knows one from the meetup"],
    "Budget": ["Fixed fee per set of twelve", "Half up front"],
    "Checklist": ["Privacy labels", "Screenshots for both sizes", "Release notes"],
    "Review notes": ["Demo account for the reviewer", "Explain the family plan"],
    "Retention": ["Week one holds, week four drops", "Streak users stay twice as long"],
    "Funnel": ["Most leave at the goal screen", "Shorter copy to test"],
}


def iso(moment, fraction=False):
    text = moment.astimezone(timezone.utc).strftime("%Y-%m-%dT%H:%M:%S")
    return text + (".000Z" if fraction else "Z")


def main():
    if len(sys.argv) != 2:
        sys.exit(__doc__)
    root = sys.argv[1]
    marker = os.path.join(root, MARKER)
    if os.path.exists(root):
        # Only a folder this script wrote is written over, never someone's notes.
        if not os.path.isfile(marker):
            sys.exit(f"{root} is already there and isn't a sample folder. Give a new path.")
        shutil.rmtree(root)
    os.makedirs(os.path.join(root, "Workspace", "notes"))
    with open(marker, "w") as file:
        file.write("Made-up notes written by scripts/perf/make_sample_data.py.\n")

    now = datetime.now().astimezone()
    days, topics, assignments, notes, published, suggestions, copies = {}, [], {}, [], {}, {}, []
    choices = ",".join(sorted(f"{SPACE}/{folder}" for folder in (READING, DESIGN, HIRING)))

    for index, (ago, clock, minutes, others, title, sections, where) in enumerate(NOTES):
        topic = index + 1
        hour, minute = (int(part) for part in clock.split(":"))
        start = (now - timedelta(days=ago)).replace(hour=hour, minute=minute, second=0, microsecond=0)
        speakers = [ME] + others
        call = str(uuid.UUID(int=2000 + topic)).upper() if index < 3 else None
        # A line every 20 seconds, each person in turn.
        count = minutes * 3
        for line in range(count):
            at = start + timedelta(seconds=line * 20)
            segment = str(uuid.uuid4()).upper()
            speaker = speakers[line % len(speakers)]
            text = f"Line {line + 1} about {title.lower()}."
            days.setdefault(at.strftime("%Y-%m-%d"), []).append({
                "id": segment, "start": iso(at, True), "end": iso(at + timedelta(seconds=15), True), "text": text,
                "confidence": 0.95, "audioFile": f"audio/{at.strftime('%H%M%S')}-{segment[:8]}.m4a",
                "turns": [{"speakerId": speaker, "start": 0, "end": 15, "text": text}],
                **({"callId": call, "track": "mic" if speaker == ME else "remote"} if call else {}),
            })
            assignments[segment] = {"kind": "topic", "topic": topic}
        end = start + timedelta(seconds=(count - 1) * 20)
        topics.append({
            "id": topic, "title": title, "description": f"About {title.lower()}.", "isClosed": True,
            "firstLineAt": iso(start), "lastLineAt": iso(end), "createdAt": iso(end), "updatedAt": iso(end),
            **({"callId": call} if call else {}),
        })
        body = "\n\n".join(
            f"### {section}\n" + "\n".join(f"- {bullet}" for bullet in BULLETS.get(section, ["Agreed in outline",
                                                                                           "Details next week"]))
            for section in sections)
        notes.append({"topicId": topic, "title": title, "body": body, "writtenAt": iso(end)})

        note_id = str(uuid.UUID(int=1000 + topic))
        kind, folder = where or (None, None)
        published[str(topic)] = {"id": note_id, "contentHash": "sample", **(
            {"spaceId": SPACE, "folderId": folder} if kind == "filed" else {})}
        if kind in ("suggest", "dismissed"):
            suggestions[str(topic)] = {
                "state": "suggested" if kind == "suggest" else "dismissed", "spaceId": SPACE, "folderId": folder,
                "checkedAt": iso(end), "choices": choices}
        # The server's copy, for the space's own page. Private notes show from the notes here.
        if kind == "filed":
            copies.append({
                "id": note_id, "title": title, "body": body, "ownerId": "user-alex", "ownerName": "Alex",
                "spaceId": SPACE, "spaceName": "Studio", "folderId": folder, "startedAt": iso(start),
                "durationSeconds": minutes * 60, "transcript": [], "sourceKey": f"sample:{topic}", "version": "1",
                "people": [{"handle": f"S{number}", "name": name.split()[0], "label": name, "isOwner": is_me,
                            "memberId": None} for person, number, name, is_me in PEOPLE if person in speakers],
            })

    for day, segments in days.items():
        folder = os.path.join(root, "Recordings", day)
        os.makedirs(folder)
        with open(os.path.join(folder, "transcript.jsonl"), "w") as file:
            for segment in sorted(segments, key=lambda item: item["start"]):
                file.write(json.dumps(segment) + "\n")

    seen = (now - REFERENCE).total_seconds()
    write(root, "topics.json", {"nextTopicId": len(NOTES) + 1, "topics": topics, "assignments": assignments})
    write(root, "notes.json", {"notes": notes})
    write(root, "speakers.json", {"nextNumber": len(PEOPLE) + 1, "profiles": [
        {"id": person, "number": number, "name": name, "isMe": is_me, "centroid": [], "speechSeconds": 900,
         "firstSeen": seen - 30 * 86400, "lastSeen": seen, "voiceSeconds": 120}
        for person, number, name, is_me in PEOPLE]})
    write(root, "published.json", published)
    write(root, "suggestions.json", suggestions)
    write(root, "Workspace/me.json", {
        "user": {"id": "user-alex", "name": "Alex Morgan", "email": "alex@example.com", "image": None},
        "members": [],
        "spaces": [{"id": SPACE, "name": "Studio", "role": "owner", "noteCount": 2, "folders": [
            {"id": READING, "name": "Reading app", "parentId": None, "restricted": False, "noteCount": 9},
            {"id": DESIGN, "name": "Design", "parentId": READING, "restricted": False, "noteCount": 5},
            {"id": HIRING, "name": "Hiring", "parentId": None, "restricted": True, "noteCount": 4},
            {"id": FINANCE, "name": "Finance", "parentId": None, "restricted": False, "noteCount": 1},
        ]}],
    })
    for copy in copies:
        write(root, f"Workspace/notes/{copy['id']}.json", copy)

    print(f"Wrote {root}")
    for topic in topics:
        print(f"  note:{topic['id']}  {topic['title']}")


def write(root, name, value):
    with open(os.path.join(root, name), "w") as file:
        json.dump(value, file, indent=1)


if __name__ == "__main__":
    main()
