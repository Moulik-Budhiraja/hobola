//! The read commands, answered from the index. Output matches what the app's
//! own `hobola` command printed.

use std::cell::OnceCell;
use std::collections::HashMap;
use std::path::PathBuf;

use rusqlite::{Connection, OptionalExtension};
use serde::Deserialize;

use crate::text::{self, flatten};
use crate::time;
use crate::Failure;

type Sql<T> = rusqlite::Result<T>;

fn fail(e: rusqlite::Error) -> Failure {
    crate::index::sql_failure("read the index", e)
}

// MARK: - Speakers

pub struct Profile {
    number: Option<i64>,
    name: Option<String>,
    me: bool,
    merged: Option<String>,
    discarded: bool,
    last_seen: f64,
}

/// `S2` and a name, `U-3f2a` for a voice without a number, or no handle for nobody.
#[derive(Clone, PartialEq)]
pub struct Speaker {
    pub handle: Option<String>,
    pub name: String,
    pub me: bool,
}

/// Speaker names from `speakers.json`, following merges.
pub struct Speakers {
    profiles: HashMap<String, Profile>,
    /// Number to profile, preferring one that wasn't merged away.
    by_number: HashMap<i64, String>,
}

impl Speakers {
    pub fn load(db: &Connection) -> Sql<Speakers> {
        let mut profiles = HashMap::new();
        let mut by_number: HashMap<i64, (String, bool)> = HashMap::new();
        let mut statement =
            db.prepare_cached("SELECT id, number, name, me, merged, discarded, last_seen FROM speaker")?;
        let mut rows = statement.query([])?;
        while let Some(r) = rows.next()? {
            let id: String = r.get(0)?;
            let p = Profile {
                number: r.get(1)?,
                name: r.get(2)?,
                me: r.get(3)?,
                merged: r.get(4)?,
                discarded: r.get(5)?,
                last_seen: r.get(6)?,
            };
            if let Some(n) = p.number {
                let current = p.merged.is_none();
                if by_number.get(&n).is_none_or(|(_, was)| !was && current) {
                    by_number.insert(n, (id.clone(), current));
                }
            }
            profiles.insert(id, p);
        }
        Ok(Speakers { profiles, by_number: by_number.into_iter().map(|(n, (id, _))| (n, id)).collect() })
    }

    /// The profile an ID belongs to now, or None for nobody or a discarded voice.
    fn resolve<'a>(&'a self, id: Option<&'a str>) -> Option<(&'a str, &'a Profile)> {
        let mut id = id?;
        let mut current = self.profiles.get(id)?;
        let mut hops = 0;
        while let Some(next) = current.merged.as_deref() {
            if hops >= 20 {
                break;
            }
            let profile = self.profiles.get(next)?;
            id = next;
            current = profile;
            hops += 1;
        }
        (!current.discarded).then_some((id, current))
    }

    pub fn speaker(&self, id: Option<&str>) -> Speaker {
        let Some((id, profile)) = self.resolve(id) else {
            return Speaker { handle: None, name: "?".into(), me: false };
        };
        let Some(number) = profile.number else {
            return Speaker {
                handle: Some(format!("U-{}", id[..4.min(id.len())].to_lowercase())),
                name: "Unknown voice".into(),
                me: false,
            };
        };
        let name = profile.name.clone().filter(|n| !n.is_empty()).unwrap_or_else(|| {
            if profile.me {
                "Me".into()
            } else {
                format!("Speaker {}", number)
            }
        });
        Speaker { handle: Some(format!("S{}", number)), name, me: profile.me }
    }

    /// `[S2 Jeffrey]`, `[S1 Moulik (me)]`, `[U-3f2a Unknown voice]` or `[?]`.
    pub fn tag(&self, id: Option<&str>) -> String {
        let s = self.speaker(id);
        match s.handle {
            None => "[?]".into(),
            Some(handle) => format!("[{} {}{}]", handle, s.name, if s.me { " (me)" } else { "" }),
        }
    }

    /// The name `@S2` stands for in a note on this Mac.
    pub fn name_for_handle(&self, handle: &str) -> String {
        let number = handle.strip_prefix('S').and_then(|n| n.parse::<i64>().ok());
        match number.and_then(|n| self.by_number.get(&n)) {
            Some(id) => self.speaker(Some(id)).name,
            None => "Unknown voice".into(),
        }
    }

    /// Named, numbered speakers that weren't merged or discarded.
    fn everyone(&self) -> Vec<(&str, &Profile)> {
        let mut out: Vec<(&str, &Profile)> = self
            .profiles
            .iter()
            .filter(|(_, p)| p.merged.is_none() && p.number.is_some() && !p.discarded)
            .map(|(id, p)| (id.as_str(), p))
            .collect();
        out.sort_by(|a, b| b.1.last_seen.total_cmp(&a.1.last_seen).then(a.1.number.cmp(&b.1.number)));
        out
    }
}

// MARK: - Workspace notes

#[derive(Deserialize, Clone)]
#[serde(rename_all = "camelCase")]
pub struct Person {
    pub handle: String,
    pub name: String,
    pub is_owner: bool,
    pub member_id: Option<String>,
    pub full_name: Option<String>,
}

impl Person {
    pub fn parse_all(json: &str) -> Vec<Person> {
        serde_json::from_str::<Vec<serde_json::Value>>(json)
            .map(|values| values.into_iter().filter_map(|v| serde_json::from_value(v).ok()).collect())
            .unwrap_or_default()
    }
}

