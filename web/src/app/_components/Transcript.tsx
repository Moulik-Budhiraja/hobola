import type { TranscriptConversation } from "~/server/db/schema";
import type { Person } from "~/server/library";

import { minutes, personHue } from "./format";
import { When } from "./When";

/** The element ID of the line a search result opened. */
export const focusedLine = "said";

/** Every conversation in the note, each person's run of lines under their name. */
export function Transcript({
  conversations,
  people,
  focus,
}: {
  conversations: TranscriptConversation[];
  people: Person[];
  /** When a line started, to mark the first one that started then. */
  focus?: string | null;
}) {
  const focused = focus
    ? conversations.flatMap((c) => c.lines).find((l) => l.start === focus)
    : undefined;
  return (
    <div className="flex flex-col gap-8">
      {conversations.map((conversation) => {
        const runs: {
          speaker: string | null;
          lines: TranscriptConversation["lines"];
        }[] = [];
        for (const line of conversation.lines) {
          const last = runs.at(-1);
          if (last?.speaker === line.speaker && last) last.lines.push(line);
          else runs.push({ speaker: line.speaker, lines: [line] });
        }
        const length =
          (new Date(conversation.end).getTime() -
            new Date(conversation.start).getTime()) /
          1000;
        return (
          <section key={conversation.start} className="flex flex-col gap-3">
            <h3 className="text-text-2 text-[12px] font-semibold">
              <When
                date={conversation.start}
                style="dayAndTime"
                after={` · ${minutes(Math.max(length, 60))}`}
              />
            </h3>
            {runs.map((run, index) => {
              const person = people.find((p) => p.handle === run.speaker);
              const color =
                !person || person.isOwner || !person.handle.startsWith("S")
                  ? "var(--text-2)"
                  : personHue(person.handle);
              return (
                <div
                  key={index}
                  className="flex flex-col gap-0.5 print:break-inside-avoid"
                >
                  <div className="flex items-baseline justify-between gap-3">
                    <span
                      className="text-[12px] font-semibold"
                      style={{ color }}
                    >
                      {person?.name ?? "Unknown"}
                    </span>
                    {/* When this person started talking, in the reader's time. */}
                    <When
                      date={run.lines[0]!.start}
                      style="time"
                      className="text-text-3 shrink-0 text-[11px] tabular-nums"
                    />
                  </div>
                  {run.lines.map((line, i) => (
                    <p
                      key={i}
                      id={line === focused ? focusedLine : undefined}
                      className={`text-[13px] leading-[1.55] select-text ${line.aside ? "text-text-2" : ""} ${line === focused ? "bg-accent/18 -mx-1.5 rounded-md px-1.5 print:bg-transparent" : ""}`}
                    >
                      {line.text}
                    </p>
                  ))}
                </div>
              );
            })}
          </section>
        );
      })}
    </div>
  );
}
