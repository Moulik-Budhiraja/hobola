"use client";

import Link from "next/link";
import { useEffect, useState } from "react";

import type { NoteListItem } from "~/server/library";

import { day, duration, time } from "./format";

/** Notes grouped by the day they started, newest first. */
export function NoteList({
  notes,
  showOwner = true,
}: {
  notes: NoteListItem[];
  showOwner?: boolean;
}) {
  const [groups, setGroups] = useState<[string, NoteListItem[]][] | null>(null);
  // Days depend on the reader's timezone, so grouping waits for the browser.
  useEffect(() => {
    const map = new Map<string, NoteListItem[]>();
    for (const note of notes) {
      const key = day(new Date(note.startedAt));
      map.set(key, [...(map.get(key) ?? []), note]);
    }
    setGroups([...map.entries()]);
  }, [notes]);

  if (notes.length === 0) return <p className="text-text-2">No notes yet</p>;
  if (!groups) return null;
  return (
    <div className="flex flex-col gap-6">
      {groups.map(([label, items]) => (
        <section key={label}>
          <h2 className="text-text-3 mb-1 text-[11px] font-semibold">
            {label}
          </h2>
          <ul>
            {items.map((note) => (
              <li
                key={note.id}
                className="border-line border-b last:border-b-0"
              >
                <Link
                  href={`/notes/${note.id}`}
                  className="hover:bg-fill -mx-2 flex items-baseline gap-4 rounded-md px-2 py-2.5"
                >
                  <span className="min-w-0 flex-1">
                    <span className="block truncate text-[14px] font-medium">
                      {note.title}
                    </span>
                    <span className="text-text-2 block truncate">
                      {[
                        showOwner ? note.ownerName : null,
                        note.people.join(", "),
                      ]
                        .filter(Boolean)
                        .join(" · ")}
                    </span>
                  </span>
                  <span className="text-text-2 shrink-0 tabular-nums">
                    {time(new Date(note.startedAt))} ·{" "}
                    {duration(note.durationSeconds)}
                  </span>
                </Link>
              </li>
            ))}
          </ul>
        </section>
      ))}
    </div>
  );
}