/// A workspace note's body as people read it.
pub fn resolve_shared(body: &str, people: &[Person], link: impl Fn(&str) -> String) -> String {
    text::resolve_shared(
        body,
        |handle| {
            people.iter().find(|p| p.handle == handle).map(|p| p.name.clone()).unwrap_or_else(|| "Unknown voice".into())
        },
        link,
    )
}

/// `W-1a2b3c4d`.
pub fn short_id(id: &str) -> String {
    let compact: String = id.chars().filter(|&c| c != '-').take(8).collect();
    format!("W-{}", compact.to_lowercase())
}

struct Shared {
    id: String,
    title: String,
    owner_id: String,
    owner_name: String,
    space_id: Option<String>,
    space_name: Option<String>,
    folder_id: Option<String>,
    start: f64,
    end: f64,
    people_json: String,
    people: OnceCell<Vec<Person>>,
}

impl Shared {
    fn people(&self) -> &[Person] {
        self.people.get_or_init(|| Person::parse_all(&self.people_json))
    }
}

struct Topic {
    id: i64,
    title: String,
    description: String,
    continues: Option<i64>,
    closed: bool,
    first: f64,
    last: f64,
}

#[derive(Deserialize)]
struct Me {
    user: User,
    #[serde(default)]
    spaces: Vec<Space>,
}

#[derive(Deserialize)]
struct User {
    id: String,
}

#[derive(Deserialize)]
struct Space {
    id: String,
    name: String,
    #[serde(default)]
    folders: Vec<Folder>,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct Folder {
    id: String,
    name: String,
    parent_id: Option<String>,
}

impl Space {
    /// `Acme / Hobola / Design`.
    fn path(&self, folder: Option<&str>) -> String {
        let mut names: Vec<&str> = Vec::new();
        let mut next = folder;
        while let Some(id) = next {
            let Some(f) = self.folders.iter().find(|f| f.id == id) else { break };
            if names.len() >= 64 {
                break;
            }
            names.insert(0, &f.name);
            next = f.parent_id.as_deref();
        }
        std::iter::once(self.name.as_str()).chain(names).collect::<Vec<_>>().join(" / ")
    }
}

#[derive(Clone, Copy)]
pub enum Item {
    Topic(usize),
    Shared(usize),
}

// MARK: - Library

pub struct Library<'a> {
    db: &'a Connection,
    data: PathBuf,
    topics: Vec<Topic>,
    topic_at: HashMap<i64, usize>,
    note_titles: HashMap<i64, String>,
    speakers: Speakers,
    workspace: Vec<Shared>,
    me: OnceCell<Option<Me>>,
    /// Raw speaker IDs in each topic, with their turns.
    topic_speakers: OnceCell<HashMap<i64, Vec<(String, i64)>>>,
}

pub struct Filter {
    person: Option<Speaker>,
    since: Option<f64>,
    until: Option<f64>,
}

