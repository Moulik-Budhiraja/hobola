// Checks `notes.search` against a seeded server: that nobody finds a note
// they can't see (someone else's private note, a restricted folder they're
// not in, a folder inside one, a space they're not in), in the notes or in
// what was said, and that the results have the shape the iPhone expects.
// `bun scripts/test-search.ts`
import { check, finish, mutate, query, withServer } from "./harness";

type Item = { id: string; title: string; startedAt: string; people: string[] };
type Results = {
  notes: (Item & { snippet: string | null })[];
  said: {
    note: Item;
    lines: { speaker: string | null; start: string; text: string }[];
    more: number;
  }[];
};

await withServer(async ({ base, seeded }) => {
  const { ana, ben, cara, dan } = seeded.users;
  const search = async (token: string | null, text: string) =>
    query<Results>(base, token, "notes.search", { query: text });
  const ids = (results: Results) => [
    ...new Set([
      ...results.notes.map((n) => n.id),
      ...results.said.map((s) => s.note.id),
    ]),
  ];
  const nothing = (results: Results) =>
    results.notes.length === 0 && results.said.length === 0;

  console.log("Notes nobody else may find");
  // Each of these words is in one note's title, body and transcript.
  const hidden = [
    ["quokka", "Ben's private note", "ben-private", [ben], [ana, cara, dan]],
    [
      "axolotl",
      "a note in restricted Hiring",
      "hiring",
      [ben, cara],
      [ana, dan],
    ],
    [
      "narwhal",
      "a note in a folder inside restricted Hiring",
      "offers",
      [ben, cara],
      [ana, dan],
    ],
    ["ocelot", "a note in the Board space", "board", [ben, cara], [ana, dan]],
    [
      "capybara",
      "a note in restricted Finance",
      "finance",
      [ana, ben],
      [cara, dan],
    ],
    [
      "periwinkle",
      "Ana's private note",
      "ana-private",
      [ana],
      [ben, cara, dan],
    ],
  ] as const;
  for (const [word, what, key, allowed, denied] of hidden) {
    const id = seeded.notes[key]!;
    for (const user of denied) {
      const { data } = await search(user.token, word);
      check(`${user.name} can't find ${what}`, nothing(data), data);
      // Nor by a word of its title or as a prefix.
      const prefix = await search(user.token, word.slice(0, 4));
      check(
        `${user.name} can't find ${what} by the start of the word`,
        !ids(prefix.data).includes(id),
      );
      const read = await query(base, user.token, "notes.get", { id });
      check(`${user.name} can't open it either`, read.code === "NOT_FOUND");
    }
    for (const user of allowed) {
      const { data } = await search(user.token, word);
      check(
        `${user.name} finds ${what} in notes and in what was said`,
        data.notes.some((n) => n.id === id) &&
          data.said.some((s) => s.note.id === id),
        data,
      );
    }
  }

  console.log("Everything found is something the person can open");
  for (const user of [ana, ben, cara, dan]) {
    // Words that are in many notes, a few of them hidden from each person.
    const found = new Set<string>();
    for (const word of ["budget", "launch", "the", "offer", "board", "a"]) {
      for (const id of ids((await search(user.token, word)).data))
        found.add(id);
    }
    const list = await query<Item[]>(base, user.token, "notes.list", {
      kind: "recent",
    });
    const visible = new Set(list.data.map((n) => n.id));
    check(
      `${user.name}: ${found.size} found, all in their ${visible.size} notes`,
      [...found].every((id) => visible.has(id)),
      [...found].filter((id) => !visible.has(id)),
    );
  }
  check(
    "Dan, in no space, finds nothing at all",
    nothing((await search(dan.token, "the")).data),
  );

  console.log("Access that changes");
  const finance = seeded.folders.finance;
  await mutate(base, ben.token, "folders.setAccess", {
    id: finance,
    restricted: true,
    memberIds: [ben.id],
  });
  check(
    "Ana stops finding Finance's note once she's taken out of the folder",
    nothing((await search(ana.token, "capybara")).data),
  );
  await mutate(base, ben.token, "folders.setAccess", {
    id: finance,
    restricted: true,
    memberIds: [ben.id, ana.id],
  });
  check(
    "and finds it again when she's put back",
    ids((await search(ana.token, "capybara")).data).includes(
      seeded.notes.finance!,
    ),
  );

  console.log("Signing in");
  const signedOut = await search(null, "budget");
  check("No token, no search", signedOut.code === "UNAUTHORIZED", signedOut);
  const wrong = await search("not-a-token", "budget");
  check("A wrong token, no search", wrong.code === "UNAUTHORIZED");

  console.log("Matching");
  const weekly = seeded.notes.weekly!;
  const budget = (await search(ana.token, "budget")).data;
  const group = budget.said.find((s) => s.note.id === weekly);
  check(
    "Said has three lines of a note and counts the rest",
    group?.lines.length === 3 && group.more === 2,
    group,
  );
  check(
    "Its lines name who spoke, when, and have the word",
    !!group &&
      group.lines.every(
        (l) =>
          /budget/i.test(l.text) &&
          !Number.isNaN(new Date(l.start).getTime()) &&
          l.start.endsWith("Z"),
      ) &&
      group.lines[0]!.speaker === "Ana",
    group?.lines,
  );
  check(
    "At most 20 notes, 10 notes of lines and 3 lines each",
    budget.notes.length <= 20 &&
      budget.said.length <= 10 &&
      budget.said.every((s) => s.lines.length <= 3 && s.more >= 0),
  );
  const note = budget.notes.find((n) => n.id === weekly);
  check(
    "A note's snippet is plain text around the word, with names for handles",
    !!note?.snippet &&
      /budget/.test(note.snippet) &&
      !/[@#*]|\]\(/.test(note.snippet) &&
      note.snippet.includes("Ana owns the budget"),
    note?.snippet,
  );
  check(
    "A row is a list row: people, owner, when",
    !!note &&
      Array.isArray(note.people) &&
      !Number.isNaN(new Date(note.startedAt).getTime()),
  );
  const title = (await search(ana.token, "weekly")).data;
  check(
    "A title match comes first and has no snippet",
    title.notes[0]?.id === weekly && title.notes[0].snippet === null,
    title.notes,
  );
  const cased = (await search(ana.token, "WEEKLY Sync")).data;
  check("Case doesn't matter", cased.notes[0]?.id === weekly);
  const typing = (await search(ana.token, "budget rev")).data;
  check(
    "The word being typed matches the start of a word",
    typing.said.some(
      (s) => s.note.id === weekly && s.lines.some((l) => /review/.test(l.text)),
    ),
    typing.said,
  );
  const inside = (await search(ana.token, "udget")).data;
  check("The middle of a word doesn't match", nothing(inside), inside);
  const both = (await search(ana.token, "budget periwinkle")).data;
  check(
    "With no note having every word, notes with some are shown, and no lines",
    both.notes.length > 1 && both.said.length === 0,
    both,
  );
  const every = (await search(ana.token, "launch checklist")).data;
  check(
    "When a note has every word, only those are shown",
    every.notes.length === 1 && every.notes[0]!.id === weekly,
    every.notes.map((n) => n.title),
  );
  const person = (await search(cara.token, "priya")).data;
  check(
    "Someone in a note finds it by their name",
    person.notes.some((n) => n.id === weekly),
  );
  const blank = (await search(ana.token, "  ?! ")).data;
  check("No words, no results", nothing(blank));
});
finish();
