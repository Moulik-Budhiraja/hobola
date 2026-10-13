import Markdown from "react-markdown";
import remarkGfm from "remark-gfm";

import type { Person } from "~/server/library";

/**
 * The note writer's Markdown. `@S2` handles become the person's name: their
 * account's name once linked, otherwise what the owner called them.
 */
export function NoteBody({ body, people }: { body: string; people: Person[] }) {
  const text = body.replace(
    /@(S\d+|U-[0-9a-f]{4})/g,
    (_match, handle: string) => {
      const person = people.find((p) => p.handle === handle);
      if (!person) return "someone";
      return `[${person.name.replace(/[[\]]/g, "")}](#person-${handle})`;
    },
  );
  return (
    <div className="note-body select-text">
      <Markdown
        remarkPlugins={[remarkGfm]}
        components={{
          a: ({ href, children }) => {
            if (href?.startsWith("#person-")) {
              const person = people.find((p) => `#person-${p.handle}` === href);
              return (
                <span
                  className={
                    person?.memberId
                      ? ""
                      : "underline decoration-dotted decoration-1 underline-offset-4"
                  }
                  title={
                    person && !person.memberId
                      ? `Not linked to an account`
                      : undefined
                  }
                >
                  {children}
                </span>
              );
            }
            return <a href={href}>{children}</a>;
          },
          img: () => null,
        }}
      >
        {text}
      </Markdown>
    </div>
  );
}
