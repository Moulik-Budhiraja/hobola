"use client";

import { keepPreviousData } from "@tanstack/react-query";
import { AlignLeft, Search as SearchIcon } from "lucide-react";
import Link from "next/link";
import { usePathname, useRouter } from "next/navigation";
import {
  createContext,
  useCallback,
  useContext,
  useEffect,
  useMemo,
  useRef,
  useState,
} from "react";

import { api, type RouterOutputs } from "~/trpc/react";

import { lastTalked, time } from "./format";
import { matchRanges, queryWords } from "./match";
import { Page } from "./Page";
import { Icon, NoteAvatar } from "./ui";
import { useViewer } from "./Viewer";

// Search like the Mac's: a field in the sidebar, and results in place of the
// page as you type. The arrow keys move through them and Return opens one.

type Results = RouterOutputs["notes"]["search"];

type Search = {
  query: string;
  setQuery: (query: string) => void;
  /** True while there's something in the field, when results show instead of the page. */
  searching: boolean;
  /** Undefined until the first answer comes back. */
  results: Results | undefined;
  /** The search couldn't be made, and there are no results to show in its place. */
  failed: boolean;
  retry: () => void;
  /** The words to mark in the results. */
  words: string[];
  /** Where each result opens, in the order shown. */
  rows: string[];
  /** The row the arrow keys are on. */
  selection: number;
  move: (step: number) => void;
  /** Called as a result opens, so Back returns to the results. */
  opened: (href: string) => void;
  openSelected: () => void;
};

const SearchContext = createContext<Search | null>(null);

export function useSearch() {
  const search = useContext(SearchContext);
  if (!search) throw new Error("useSearch outside SearchProvider");
  return search;
}

/** Where a line found in a transcript opens: its note, scrolled to the line. */
function lineHref(noteId: string, start: string) {
  return `/notes/${noteId}?at=${encodeURIComponent(start)}`;
}

export function SearchProvider({ children }: { children: React.ReactNode }) {
  const router = useRouter();
  const pathname = usePathname();
  const [query, setQuery] = useState("");
  // What the server was last asked, a moment behind the typing.
  const [asked, setAsked] = useState("");
  const [selection, setSelection] = useState(0);
  useEffect(() => {
    const timer = setTimeout(() => setAsked(query.trim()), 120);
    return () => clearTimeout(timer);
  }, [query]);
  const searching = query.trim() !== "";
  const found = api.notes.search.useQuery(
    { query: asked },
    { enabled: asked !== "", placeholderData: keepPreviousData },
  );
  const results = searching && asked !== "" ? found.data : undefined;
  const failed = searching && asked !== "" && found.isError && !results;
  const refetch = found.refetch;
  const retry = useCallback(() => void refetch(), [refetch]);
  const rows = useMemo(
    () =>
      results
        ? [
            ...results.notes.map((note) => `/notes/${note.id}`),
            ...results.said.flatMap((group) =>
              group.lines.map((line) => lineHref(group.note.id, line.start)),
            ),
          ]
        : [],
    [results],
  );
  const words = useMemo(() => queryWords(query), [query]);

  // The search a result was opened from, to return to with Back.
  const saved = useRef<{ query: string; from: string; to: string } | null>(
    null,
  );
  const current = useRef(pathname);
  useEffect(() => {
    const restore = () => {
      const last = saved.current;
      if (
        last?.to === current.current &&
        window.location.pathname === last.from
      ) {
        saved.current = null;
        setQuery(last.query);
        setAsked(last.query.trim());
      }
    };
    window.addEventListener("popstate", restore);
    return () => window.removeEventListener("popstate", restore);
  }, []);
  useEffect(() => {
    current.current = pathname;
  }, [pathname]);

  // ⌘K or Ctrl-K goes to whichever search field is showing.
  useEffect(() => {
    const focus = (event: KeyboardEvent) => {
      if (event.key.toLowerCase() !== "k") return;
      if (!(event.metaKey || event.ctrlKey) || event.altKey) return;
      const field = [
        ...document.querySelectorAll<HTMLInputElement>("input[data-search]"),
      ].find((input) => input.offsetParent !== null);
      if (!field) return;
      event.preventDefault();
      field.focus();
      field.select();
    };
    document.addEventListener("keydown", focus);
    return () => document.removeEventListener("keydown", focus);
  }, []);

  const change = useCallback((value: string) => {
    setQuery(value);
    setSelection(0);
  }, []);
  const opened = useCallback(
    (href: string) => {
      if (query.trim() !== "") {
        saved.current = {
          query,
          from: window.location.pathname,
          to: href.split("?")[0]!,
        };
      }
      setQuery("");
      setSelection(0);
    },
    [query],
  );
  const value: Search = {
    query,
    setQuery: change,
    searching,
    results,
    failed,
    retry,
    words,
    rows,
    selection: Math.min(selection, Math.max(rows.length - 1, 0)),
    move: (step) =>
      setSelection((at) =>
        Math.min(Math.max(at + step, 0), Math.max(rows.length - 1, 0)),
      ),
    opened,
    openSelected: () => {
      const href = rows[Math.min(selection, rows.length - 1)];
      if (!href) return;
      opened(href);
      router.push(href);
    },
  };
  return (
    <SearchContext.Provider value={value}>{children}</SearchContext.Provider>
  );
}