impl<'a> Library<'a> {
    pub fn load(db: &'a Connection, data: PathBuf) -> Result<Library<'a>, Failure> {
        Self::read(db, data).map_err(fail)?.ok_or_else(|| {
            Failure(format!(
                "Hobola has no notes yet. It keeps them in {}, and keeps the workspace's notes there once you sign in.",
                data_path(&crate::data_dir())
            ))
        })
    }

    fn read(db: &'a Connection, data: PathBuf) -> Sql<Option<Library<'a>>> {
        let has_topics: bool =
            db.query_row("SELECT value FROM meta WHERE key = 'topics'", [], |r| r.get(0)).optional()?.unwrap_or(false);
        let mut topics = Vec::new();
        {
            let mut statement = db.prepare_cached(
                "SELECT id, title, description, continues, closed, first, last FROM topic ORDER BY id",
            )?;
            let mut rows = statement.query([])?;
            while let Some(r) = rows.next()? {
                topics.push(Topic {
                    id: r.get(0)?,
                    title: r.get(1)?,
                    description: r.get(2)?,
                    continues: r.get(3)?,
                    closed: r.get(4)?,
                    first: r.get(5)?,
                    last: r.get(6)?,
                });
            }
        }
        let topic_at = topics.iter().enumerate().map(|(i, t)| (t.id, i)).collect();
        let note_titles = db
            .prepare_cached("SELECT topic, title FROM note")?
            .query_map([], |r| Ok((r.get(0)?, r.get(1)?)))?
            .collect::<Sql<_>>()?;
        let mut workspace = Vec::new();
        {
            let mut statement = db.prepare_cached(
                "SELECT id, title, owner_id, owner_name, space_id, space_name, folder_id, started, duration, people
                 FROM wnote WHERE own_topic IS NULL ORDER BY started, id",
            )?;
            let mut rows = statement.query([])?;
            while let Some(r) = rows.next()? {
                let start: f64 = r.get(7)?;
                let duration: i64 = r.get(8)?;
                workspace.push(Shared {
                    id: r.get(0)?,
                    title: r.get(1)?,
                    owner_id: r.get(2)?,
                    owner_name: r.get(3)?,
                    space_id: r.get(4)?,
                    space_name: r.get(5)?,
                    folder_id: r.get(6)?,
                    start,
                    end: start + duration as f64,
                    people_json: r.get(9)?,
                    people: OnceCell::new(),
                });
            }
        }
        if !has_topics && workspace.is_empty() {
            return Ok(None);
        }
        Ok(Some(Library {
            db,
            data,
            topics,
            topic_at,
            note_titles,
            speakers: Speakers::load(db)?,
            workspace,
            me: OnceCell::new(),
            topic_speakers: OnceCell::new(),
        }))
    }

    fn items(&self) -> impl Iterator<Item = Item> + '_ {
        (0..self.topics.len()).map(Item::Topic).chain((0..self.workspace.len()).map(Item::Shared))
    }

    fn start(&self, item: Item) -> f64 {
        match item {
            Item::Topic(i) => self.topics[i].first,
            Item::Shared(i) => self.workspace[i].start,
        }
    }

    fn end(&self, item: Item) -> f64 {
        match item {
            Item::Topic(i) => self.topics[i].last,
            Item::Shared(i) => self.workspace[i].end,
        }
    }

    fn me(&self) -> Option<&Me> {
        self.me
            .get_or_init(|| {
                let data = std::fs::read(self.data.join("Workspace/me.json")).ok()?;
                serde_json::from_slice(&data).ok()
            })
            .as_ref()
    }

    fn my_id(&self) -> Option<&str> {
        self.me().map(|m| m.user.id.as_str())
    }

    // MARK: Commands

    pub fn search_notes(&self, query: &str, filter: &Filter, limit: usize) -> Result<String, Failure> {
        let (query_used, rows) = search(self.db, query, |db, q| {
            let mut statement = db.prepare_cached(
                "SELECT d.id, d.topic, d.wnote FROM doc_fts f JOIN doc d ON d.id = f.rowid WHERE doc_fts MATCH ?1 ORDER BY f.rank",
            )?;
            let rows = statement.query_map([q], |r| {
                Ok((r.get::<_, i64>(0)?, r.get::<_, Option<i64>>(1)?, r.get::<_, Option<String>>(2)?))
            })?;
            rows.collect::<Sql<Vec<_>>>()
        })?;
        let mut hits = Vec::new();
        for (doc, topic, wnote) in rows {
            let item = match (topic, wnote) {
                (Some(t), _) => self.topic_at.get(&t).map(|&i| Item::Topic(i)),
                (_, Some(w)) => self.workspace.iter().position(|n| n.id == w).map(Item::Shared),
                _ => None,
            };
            let Some(item) = item.filter(|&item| self.matches(item, filter)) else { continue };
            hits.push((item, doc));
            if hits.len() == limit {
                break;
            }
        }
        if hits.is_empty() {
            return Ok(format!(
                "No notes match \"{}\". Try other words, or search what was said with --transcripts.",
                query
            ));
        }
        let wanted: Vec<i64> = hits.iter().map(|h| h.1).collect();
        let snippets = snippets(self.db, "doc_fts", &query_used, &wanted).map_err(fail)?;
        let out: Vec<String> = hits
            .into_iter()
            .map(|(item, doc)| {
                let snippet = snippets.get(&doc).map_or("", String::as_str);
                format!("{}\n  {}\n  {}", self.heading(item), self.link(item), flatten(snippet))
            })
            .collect();
        Ok(out.join("\n\n"))
    }

    pub fn search_transcripts(&self, query: &str, filter: &Filter, limit: usize) -> Result<String, Failure> {
        struct Hit {
            said: i64,
            label: i64,
            speaker: Option<String>,
            start: f64,
            aside: bool,
        }
        // A turn here carries its line's topic and number; a workspace line its own.
        let (query_used, rows) = search(self.db, query, |db, q| {
            let mut statement = db.prepare_cached(
                "SELECT s.id, coalesce(g.label, s.seq), s.speaker, coalesce(g.start, s.start), coalesce(g.aside, s.aside),
                        g.topic, s.wnote
                 FROM said_fts f JOIN said s ON s.id = f.rowid LEFT JOIN segment g ON g.id = s.segment
                 WHERE said_fts MATCH ?1 AND (g.topic IS NOT NULL OR s.wnote IS NOT NULL) ORDER BY f.rank",
            )?;
            let rows = statement.query_map([q], |r| {
                Ok((
                    Hit {
                        said: r.get(0)?,
                        label: r.get::<_, Option<i64>>(1)?.unwrap_or(0),
                        speaker: r.get(2)?,
                        start: r.get::<_, Option<f64>>(3)?.unwrap_or(0.0),
                        aside: r.get::<_, Option<bool>>(4)?.unwrap_or(false),
                    },
                    r.get::<_, Option<i64>>(5)?,
                    r.get::<_, Option<String>>(6)?,
                ))
            })?;
            rows.collect::<Sql<Vec<_>>>()
        })?;

        let shared_at: HashMap<&str, usize> =
            self.workspace.iter().enumerate().map(|(i, n)| (n.id.as_str(), i)).collect();
        let mut order: Vec<(Item, Vec<Hit>)> = Vec::new();
        let mut position: HashMap<(bool, usize), Option<usize>> = HashMap::new();
        for (hit, topic, wnote) in rows {
            let item = match (topic, wnote) {
                (Some(t), _) => self.topic_at.get(&t).map(|&i| Item::Topic(i)),
                (None, Some(w)) => shared_at.get(w.as_str()).map(|&i| Item::Shared(i)),
                _ => None,
            };
            let Some(item) = item else { continue };
            let key = match item {
                Item::Topic(i) => (true, i),
                Item::Shared(i) => (false, i),
            };
            let at = *position.entry(key).or_insert_with(|| {
                self.matches(item, filter).then(|| {
                    order.push((item, Vec::new()));
                    order.len() - 1
                })
            });
            if let Some(at) = at {
                order[at].1.push(hit);
            }
        }
        if order.is_empty() {
            return Ok(format!("Nobody said anything matching \"{}\".", query));
        }

        let shown = 5;
        order.truncate(limit);
        let wanted: Vec<i64> = order.iter().flat_map(|(_, hits)| hits.iter().take(shown).map(|h| h.said)).collect();
        let snippets = snippets(self.db, "said_fts", &query_used, &wanted).map_err(fail)?;
        let mut out = Vec::new();
        for (item, hits) in &order {
            let mut text = format!("{}\n  {}\n", self.heading(*item), self.link(*item));
            let lines: Vec<String> = hits
                .iter()
                .take(shown)
                .map(|hit| {
                    let tag = match item {
                        Item::Topic(_) => self.speakers.tag(hit.speaker.as_deref()),
                        Item::Shared(i) => self.shared_tag(hit.speaker.as_deref(), &self.workspace[*i]),
                    };
                    format!(
                        "  L{} {} {}{} {}",
                        hit.label,
                        time::clock(hit.start),
                        if hit.aside { "(aside) " } else { "" },
                        tag,
                        flatten(snippets.get(&hit.said).map_or("", String::as_str))
                    )
                })
                .collect();
            text += &lines.join("\n");
            if hits.len() > shown {
                text += &format!("\n  ({} more)", hits.len() - shown);
            }
            out.push(text);
        }
        Ok(out.join("\n\n"))
    }

    pub fn recent(&self, filter: &Filter, limit: usize) -> String {
        let mut items: Vec<Item> = self.items().filter(|&i| self.matches(i, filter)).collect();
        items.sort_by(|&a, &b| self.end(b).total_cmp(&self.end(a)));
        items.truncate(limit);
        if items.is_empty() {
            return "No notes match.".into();
        }
        items
            .into_iter()
            .map(|item| format!("{}\n  {}\n  {}", self.heading(item), self.link(item), self.summary(item)))
            .collect::<Vec<_>>()
            .join("\n\n")
    }

    pub fn show(&self, item: Item) -> Result<String, Failure> {
        match item {
            Item::Topic(i) => self.show_topic(&self.topics[i]),
            Item::Shared(i) => self.show_shared(&self.workspace[i]),
        }
        .map_err(fail)
    }

    fn show_topic(&self, topic: &Topic) -> Sql<String> {
        let note: Option<(String, String)> = self
            .db
            .query_row("SELECT title, body FROM note WHERE topic = ?1", [topic.id], |r| Ok((r.get(0)?, r.get(1)?)))
            .optional()?;
        let mut out = format!("# {}\n", note.as_ref().map_or(topic.title.as_str(), |n| n.0.as_str()));
        out += &format!(
            "T{} · {}{}\n",
            topic.id,
            time::span(topic.first, topic.last),
            if topic.closed { "" } else { " · still going" }
        );
        out += &format!("People: {}\n", self.names_in_topic(topic.id));
        out += &format!("Link: {}\n", self.link(Item::Topic(self.topic_at[&topic.id])));
        if let Some(earlier) = topic.continues.and_then(|id| self.topic_at.get(&id)).map(|&i| &self.topics[i]) {
            out += &format!("Continues: T{} \"{}\" ({})\n", earlier.id, self.title(earlier), time::day(earlier.first));
        }
        for later in self.topics.iter().filter(|t| t.continues == Some(topic.id)) {
            out += &format!("Continued by: T{} \"{}\" ({})\n", later.id, self.title(later), time::day(later.first));
        }
        let count: i64 =
            self.db.query_row("SELECT count(*) FROM segment WHERE topic = ?1", [topic.id], |r| r.get(0))?;
        out += &format!(
            "Transcript: {} line{}, hobola transcript T{}\n\n",
            count,
            if count == 1 { "" } else { "s" },
            topic.id
        );
        match note {
            Some((_, body)) => out += &self.resolve(&body),
            None => {
                out += &format!(
                    "No note yet{}. What it's about:\n{}",
                    if topic.closed { "" } else { ", because the conversation is still going" },
                    topic.description
                )
            }
        }
        Ok(out)
    }

    fn show_shared(&self, note: &Shared) -> Sql<String> {
        let item = Item::Shared(self.workspace.iter().position(|n| n.id == note.id).unwrap_or(0));
        let count: i64 = self.db.query_row("SELECT count(*) FROM said WHERE wnote = ?1", [&note.id], |r| r.get(0))?;
        let mut out = format!("# {}\n", note.title);
        out += &format!("{} · {} · {}\n", short_id(&note.id), time::span(note.start, note.end), self.place(note));
        out += &format!("People: {}\n", self.names_in_shared(note));
        out += &format!("Link: {}\n", self.link(item));
        out += &format!("On the web: {}\n", server_url(&format!("/notes/{}", note.id)));
        out += &format!(
            "Transcript: {} line{}, hobola transcript {}\n\n",
            count,
            if count == 1 { "" } else { "s" },
            short_id(&note.id)
        );
        out += &self.resolve_shared_body(note)?;
        Ok(out)
    }

    pub fn transcript(&self, item: Item, range: Option<&str>) -> Result<String, Failure> {
        let (rows, header) = match item {
            Item::Topic(i) => {
                let topic = &self.topics[i];
                let header = format!("# Transcript of T{} \"{}\" · {}\n", topic.id, self.title(topic), self.link(item));
                (self.topic_rows(topic.id).map_err(fail)?, header)
            }
            Item::Shared(i) => {
                let note = &self.workspace[i];
                let header =
                    format!("# Transcript of {} \"{}\" · {}\n", short_id(&note.id), note.title, self.link(item));
                (self.shared_rows(note).map_err(fail)?, header)
            }
        };
        render(rows, range, header)
    }

    pub fn people(&self) -> String {
        let mut notes_by_handle: HashMap<String, usize> = HashMap::new();
        for topic in &self.topics {
            for person in self.people_in(topic.id) {
                *notes_by_handle.entry(person.handle.unwrap_or_default()).or_default() += 1;
            }
        }
        let named = self.speakers.everyone();
        if named.is_empty() {
            return "Hobola hasn't named anyone yet.".into();
        }
        let rows: Vec<(String, String)> = named
            .iter()
            .map(|(id, profile)| {
                let speaker = self.speakers.speaker(Some(id));
                let count = notes_by_handle.get(speaker.handle.as_deref().unwrap_or("")).copied().unwrap_or(0);
                (
                    format!("{}{}", speaker.name, if speaker.me { " (me)" } else { "" }),
                    format!(
                        "last heard {}, in {} note{}",
                        time::day(profile.last_seen),
                        count,
                        if count == 1 { "" } else { "s" }
                    ),
                )
            })
            .collect();
        let width = rows.iter().map(|r| r.0.encode_utf16().count()).max().unwrap_or(0);
        rows.into_iter()
            .map(|(name, rest)| {
                let pad = width + 3 - name.encode_utf16().count();
                format!("{}{}{}", name, " ".repeat(pad), rest)
            })
            .collect::<Vec<_>>()
            .join("\n")
    }

    // MARK: Lookup

    /// `T42`, `42` or `hobola://note/42` for a topic here. `W-1a2b3c4d`, a full
    /// server ID, or a `hobola://shared-note/` or website link for a workspace note.
    pub fn item(&self, text: &str) -> Result<Item, Failure> {
        let lowered = text.to_lowercase();
        let website = server_url("/notes/").to_lowercase();
        let prefixes = ["hobola://shared-note/", website.as_str(), "w-"];
        if let Some(prefix) = prefixes.iter().find(|p| lowered.starts_with(*p)) {
            let key = lowered[prefix.len()..].replace('-', "");
            if !key.is_empty() {
                if let Some(i) =
                    self.workspace.iter().position(|n| n.id.to_lowercase().replace('-', "").starts_with(&key))
                {
                    return Ok(Item::Shared(i));
                }
            }
        } else if let Some(i) = self.workspace.iter().position(|n| n.id.to_lowercase() == lowered) {
            return Ok(Item::Shared(i));
        }
        let digits = lowered.replace("hobola://note/", "");
        let digits = digits.trim_matches('t');
        match digits.parse::<i64>().ok().and_then(|id| self.topic_at.get(&id)) {
            Some(&i) => Ok(Item::Topic(i)),
            None => Err(Failure(format!(
                "There is no note {}. Notes are IDs like T42 or W-1a2b3c4d, from hobola search or hobola recent.",
                text
            ))),
        }
    }

    /// A person by name, handle like `S2`, or `me`.
    pub fn person(&self, text: &str) -> Result<Speaker, Failure> {
        let query = text.trim_matches('@').to_lowercase();
        let everyone: Vec<Speaker> =
            self.speakers.everyone().iter().map(|(id, _)| self.speakers.speaker(Some(id))).collect();
        if query == "me" {
            if let Some(me) = everyone.iter().find(|s| s.me) {
                return Ok(me.clone());
            }
        }
        if let Some(exact) = everyone.iter().find(|s| {
            s.name.to_lowercase() == query || s.handle.as_ref().map(|h| h.to_lowercase()) == Some(query.clone())
        }) {
            return Ok(exact.clone());
        }
        let partial: Vec<&Speaker> =
            everyone.iter().filter(|s| s.name.to_lowercase().split(' ').any(|w| w.starts_with(&query))).collect();
        if partial.len() == 1 {
            return Ok(partial[0].clone());
        }
        if partial.len() > 1 {
            let mut names: Vec<&str> = partial.iter().map(|s| s.name.as_str()).collect();
            names.sort();
            return Err(Failure(format!("\"{}\" could be {}. Use the full name.", text, names.join(" or "))));
        }
        // Someone only in the workspace's notes, known by name.
        for note in &self.workspace {
            for p in note.people() {
                let names = [p.name.as_str(), p.full_name.as_deref().unwrap_or(&p.name)];
                if names.iter().any(|n| {
                    let n = n.to_lowercase();
                    n == query || n.split(' ').any(|w| w.starts_with(&query))
                }) {
                    return Ok(Speaker {
                        handle: None,
                        name: p.full_name.clone().unwrap_or_else(|| p.name.clone()),
                        me: false,
                    });
                }
            }
        }
        Err(Failure(format!("Nobody is called \"{}\". hobola people lists everyone with a name.", text)))
    }

    pub fn filter(&self, with: Option<&str>, since: Option<&str>, until: Option<&str>) -> Result<Filter, Failure> {
        Ok(Filter {
            person: with.map(|w| self.person(w)).transpose()?,
            since: since.map(|s| parse_when(s, false)).transpose()?,
            until: until.map(|u| parse_when(u, true)).transpose()?,
        })
    }

    fn matches(&self, item: Item, filter: &Filter) -> bool {
        if filter.since.is_some_and(|since| self.end(item) < since) {
            return false;
        }
        if filter.until.is_some_and(|until| self.start(item) > until) {
            return false;
        }
        let Some(person) = &filter.person else { return true };
        match item {
            Item::Topic(i) => {
                person.handle.is_some() && self.people_in(self.topics[i].id).iter().any(|p| p.handle == person.handle)
            }
            Item::Shared(i) => {
                let note = &self.workspace[i];
                let first = person.name.split(' ').next().unwrap_or("").to_lowercase();
                note.people().iter().any(|other| {
                    if person.me {
                        return other.member_id.is_some() && other.member_id.as_deref() == self.my_id();
                    }
                    let name = person.name.to_lowercase();
                    other.name.to_lowercase() == name
                        || other.full_name.as_deref().unwrap_or(&other.name).to_lowercase() == name
                        || other.name.split(' ').next().map(|w| w.to_lowercase()) == Some(first.clone())
                })
            }
        }
    }

    /// Who spoke in a topic, most turns first.
    fn people_in(&self, topic: i64) -> Vec<Speaker> {
        let all = self.topic_speakers.get_or_init(|| {
            let mut map: HashMap<i64, Vec<(String, i64)>> = HashMap::new();
            if let Ok(mut statement) = self.db.prepare_cached("SELECT topic, speaker, turns FROM topic_speaker") {
                if let Ok(rows) =
                    statement.query_map([], |r| Ok((r.get::<_, i64>(0)?, r.get::<_, String>(1)?, r.get::<_, i64>(2)?)))
                {
                    for (topic, speaker, turns) in rows.flatten() {
                        map.entry(topic).or_default().push((speaker, turns));
                    }
                }
            }
            map
        });
        let mut counts: Vec<(Speaker, i64)> = Vec::new();
        for (id, turns) in all.get(&topic).map(Vec::as_slice).unwrap_or_default() {
            let speaker = self.speakers.speaker(Some(id));
            if speaker.handle.is_none() {
                continue;
            }
            match counts.iter_mut().find(|(s, _)| s.handle == speaker.handle) {
                Some(entry) => entry.1 += turns,
                None => counts.push((speaker, *turns)),
            }
        }
        counts.sort_by(|a, b| b.1.cmp(&a.1).then_with(|| a.0.handle.cmp(&b.0.handle)));
        counts.into_iter().map(|(s, _)| s).collect()
    }

    fn topic_rows(&self, topic: i64) -> Sql<Vec<Row>> {
        let mut statement = self.db.prepare_cached(
            "SELECT g.id, g.start, g.\"end\", g.text, g.aside, s.seq, s.speaker, s.text
             FROM segment g JOIN said s ON s.segment = g.id
             WHERE g.topic = ?1 ORDER BY g.label, s.seq",
        )?;
        let mut rows = statement.query([topic])?;
        let mut out: Vec<Row> = Vec::new();
        let mut current: Option<i64> = None;
        let mut last_tag: Option<String> = None;
        while let Some(r) = rows.next()? {
            let segment: i64 = r.get(0)?;
            let seq: i64 = r.get(5)?;
            if current != Some(segment) {
                current = Some(segment);
                last_tag = None;
                let aside: bool = r.get(4)?;
                out.push(Row {
                    label: format!("L{}", out.len() + 1),
                    start: r.get(1)?,
                    end: r.get(2)?,
                    text: if aside { "(aside) ".into() } else { String::new() },
                });
                if seq < 0 {
                    let text: String = r.get(3)?;
                    out.last_mut().unwrap().text += &format!("[?] {}", text);
                    continue;
                }
            }
            let row = out.last_mut().unwrap();
            let tag = self.speakers.tag(r.get::<_, Option<String>>(6)?.as_deref());
            let text: String = r.get(7)?;
            if last_tag.as_deref() == Some(tag.as_str()) {
                row.text += " ";
                row.text += &text;
            } else {
                if last_tag.is_some() {
                    row.text += " ";
                }
                row.text += &format!("{} {}", tag, text);
                last_tag = Some(tag);
            }
        }
        Ok(out)
    }

    fn shared_rows(&self, note: &Shared) -> Sql<Vec<Row>> {
        let mut statement = self.db.prepare_cached(
            "SELECT seq, start, \"end\", aside, speaker, text FROM said WHERE wnote = ?1 ORDER BY seq",
        )?;
        let rows = statement.query_map([&note.id], |r| {
            let aside: bool = r.get(3)?;
            let speaker: Option<String> = r.get(4)?;
            let text: String = r.get(5)?;
            Ok(Row {
                label: format!("L{}", r.get::<_, i64>(0)?),
                start: r.get(1)?,
                end: r.get(2)?,
                text: format!(
                    "{}{} {}",
                    if aside { "(aside) " } else { "" },
                    self.shared_tag(speaker.as_deref(), note),
                    text
                ),
            })
        })?;
        rows.collect()
    }

    // MARK: Formatting

    fn id(&self, item: Item) -> String {
        match item {
            Item::Topic(i) => format!("T{}", self.topics[i].id),
            Item::Shared(i) => short_id(&self.workspace[i].id),
        }
    }

    fn link(&self, item: Item) -> String {
        match item {
            Item::Topic(i) => format!("hobola://note/{}", self.topics[i].id),
            Item::Shared(i) => format!("hobola://shared-note/{}", self.workspace[i].id),
        }
    }

    fn title<'t>(&'t self, topic: &'t Topic) -> &'t str {
        self.note_titles.get(&topic.id).map_or(topic.title.as_str(), String::as_str)
    }

    /// `T42 "Deck plan" · Tue, Oct 6, 2:02 PM–2:48 PM · Jeffrey, Moulik (me)`, and
    /// for a workspace note whose it is and where.
    fn heading(&self, item: Item) -> String {
        match item {
            Item::Topic(i) => {
                let topic = &self.topics[i];
                let mut parts = vec![
                    format!("T{} \"{}\"", topic.id, self.title(topic)),
                    time::span(topic.first, topic.last),
                    self.names_in_topic(topic.id),
                ];
                if !topic.closed {
                    parts.push("still going".into());
                } else if !self.note_titles.contains_key(&topic.id) {
                    parts.push("no note yet".into());
                }
                parts.join(" · ")
            }
            Item::Shared(i) => {
                let note = &self.workspace[i];
                [
                    format!("{} \"{}\"", self.id(item), note.title),
                    time::span(note.start, note.end),
                    self.names_in_shared(note),
                    self.place(note),
                ]
                .join(" · ")
            }
        }
    }

    /// A topic's description, or the start of a workspace note.
    fn summary(&self, item: Item) -> String {
        match item {
            Item::Topic(i) => self.topics[i].description.clone(),
            Item::Shared(i) => {
                let body = self.resolve_shared_body(&self.workspace[i]).unwrap_or_default();
                flatten(text::prefix(&body, 200))
            }
        }
    }

    fn names_in_topic(&self, topic: i64) -> String {
        let people = self.people_in(topic);
        let named: Vec<String> = people
            .iter()
            .filter(|p| p.handle.as_deref().is_some_and(|h| h.starts_with('S')))
            .map(|p| format!("{}{}", p.name, if p.me { " (me)" } else { "" }))
            .collect();
        let unknown = people.len() - named.len();
        let mut parts = named;
        if unknown > 0 {
            parts.push(format!("{} unknown voice{}", unknown, if unknown == 1 { "" } else { "s" }));
        }
        if parts.is_empty() {
            "nobody identified".into()
        } else {
            parts.join(", ")
        }
    }

    /// Who was there, everyone else before the owner.
    fn names_in_shared(&self, note: &Shared) -> String {
        let numbered: Vec<&Person> = note.people().iter().filter(|p| p.handle.starts_with('S')).collect();
        let shown = numbered.iter().filter(|p| !p.is_owner).chain(numbered.iter().filter(|p| p.is_owner));
        let named: Vec<String> =
            shown.map(|p| format!("{}{}", p.name, if self.is_me(p) { " (me)" } else { "" })).collect();
        if named.is_empty() {
            "nobody identified".into()
        } else {
            named.join(", ")
        }
    }

    /// `Jeffrey's note in Acme / Team meetings`, or `your note in My notes`.
    fn place(&self, note: &Shared) -> String {
        let whose = if Some(note.owner_id.as_str()) == self.my_id() {
            "your note".to_string()
        } else {
            format!("{}'s note", note.owner_name.split(' ').find(|w| !w.is_empty()).unwrap_or(""))
        };
        let Some(space_id) = &note.space_id else { return format!("{} in My notes", whose) };
        let space = self.me().and_then(|m| m.spaces.iter().find(|s| &s.id == space_id));
        let place = match space {
            Some(space) => space.path(note.folder_id.as_deref()),
            None => note.space_name.clone().unwrap_or_else(|| "a space".into()),
        };
        format!("{} in {}", whose, place)
    }

    fn is_me(&self, person: &Person) -> bool {
        person.member_id.is_some() && person.member_id.as_deref() == self.my_id()
    }

    fn shared_tag(&self, handle: Option<&str>, note: &Shared) -> String {
        let Some(handle) = handle else { return "[?]".into() };
        let Some(person) = note.people().iter().find(|p| p.handle == handle) else { return "[?]".into() };
        if !handle.starts_with('S') {
            return format!("[{} Unknown voice]", handle);
        }
        format!("[{} {}{}]", handle, person.name, if self.is_me(person) { " (me)" } else { "" })
    }

    /// A note body with `@S2` as the person's name and `[[T42]]` as the linked note's title and ID.
    fn resolve(&self, body: &str) -> String {
        text::resolve_local(
            body,
            |id| self.topic_at.get(&id).map(|&i| self.title(&self.topics[i]).to_string()),
            |handle| self.speakers.name_for_handle(handle),
        )
    }

    fn resolve_shared_body(&self, note: &Shared) -> Sql<String> {
        let body: String = self.db.query_row("SELECT body FROM wnote WHERE id = ?1", [&note.id], |r| r.get(0))?;
        let own: HashMap<String, i64> = if body.contains("](/notes/") {
            self.db
                .prepare_cached("SELECT id, own_topic FROM wnote WHERE own_topic IS NOT NULL")?
                .query_map([], |r| Ok((r.get(0)?, r.get(1)?)))?
                .collect::<Sql<_>>()?
        } else {
            HashMap::new()
        };
        Ok(resolve_shared(&body, note.people(), |target| {
            if let Some(linked) = self.workspace.iter().find(|n| n.id == target) {
                format!(" ({})", short_id(&linked.id))
            } else {
                own.get(target).map(|t| format!(" (T{})", t)).unwrap_or_default()
            }
        }))
    }
}

/// A transcript line as the agents read it.
pub struct Row {
    label: String,
    start: f64,
    end: f64,
    text: String,
}

fn render(rows: Vec<Row>, range: Option<&str>, header: String) -> Result<String, Failure> {
    let mut rows = rows;
    if let Some(range) = range {
        let (from, to) = parse_range(range).ok_or_else(|| Failure("--lines takes a range like L10-L40.".into()))?;
        let skip = (from - 1).max(0) as usize;
        let take = (to - from + 1).max(0) as usize;
        rows = rows.into_iter().skip(skip).take(take).collect();
    }
    if rows.is_empty() {
        let suffix = range.map(|r| format!(" in {}", r)).unwrap_or_default();
        return Ok(format!("{}No lines{}.", header, suffix));
    }
    let mut out = header;
    let mut previous: Option<&Row> = None;
    for row in &rows {
        if previous.is_none_or(|p| !time::same_day(row.start, p.start)) {
            out += &format!("--- {} ---\n", time::long_day(row.start));
        }
        if let Some(p) = previous {
            let gap = row.start - p.end;
            if gap > 120.0 {
                out += &format!("--- {} silence ---\n", time::duration(gap));
            }
        }
        out += &format!("{} {} {}\n", row.label, time::clock(row.start), row.text);
        previous = Some(row);
    }
    Ok(out)
}

/// `L10-L40`, `10-40` or `L3`.
fn parse_range(text: &str) -> Option<(i64, i64)> {
    let upper = text.to_uppercase();
    let (a, b) = match upper.split_once('-') {
        Some((a, b)) => (a, Some(b)),
        None => (upper.as_str(), None),
    };
    let number = |s: &str| -> Option<i64> {
        let s = s.strip_prefix('L').unwrap_or(s);
        (!s.is_empty() && s.bytes().all(|c| c.is_ascii_digit())).then(|| s.parse().ok()).flatten()
    };
    let from = number(a)?;
    let to = match b {
        Some(b) => number(b)?,
        None => from,
    };
    Some((from, to))
}

/// `today`, `yesterday`, `3d`, `2w`, `12h` or `2026-10-01`. A day as
/// `--until` means the end of that day.
fn parse_when(text: &str, end_of_day: bool) -> Result<f64, Failure> {
    let now = time::now();
    let day = |t: f64| if end_of_day { time::start_of_day(t, 1) - 1.0 } else { time::start_of_day(t, 0) };
    let lowered = text.to_lowercase();
    match lowered.as_str() {
        "today" => return Ok(day(now)),
        "yesterday" => return Ok(day(time::start_of_day(now, -1) + 12.0 * 3600.0)),
        _ => {}
    }
    if let Some(unit) = lowered.chars().last().filter(|c| matches!(c, 'h' | 'd' | 'w')) {
        let count = &lowered[..lowered.len() - 1];
        if !count.is_empty() && count.bytes().all(|c| c.is_ascii_digit()) {
            if let Ok(count) = count.parse::<i64>() {
                let hours = match unit {
                    'h' => 1,
                    'd' => 24,
                    _ => 24 * 7,
                };
                return Ok(now - (count * hours) as f64 * 3600.0);
            }
        }
    }
    let parts: Vec<&str> = text.split('-').collect();
    if parts.len() == 3 && parts.iter().all(|p| !p.is_empty() && p.bytes().all(|c| c.is_ascii_digit())) {
        if let (Ok(y), Ok(m), Ok(d)) = (parts[0].parse(), parts[1].parse(), parts[2].parse()) {
            if let Some(midnight) = time::midnight(y, m, d) {
                return Ok(day(midnight));
            }
        }
    }
    Err(Failure(format!("Couldn't read the date \"{}\". Use today, yesterday, 3d, 2w or 2026-10-01.", text)))
}

/// Runs an FTS5 query, or the same words as plain terms when FTS5 can't parse
/// it, like one with a stray hyphen or colon. Returns the query that ran.
fn search<T>(
    db: &Connection,
    query: &str,
    run: impl Fn(&Connection, &str) -> Sql<Vec<T>>,
) -> Result<(String, Vec<T>), Failure> {
    match run(db, query) {
        Ok(rows) => Ok((query.to_string(), rows)),
        Err(_) => {
            let words: Vec<String> = query
                .split_whitespace()
                .map(|w| format!("\"{}\"", w.replace('"', "")))
                .filter(|w| w != "\"\"")
                .collect();
            if words.is_empty() {
                return Ok((query.to_string(), Vec::new()));
            }
            let plain = words.join(" ");
            let rows = run(db, &plain).map_err(|_| Failure(format!("Couldn't search for \"{}\".", query)))?;
            Ok((plain, rows))
        }
    }
}

/// The matching text around the query in each of these rows, in one query.
fn snippets(db: &Connection, table: &str, query: &str, rowids: &[i64]) -> Sql<HashMap<i64, String>> {
    if rowids.is_empty() {
        return Ok(HashMap::new());
    }
    let list = rowids.iter().map(i64::to_string).collect::<Vec<_>>().join(",");
    let mut statement = db.prepare(&format!(
        "SELECT rowid, snippet({table}, -1, '', '', '…', 24) FROM {table} WHERE {table} MATCH ?1 AND rowid IN ({list})"
    ))?;
    let rows = statement.query_map([query], |r| Ok((r.get(0)?, r.get(1)?)))?;
    rows.collect()
}

/// The notes website, or `HOBOLA_SERVER` in place of it.
pub fn server_url(path: &str) -> String {
    let base = std::env::var("HOBOLA_SERVER")
        .unwrap_or_else(|_| option_env!("HOBOLA_SERVER_URL").unwrap_or("http://localhost:3000").into());
    let origin = match base.find("://") {
        Some(scheme) => match base[scheme + 3..].find('/') {
            Some(slash) => &base[..scheme + 3 + slash],
            None => base.as_str(),
        },
        None => base.as_str(),
    };
    format!("{}{}", origin, path)
}

/// A folder's path the way the app prints it.
pub fn data_path(path: &std::path::Path) -> String {
    let text = path.to_string_lossy();
    let trimmed = text.trim_end_matches('/');
    if trimmed.is_empty() {
        "/".into()
    } else {
        trimmed.to_string()
    }
}