/** The field: a magnifier, "Search" and the shortcut, like the Mac's. */
export function SearchField({ className = "h-7" }: { className?: string }) {
  const search = useSearch();
  const [shortcut, setShortcut] = useState("⌘K");
  useEffect(() => {
    if (!/Mac|iPhone|iPad/.test(navigator.platform)) setShortcut("Ctrl K");
  }, []);
  return (
    <label
      className={`bg-fill flex items-center gap-1.5 rounded-[7px] px-2 ${className}`}
    >
      <Icon icon={SearchIcon} size={13} className="text-text-3 shrink-0" />
      <input
        data-search
        type="text"
        value={search.query}
        placeholder="Search"
        aria-label="Search"
        autoComplete="off"
        autoCorrect="off"
        spellCheck={false}
        enterKeyHint="search"
        onChange={(event) => search.setQuery(event.target.value)}
        onKeyDown={(event) => {
          if (event.key === "Escape") {
            search.setQuery("");
            event.currentTarget.blur();
          } else if (event.key === "ArrowDown") {
            event.preventDefault();
            search.move(1);
          } else if (event.key === "ArrowUp") {
            event.preventDefault();
            search.move(-1);
          } else if (event.key === "Enter") {
            event.preventDefault();
            search.openSelected();
            event.currentTarget.blur();
          }
        }}
        // 16 px on a phone, where Safari zooms in on anything smaller.
        className="placeholder:text-text-2 min-w-0 flex-1 bg-transparent outline-none max-md:text-[16px]"
      />
      {search.query === "" && (
        <span className="text-text-3 shrink-0 text-[11px] max-md:hidden">
          {shortcut}
        </span>
      )}
    </label>
  );
}

/** Text with the words that match the search marked. */
export function Highlight({ text, words }: { text: string; words: string[] }) {
  const parts: React.ReactNode[] = [];
  let at = 0;
  for (const [start, end] of matchRanges(text, words)) {
    if (start > at) parts.push(text.slice(at, start));
    parts.push(
      <mark key={start} className="bg-accent/18 rounded-[3px] text-inherit">
        {text.slice(start, end)}
      </mark>,
    );
    at = end;
  }
  parts.push(text.slice(at));
  return <>{parts}</>;
}

/** The page and, over it while there's a search, the results. */
export function SearchSwitch({ children }: { children: React.ReactNode }) {
  const { searching } = useSearch();
  return (
    <>
      <div
        hidden={searching}
        className="min-h-0 min-w-0 flex-1 overflow-y-auto print:overflow-visible"
      >
        {children}
      </div>
      {searching && (
        <div className="min-h-0 min-w-0 flex-1 overflow-y-auto">
          <SearchResults />
        </div>
      )}
    </>
  );
}

const rowClass = (selected: boolean) =>
  `flex items-start gap-3 rounded-lg px-2 py-2 ${selected ? "bg-selection" : "hover:bg-fill"}`;

/** Notes that match, then what was said, by note. */
function SearchResults() {
  const viewer = useViewer();
  const { results, failed, retry, words, selection, opened } = useSearch();
  useEffect(() => {
    document
      .querySelector(`[data-result="${selection}"]`)
      ?.scrollIntoView({ block: "nearest" });
  }, [selection]);

  if (failed) {
    return (
      <Page>
        <p className="text-text-2 flex items-center gap-2 px-2 pt-4">
          Couldn&apos;t search
          <button
            type="button"
            onClick={retry}
            className="text-accent-text hover:bg-fill flex h-7 items-center rounded-md px-2"
          >
            Try Again
          </button>
        </p>
      </Page>
    );
  }
  if (!results || (results.notes.length === 0 && results.said.length === 0)) {
    return (
      <Page>
        <p className="text-text-2 px-2 pt-4">
          {results ? "No results" : "Searching…"}
        </p>
      </Page>
    );
  }
  let row = results.notes.length;
  return (
    <Page>
      <div className="flex flex-col gap-7 pt-4">
        {results.notes.length > 0 && (
          <section className="flex flex-col gap-1">
            <h2 className="text-text-2 px-2 pb-1 font-semibold">Notes</h2>
            {results.notes.map((note, index) => (
              <Link
                key={note.id}
                href={`/notes/${note.id}`}
                data-result={index}
                onClick={() => opened(`/notes/${note.id}`)}
                className={rowClass(selection === index)}
              >
                <span className="pt-0.5">
                  <NoteAvatar faces={note.faces} fallback={AlignLeft} />
                </span>
                <span className="min-w-0 flex-1">
                  <span className="block truncate font-semibold">
                    <Highlight text={note.title} words={words} />
                  </span>
                  {note.snippet ? (
                    <span className="text-text/75 line-clamp-2">
                      <Highlight text={note.snippet} words={words} />
                    </span>
                  ) : (
                    <span className="text-text-2 block truncate text-[12px]">
                      <Highlight
                        text={
                          note.people.length > 0
                            ? note.people.join(", ")
                            : note.ownerId === viewer.id
                              ? "Me"
                              : (note.ownerName ?? "")
                        }
                        words={words}
                      />
                    </span>
                  )}
                </span>
                <span className="text-text-2 shrink-0 tabular-nums">
                  {lastTalked(new Date(note.startedAt))}
                </span>
              </Link>
            ))}
          </section>
        )}
        {results.said.length > 0 && (
          <section className="flex flex-col gap-1">
            <h2 className="text-text-2 px-2 pb-1 font-semibold">Said</h2>
            {results.said.map((group, groupIndex) => (
              <div
                key={group.note.id}
                className={`flex flex-col gap-1 ${groupIndex > 0 ? "mt-3" : ""}`}
              >
                <Link
                  href={`/notes/${group.note.id}`}
                  onClick={() => opened(`/notes/${group.note.id}`)}
                  className="flex h-6 items-center gap-1.5 px-2 text-[12px]"
                >
                  <span className="truncate font-semibold">
                    {group.note.title}
                  </span>
                  <span className="text-text-2 shrink-0">
                    · {lastTalked(new Date(group.note.startedAt))}
                    {group.more > 0 && ` · ${group.more} more`}
                  </span>
                </Link>
                {group.lines.map((line, lineIndex) => {
                  const index = row++;
                  const href = lineHref(group.note.id, line.start);
                  const slot = group.note.faces.find(
                    (face) => face.name === line.speaker,
                  )?.slot;
                  return (
                    <Link
                      key={lineIndex}
                      href={href}
                      data-result={index}
                      onClick={() => opened(href)}
                      className={rowClass(selection === index)}
                    >
                      <span
                        className="w-15 shrink-0 truncate pt-px text-[12px] font-semibold"
                        style={{
                          color: slot
                            ? `var(--person-${slot})`
                            : "var(--text-2)",
                        }}
                      >
                        {line.speaker ?? "Unknown"}
                      </span>
                      <span className="line-clamp-3 min-w-0 flex-1">
                        <Highlight text={line.text} words={words} />
                      </span>
                      <span className="text-text-2 shrink-0 tabular-nums">
                        {time(new Date(line.start))}
                      </span>
                    </Link>
                  );
                })}
              </div>
            ))}
          </section>
        )}
      </div>
    </Page>
  );
}
