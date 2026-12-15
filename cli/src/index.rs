//! The index: one SQLite file in Hobola's data folder with what the command
//! reads, so a command runs a few queries instead of reading every
//! transcript. Each source file's inode, size and modification time are
//! kept, and a command first brings in the files that changed since. A
//! transcript that only grew is read from where the last read stopped.

use std::collections::{HashMap, HashSet};
use std::fs::{self, File};
use std::io::{BufRead, BufReader, Read, Seek, SeekFrom};
use std::os::unix::fs::MetadataExt;
use std::path::{Path, PathBuf};

use rusqlite::{params, Connection, OptionalExtension, Transaction};
use serde::de::{self, DeserializeSeed, IgnoredAny, MapAccess, Visitor};
use serde::Deserialize;

use crate::text;
use crate::time::parse_iso;
use crate::Failure;

/// Bump when the tables change, to rebuild every index from scratch.
const SCHEMA: i64 = 1;
pub const FILE_NAME: &str = "hobola-index.sqlite";
pub const APP_DOMAIN: &str = match option_env!("HOBOLA_APP_DOMAIN") {
    Some(domain) => domain,
    None => "local.hobola",
};
/// Swift's reference date, which `speakers.json` counts seconds from.
const REFERENCE_DATE: f64 = 978_307_200.0;

const TABLES: &str = r#"
CREATE TABLE meta(key TEXT PRIMARY KEY, value) WITHOUT ROWID;
-- Each file read, and how far: a transcript's size is up to its last full line.
CREATE TABLE source(path TEXT PRIMARY KEY, ino INTEGER NOT NULL, size INTEGER NOT NULL, mtime INTEGER NOT NULL) WITHOUT ROWID;
CREATE TABLE topic(id INTEGER PRIMARY KEY, title TEXT NOT NULL, description TEXT NOT NULL, continues INTEGER,
    closed INTEGER NOT NULL, first REAL NOT NULL, last REAL NOT NULL);
-- Lines in a topic. Noise is left out.
CREATE TABLE assignment(segment TEXT PRIMARY KEY, topic INTEGER NOT NULL, aside INTEGER NOT NULL) WITHOUT ROWID;
CREATE INDEX assignment_topic ON assignment(topic);
CREATE TABLE note(topic INTEGER PRIMARY KEY, title TEXT NOT NULL, body TEXT NOT NULL);
CREATE TABLE speaker(id TEXT PRIMARY KEY, number INTEGER, name TEXT, me INTEGER NOT NULL, merged TEXT,
    discarded INTEGER NOT NULL, last_seen REAL NOT NULL) WITHOUT ROWID;
-- Utterances, by the day file and line they're on, with the topic they're
-- in and their line number there, L1 on in time order.
CREATE TABLE segment(id INTEGER PRIMARY KEY, uuid TEXT NOT NULL, day TEXT NOT NULL, line INTEGER NOT NULL, hash INTEGER NOT NULL,
    start REAL NOT NULL, "end" REAL NOT NULL, text TEXT NOT NULL, topic INTEGER, aside INTEGER NOT NULL DEFAULT 0,
    label INTEGER);
CREATE INDEX segment_uuid ON segment(uuid);
CREATE INDEX segment_day ON segment(day, line);
CREATE INDEX segment_topic ON segment(topic, label) WHERE topic IS NOT NULL;
-- Workspace notes from other Macs and people. own_topic is set on this Mac's own.
CREATE TABLE wnote(id TEXT PRIMARY KEY, file TEXT NOT NULL, title TEXT NOT NULL, body TEXT NOT NULL,
    owner_id TEXT NOT NULL, owner_name TEXT NOT NULL, space_id TEXT, space_name TEXT, folder_id TEXT,
    started REAL NOT NULL, duration INTEGER NOT NULL, source_key TEXT, people TEXT NOT NULL, own_topic INTEGER) WITHOUT ROWID;
CREATE INDEX wnote_file ON wnote(file);
-- What was said: a speaker turn of a segment here (seq -1 for a segment
-- without turns), or a line of a workspace note's transcript, numbered from 1.
CREATE TABLE said(id INTEGER PRIMARY KEY, segment INTEGER, wnote TEXT, seq INTEGER NOT NULL, speaker TEXT,
    text TEXT NOT NULL, start REAL, "end" REAL, aside INTEGER);
CREATE INDEX said_segment ON said(segment) WHERE segment IS NOT NULL;
CREATE INDEX said_wnote ON said(wnote, seq) WHERE wnote IS NOT NULL;
CREATE VIRTUAL TABLE said_fts USING fts5(text, content='said', content_rowid='id',
    tokenize = 'porter unicode61 remove_diacritics 2');
CREATE TRIGGER said_insert AFTER INSERT ON said BEGIN
    INSERT INTO said_fts(rowid, text) VALUES (new.id, new.text);
END;
CREATE TRIGGER said_delete AFTER DELETE ON said BEGIN
    INSERT INTO said_fts(said_fts, rowid, text) VALUES ('delete', old.id, old.text);
END;
-- Raw speaker IDs in each topic, with their turns, for who was in a note.
CREATE TABLE topic_speaker(topic INTEGER NOT NULL, speaker TEXT NOT NULL, turns INTEGER NOT NULL,
    PRIMARY KEY(topic, speaker)) WITHOUT ROWID;
-- Notes as search reads them: a topic here or a workspace note, with names in place of handles.
CREATE TABLE doc(id INTEGER PRIMARY KEY, topic INTEGER UNIQUE, wnote TEXT UNIQUE, hash INTEGER NOT NULL,
    title TEXT NOT NULL, description TEXT NOT NULL, body TEXT NOT NULL);
CREATE VIRTUAL TABLE doc_fts USING fts5(title, description, body, content='doc', content_rowid='id',
    tokenize = 'porter unicode61 remove_diacritics 2');
INSERT INTO doc_fts(doc_fts, rank) VALUES ('rank', 'bm25(5.0, 2.0, 1.0)');
CREATE TRIGGER doc_insert AFTER INSERT ON doc BEGIN
    INSERT INTO doc_fts(rowid, title, description, body) VALUES (new.id, new.title, new.description, new.body);
END;
CREATE TRIGGER doc_delete AFTER DELETE ON doc BEGIN
    INSERT INTO doc_fts(doc_fts, rowid, title, description, body)
        VALUES ('delete', old.id, old.title, old.description, old.body);
END;
CREATE TRIGGER doc_update AFTER UPDATE ON doc BEGIN
    INSERT INTO doc_fts(doc_fts, rowid, title, description, body)
        VALUES ('delete', old.id, old.title, old.description, old.body);
    INSERT INTO doc_fts(rowid, title, description, body) VALUES (new.id, new.title, new.description, new.body);
END;
"#;

#[derive(Clone, Copy, PartialEq, Eq, Debug)]
struct Stamp {
    ino: i64,
    size: i64,
    mtime: i64,
}

fn stamp(path: &Path) -> Option<Stamp> {
    let m = fs::metadata(path).ok()?;
    Some(Stamp { ino: m.ino() as i64, size: m.size() as i64, mtime: m.mtime() * 1_000_000_000 + m.mtime_nsec() })
}

pub struct Paths {
    pub data: PathBuf,
    prefs: PathBuf,
}

impl Paths {
    pub fn new(data: PathBuf) -> Paths {
        let home = std::env::var_os("HOME").map(PathBuf::from).unwrap_or_default();
        Paths { data, prefs: home.join(format!("Library/Preferences/{}.plist", APP_DOMAIN)) }
    }

    fn recordings(&self) -> PathBuf {
        self.data.join("Recordings")
    }

    fn workspace_notes(&self) -> PathBuf {
        self.data.join("Workspace/notes")
    }
}

/// Opens the index, creating it if needed, and brings it up to date.
pub fn open(paths: &Paths) -> Result<Connection, Failure> {
    let db = Connection::open(paths.data.join(FILE_NAME)).map_err(|e| sql_failure("open the index", e))?;
    db.busy_timeout(std::time::Duration::from_secs(60)).ok();
    db.execute_batch("PRAGMA synchronous = NORMAL; PRAGMA temp_store = MEMORY; PRAGMA cache_size = -1024;")
        .map_err(|e| sql_failure("open the index", e))?;
    let version: i64 = db.query_row("PRAGMA user_version", [], |r| r.get(0)).unwrap_or(0);
    if version != SCHEMA {
        create(&db).map_err(|e| sql_failure("make the index", e))?;
    }
    refresh(&db, paths)?;
    Ok(db)
}

fn create(db: &Connection) -> rusqlite::Result<()> {
    // Commands that start together on a new index all switch it to WAL, and
    // SQLite answers the ones that lose with busy rather than waiting.
    let mut tries = 0;
    while let Err(error) = db.execute_batch("PRAGMA journal_mode = WAL") {
        let busy = matches!(
            error.sqlite_error_code(),
            Some(rusqlite::ErrorCode::DatabaseBusy | rusqlite::ErrorCode::DatabaseLocked)
        );
        tries += 1;
        if !busy || tries > 2000 {
            return Err(error);
        }
        std::thread::sleep(std::time::Duration::from_millis(5));
    }
    db.execute_batch("BEGIN IMMEDIATE")?;
    // Another command may have made it while this one waited.
    let version: i64 = db.query_row("PRAGMA user_version", [], |r| r.get(0))?;
    if version == SCHEMA {
        return db.execute_batch("COMMIT");
    }
    let objects: Vec<(String, String)> = db
        .prepare("SELECT type, name FROM sqlite_schema WHERE type IN ('table', 'view') AND name NOT LIKE 'sqlite_%'")?
        .query_map([], |r| Ok((r.get(0)?, r.get(1)?)))?
        .collect::<Result<_, _>>()?;
    for (kind, name) in objects {
        // Dropping an FTS table drops its shadow tables, which may already be gone.
        db.execute_batch(&format!("DROP {} IF EXISTS \"{}\"", kind.to_uppercase(), name))?;
    }
    db.execute_batch(TABLES)?;
    db.execute_batch(&format!("PRAGMA user_version = {}; COMMIT;", SCHEMA))
}

pub fn sql_failure(what: &str, error: rusqlite::Error) -> Failure {
    Failure(format!("Couldn't {}: {}.", what, error))
}

// MARK: - What changed

#[derive(Default)]
struct Plan {
    topics: Option<Option<Stamp>>,
    notes: Option<Option<Stamp>>,
    speakers: Option<Option<Stamp>>,
    prefs: Option<Option<Stamp>>,
    /// Day, its stamp now (None when gone), and what was read of it before.
    days: Vec<(String, Option<Stamp>, Option<Stamp>)>,
    workspace_dir: Option<Option<Stamp>>,
    /// File name, and its stamp now (None when gone).
    workspace: Vec<(String, Option<Stamp>)>,
}

impl Plan {
    fn is_empty(&self) -> bool {
        self.topics.is_none()
            && self.notes.is_none()
            && self.speakers.is_none()
            && self.prefs.is_none()
            && self.days.is_empty()
            && self.workspace_dir.is_none()
            && self.workspace.is_empty()
    }
}

fn plan(db: &Connection, paths: &Paths) -> rusqlite::Result<Plan> {
    let mut known: HashMap<String, Stamp> = HashMap::new();
    let mut statement = db.prepare_cached("SELECT path, ino, size, mtime FROM source WHERE path NOT LIKE 'w/%'")?;
    let mut rows = statement.query([])?;
    while let Some(r) = rows.next()? {
        known.insert(r.get(0)?, Stamp { ino: r.get(1)?, size: r.get(2)?, mtime: r.get(3)? });
    }

    let mut plan = Plan::default();
    let changed =
        |key: &str, now: Option<Stamp>| -> Option<Option<Stamp>> { (known.get(key).copied() != now).then_some(now) };
    plan.topics = changed("topics.json", stamp(&paths.data.join("topics.json")));
    plan.notes = changed("notes.json", stamp(&paths.data.join("notes.json")));
    plan.speakers = changed("speakers.json", stamp(&paths.data.join("speakers.json")));
    plan.prefs = changed("prefs", stamp(&paths.prefs));

    // Every day's transcript, since appending to one doesn't touch its folder.
    let mut seen = HashSet::new();
    if let Ok(entries) = fs::read_dir(paths.recordings()) {
        for entry in entries.flatten() {
            let name = entry.file_name();
            let Some(day) = name.to_str().filter(|d| is_day(d)) else { continue };
            let key = format!("day/{}", day);
            let now = stamp(&entry.path().join("transcript.jsonl"));
            let before = known.get(&key).copied();
            seen.insert(key);
            if now.is_none() && before.is_none() {
                continue;
            }
            // A transcript is read up to its last full line, so a size past that is new.
            if before != now {
                plan.days.push((day.to_string(), now, before));
            }
        }
    }
    for (key, before) in &known {
        if let Some(day) = key.strip_prefix("day/") {
            if !seen.contains(key) {
                plan.days.push((day.to_string(), None, Some(*before)));
            }
        }
    }

    // The workspace's notes are written whole and moved into place, which
    // changes the folder, so its files are only looked at when it has.
    let dir = stamp(&paths.workspace_notes());
    if known.get("wdir").copied() != dir {
        plan.workspace_dir = Some(dir);
        let mut before: HashMap<String, Stamp> = HashMap::new();
        let mut statement = db.prepare_cached("SELECT path, ino, size, mtime FROM source WHERE path LIKE 'w/%'")?;
        let mut rows = statement.query([])?;
        while let Some(r) = rows.next()? {
            let path: String = r.get(0)?;
            before.insert(path[2..].to_string(), Stamp { ino: r.get(1)?, size: r.get(2)?, mtime: r.get(3)? });
        }
        if let Ok(entries) = fs::read_dir(paths.workspace_notes()) {
            for entry in entries.flatten() {
                let name = entry.file_name();
                let Some(name) = name.to_str().filter(|n| n.ends_with(".json")) else { continue };
                let now = stamp(&entry.path());
                if before.remove(name) != now {
                    plan.workspace.push((name.to_string(), now));
                }
            }
        }
        plan.workspace.extend(before.into_keys().map(|name| (name, None)));
    }
    Ok(plan)
}

fn is_day(name: &str) -> bool {
    let b = name.as_bytes();
    b.len() == 10
        && b[4] == b'-'
        && b[7] == b'-'
        && b.iter().enumerate().all(|(i, c)| i == 4 || i == 7 || c.is_ascii_digit())
}

// MARK: - Bringing changes in

pub fn refresh(db: &Connection, paths: &Paths) -> Result<(), Failure> {
    let fail = |e| sql_failure("update the index", e);
    if plan(db, paths).map_err(fail)?.is_empty() {
        return Ok(());
    }
    // One command updates at a time; the rest wait, then find it done.
    let tx = rusqlite::Transaction::new_unchecked(db, rusqlite::TransactionBehavior::Immediate).map_err(fail)?;
    let plan = plan(&tx, paths).map_err(fail)?;
    apply(&tx, paths, plan)?;
    tx.commit().map_err(fail)
}

fn apply(tx: &Transaction, paths: &Paths, plan: Plan) -> Result<(), Failure> {
    let fail = |e| sql_failure("update the index", e);
    let mut docs = false;
    let mut owners = false;
    // Topics whose lines changed, to number and count again.
    let mut touched: HashSet<i64> = HashSet::new();

    if let Some(now) = plan.topics {
        import_topics(tx, &paths.data.join("topics.json"), &mut touched).map_err(fail)?;
        set_source(tx, "topics.json", now).map_err(fail)?;
        docs = true;
        owners = true;
    }
    if let Some(now) = plan.notes {
        import_notes(tx, &paths.data.join("notes.json")).map_err(fail)?;
        set_source(tx, "notes.json", now).map_err(fail)?;
        docs = true;
    }
    if let Some(now) = plan.speakers {
        import_speakers(tx, &paths.data.join("speakers.json")).map_err(fail)?;
        set_source(tx, "speakers.json", now).map_err(fail)?;
        docs = true;
    }
    if let Some(now) = plan.prefs {
        let install = install_id(&paths.prefs);
        let before: Option<String> =
            tx.query_row("SELECT value FROM meta WHERE key = 'install'", [], |r| r.get(0)).optional().map_err(fail)?;
        if before != install {
            tx.execute("INSERT OR REPLACE INTO meta(key, value) VALUES ('install', ?1)", [&install]).map_err(fail)?;
            owners = true;
            docs = true;
        }
        set_source(tx, "prefs", now).map_err(fail)?;
    }
    for (day, now, before) in &plan.days {
        import_day(tx, &paths.recordings(), day, *now, *before, &mut touched).map_err(fail)?;
    }
    if let Some(now) = plan.workspace_dir {
        for (file, stamp) in &plan.workspace {
            import_workspace_note(tx, &paths.workspace_notes(), file, *stamp).map_err(fail)?;
        }
        set_source(tx, "wdir", now).map_err(fail)?;
        if !plan.workspace.is_empty() {
            owners = true;
            docs = true;
        }
    }

    if !touched.is_empty() {
        renumber(tx, &touched).map_err(fail)?;
    }
    if owners {
        update_owners(tx).map_err(fail)?;
    }
    if docs {
        update_docs(tx).map_err(fail)?;
    }
    Ok(())
}

/// Numbers the lines of these topics again, in time order, and counts who
/// spoke in them.
fn renumber(tx: &Transaction, topics: &HashSet<i64>) -> rusqlite::Result<()> {
    tx.execute_batch("CREATE TEMP TABLE IF NOT EXISTS touched(topic INTEGER PRIMARY KEY); DELETE FROM temp.touched;")?;
    let mut insert = tx.prepare_cached("INSERT INTO temp.touched(topic) VALUES (?1)")?;
    for topic in topics {
        insert.execute([topic])?;
    }
    tx.execute_batch(
        "UPDATE segment SET label = numbered.n FROM (
             SELECT id, row_number() OVER (PARTITION BY topic ORDER BY start, day, line, id) AS n
             FROM segment WHERE topic IN (SELECT topic FROM temp.touched)) AS numbered
         WHERE segment.id = numbered.id AND segment.label IS NOT numbered.n;
         DELETE FROM topic_speaker WHERE topic IN (SELECT topic FROM temp.touched);
         INSERT INTO topic_speaker(topic, speaker, turns)
             SELECT g.topic, s.speaker, count(*) FROM segment g JOIN said s ON s.segment = g.id
             WHERE g.topic IN (SELECT topic FROM temp.touched) AND s.seq >= 0 AND s.speaker IS NOT NULL
             GROUP BY g.topic, s.speaker;",
    )
}

fn set_source(tx: &Transaction, path: &str, stamp: Option<Stamp>) -> rusqlite::Result<()> {
    match stamp {
        Some(s) => tx.execute(
            "INSERT OR REPLACE INTO source(path, ino, size, mtime) VALUES (?1, ?2, ?3, ?4)",
            params![path, s.ino, s.size, s.mtime],
        )?,
        None => tx.execute("DELETE FROM source WHERE path = ?1", [path])?,
    };
    Ok(())
}

fn upper(text: &str) -> String {
    text.to_ascii_uppercase()
}

// MARK: topics.json

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct TopicJson {
    id: i64,
    title: String,
    description: String,
    continues: Option<i64>,
    is_closed: bool,
    first_line_at: String,
    last_line_at: String,
}

#[derive(Deserialize)]
struct AssignmentJson {
    kind: String,
    topic: Option<i64>,
}

/// Reads topics.json as it streams by and writes only the assignments that
/// changed, moving those lines to their new topics. The file has tens of
/// thousands of entries, so they're never all in memory at once.
fn import_topics(tx: &Transaction, path: &Path, touched: &mut HashSet<i64>) -> rusqlite::Result<()> {
    let count: i64 = tx.query_row("SELECT count(*) FROM assignment", [], |r| r.get(0))?;
    let mut before: UuidMap<(i64, bool)> = HashMap::with_capacity_and_hasher(count as usize, Default::default());
    {
        let mut statement = tx.prepare("SELECT segment, topic, aside FROM assignment")?;
        let mut rows = statement.query([])?;
        while let Some(r) = rows.next()? {
            if let Some(key) = r.get_ref(0)?.as_str().ok().and_then(uuid_key) {
                before.insert(key, (r.get(1)?, r.get(2)?));
            }
        }
    }
    let mut diff = AssignmentDiff {
        before,
        upsert: tx.prepare_cached("INSERT OR REPLACE INTO assignment(segment, topic, aside) VALUES (?1, ?2, ?3)")?,
        delete: tx.prepare_cached("DELETE FROM assignment WHERE segment = ?1")?,
        relocate: tx.prepare_cached("UPDATE segment SET topic = ?2, aside = ?3, label = NULL WHERE uuid = ?1")?,
        touched,
        failure: None,
    };
    let mut topics = Vec::new();
    let parsed = match File::open(path) {
        Ok(file) => {
            let mut reader = serde_json::Deserializer::from_reader(BufReader::with_capacity(64 * 1024, file));
            TopicsFile { diff: &mut diff, topics: &mut topics }.deserialize(&mut reader).is_ok()
        }
        Err(_) => false,
    };
    if let Some(error) = diff.failure.take() {
        return Err(error);
    }
    if !parsed {
        // As the app would: no topics at all, rather than some of them.
        diff.before.clear();
        let assigned: Vec<i64> = tx
            .prepare("SELECT DISTINCT topic FROM assignment")?
            .query_map([], |r| r.get(0))?
            .collect::<Result<_, _>>()?;
        diff.touched.extend(assigned);
        tx.execute_batch(
            "DELETE FROM assignment; DELETE FROM topic;
             UPDATE segment SET topic = NULL, aside = 0, label = NULL WHERE topic IS NOT NULL;",
        )?;
        return tx.execute("INSERT OR REPLACE INTO meta(key, value) VALUES ('topics', 0)", []).map(|_| ());
    }
    // What the file no longer has.
    let gone: Vec<(u128, (i64, bool))> = diff.before.drain().collect();
    for (key, (topic, _)) in gone {
        diff.touched.insert(topic);
        diff.write(&uuid_text(key), None)?;
    }
    drop(diff);

    tx.execute("DELETE FROM topic", [])?;
    let mut insert = tx.prepare_cached(
        "INSERT OR REPLACE INTO topic(id, title, description, continues, closed, first, last) VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7)",
    )?;
    for t in topics {
        let (Some(first), Some(last)) = (parse_iso(&t.first_line_at), parse_iso(&t.last_line_at)) else { continue };
        insert.execute(params![t.id, t.title, t.description, t.continues, t.is_closed, first, last])?;
    }
    tx.execute("INSERT OR REPLACE INTO meta(key, value) VALUES ('topics', 1)", []).map(|_| ())
}

/// A segment's UUID as a number, for comparing without keeping its text.
fn uuid_key(text: &str) -> Option<u128> {
    let mut key: u128 = 0;
    let mut digits = 0;
    for c in text.bytes() {
        let value = match c {
            b'0'..=b'9' => c - b'0',
            b'a'..=b'f' => c - b'a' + 10,
            b'A'..=b'F' => c - b'A' + 10,
            b'-' => continue,
            _ => return None,
        };
        key = (key << 4) | value as u128;
        digits += 1;
    }
    (digits == 32).then_some(key)
}

/// UUIDs are random already, so their low bits make a good hash.
#[derive(Default)]
struct UuidHasher(u64);

impl std::hash::Hasher for UuidHasher {
    fn finish(&self) -> u64 {
        self.0
    }
    fn write(&mut self, bytes: &[u8]) {
        for &b in bytes {
            self.0 = (self.0 << 8 | b as u64).wrapping_mul(0x9E3779B97F4A7C15);
        }
    }
    fn write_u128(&mut self, value: u128) {
        self.0 = (value as u64) ^ ((value >> 64) as u64);
    }
}

type UuidMap<V> = HashMap<u128, V, std::hash::BuildHasherDefault<UuidHasher>>;

/// `0000FF30-6DC7-4AF7-B99D-C5EE7ABE7159`, as Swift writes a UUID.
fn uuid_text(key: u128) -> String {
    let hex = format!("{:032X}", key);
    format!("{}-{}-{}-{}-{}", &hex[..8], &hex[8..12], &hex[12..16], &hex[16..20], &hex[20..])
}

struct AssignmentDiff<'a, 'b> {
    /// What the index had, less what the file has repeated so far.
    before: UuidMap<(i64, bool)>,
    upsert: rusqlite::CachedStatement<'b>,
    delete: rusqlite::CachedStatement<'b>,
    relocate: rusqlite::CachedStatement<'b>,
    touched: &'a mut HashSet<i64>,
    failure: Option<rusqlite::Error>,
}

impl AssignmentDiff<'_, '_> {
    /// One entry of the file: the topic a segment is in, and whether it's an aside.
    fn see(&mut self, segment: &str, now: Option<(i64, bool)>) -> rusqlite::Result<()> {
        let before = uuid_key(segment).and_then(|key| self.before.remove(&key));
        if before == now {
            return Ok(());
        }
        self.touched.extend(before.map(|b| b.0));
        self.write(&upper(segment), now)
    }

    fn write(&mut self, segment: &str, now: Option<(i64, bool)>) -> rusqlite::Result<()> {
        match now {
            Some((topic, aside)) => {
                self.upsert.execute(params![segment, topic, aside])?;
                self.relocate.execute(params![segment, topic, aside])?;
                self.touched.insert(topic);
            }
            None => {
                self.delete.execute([segment])?;
                self.relocate.execute(params![segment, Option::<i64>::None, false])?;
            }
        }
        Ok(())
    }
}

struct TopicsFile<'a, 'b, 'c> {
    diff: &'a mut AssignmentDiff<'b, 'c>,
    topics: &'a mut Vec<TopicJson>,
}

impl<'de> DeserializeSeed<'de> for TopicsFile<'_, '_, '_> {
    type Value = ();
    fn deserialize<D: de::Deserializer<'de>>(self, d: D) -> Result<(), D::Error> {
        d.deserialize_map(self)
    }
}

impl<'de> Visitor<'de> for TopicsFile<'_, '_, '_> {
    type Value = ();
    fn expecting(&self, f: &mut std::fmt::Formatter) -> std::fmt::Result {
        f.write_str("topics.json")
    }
    fn visit_map<A: MapAccess<'de>>(self, mut map: A) -> Result<(), A::Error> {
        while let Some(key) = map.next_key::<String>()? {
            match key.as_str() {
                "topics" => *self.topics = map.next_value()?,
                "assignments" => map.next_value_seed(Assignments { diff: &mut *self.diff })?,
                _ => {
                    map.next_value::<IgnoredAny>()?;
                }
            }
        }
        Ok(())
    }
}

struct Assignments<'a, 'b, 'c> {
    diff: &'a mut AssignmentDiff<'b, 'c>,
}

impl<'de> DeserializeSeed<'de> for Assignments<'_, '_, '_> {
    type Value = ();
    fn deserialize<D: de::Deserializer<'de>>(self, d: D) -> Result<(), D::Error> {
        d.deserialize_map(self)
    }
}

impl<'de> Visitor<'de> for Assignments<'_, '_, '_> {
    type Value = ();
    fn expecting(&self, f: &mut std::fmt::Formatter) -> std::fmt::Result {
        f.write_str("assignments")
    }
    fn visit_map<A: MapAccess<'de>>(self, mut map: A) -> Result<(), A::Error> {
        while let Some(segment) = map.next_key::<String>()? {
            let a: AssignmentJson = map.next_value()?;
            // Noise is in no topic.
            let now = a.topic.filter(|_| a.kind != "noise").map(|t| (t, a.kind == "aside"));
            if let Err(e) = self.diff.see(&segment, now) {
                self.diff.failure = Some(e);
                return Err(de::Error::custom("couldn't write an assignment"));
            }
        }
        Ok(())
    }
}

// MARK: notes.json and speakers.json

fn import_notes(tx: &Transaction, path: &Path) -> rusqlite::Result<()> {
    #[derive(Deserialize)]
    #[serde(rename_all = "camelCase")]
    struct NoteJson {
        topic_id: i64,
        title: String,
        body: String,
    }
    #[derive(Deserialize)]
    struct Stored {
        notes: Vec<NoteJson>,
    }
    tx.execute("DELETE FROM note", [])?;
    let stored: Option<Stored> =
        File::open(path).ok().and_then(|f| serde_json::from_reader(BufReader::with_capacity(64 * 1024, f)).ok());
    let mut insert = tx.prepare_cached("INSERT OR REPLACE INTO note(topic, title, body) VALUES (?1, ?2, ?3)")?;
    for n in stored.map(|s| s.notes).unwrap_or_default() {
        insert.execute(params![n.topic_id, n.title, n.body])?;
    }
    Ok(())
}

fn import_speakers(tx: &Transaction, path: &Path) -> rusqlite::Result<()> {
    #[derive(Deserialize)]
    #[serde(rename_all = "camelCase")]
    struct ProfileJson {
        id: String,
        number: Option<i64>,
        name: Option<String>,
        is_me: bool,
        last_seen: f64,
        merged_into: Option<String>,
        is_discarded: Option<bool>,
    }
    #[derive(Deserialize)]
    struct Stored {
        profiles: Vec<ProfileJson>,
    }
    tx.execute("DELETE FROM speaker", [])?;
    let stored: Option<Stored> =
        File::open(path).ok().and_then(|f| serde_json::from_reader(BufReader::with_capacity(64 * 1024, f)).ok());
    let mut insert = tx.prepare_cached(
        "INSERT OR IGNORE INTO speaker(id, number, name, me, merged, discarded, last_seen) VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7)",
    )?;
    for p in stored.map(|s| s.profiles).unwrap_or_default() {
        insert.execute(params![
            upper(&p.id),
            p.number,
            p.name,
            p.is_me,
            p.merged_into.as_deref().map(upper),
            p.is_discarded == Some(true),
            p.last_seen + REFERENCE_DATE
        ])?;
    }
    Ok(())
}

/// The app's `sharingInstallId`, which marks this Mac's own notes in the workspace.
fn install_id(prefs: &Path) -> Option<String> {
    let value = plist::Value::from_file(prefs).ok()?;
    value.as_dictionary()?.get(&crate::profile().install_key)?.as_string().map(str::to_string)
}

// MARK: Transcripts

#[derive(Deserialize)]
struct SegmentJson {
    id: String,
    start: String,
    end: String,
    text: String,
    turns: Option<Vec<TurnJson>>,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct TurnJson {
    speaker_id: Option<String>,
    text: String,
}

/// Brings one day's transcript in: only the new lines when it just grew,
/// otherwise the whole day again. Returns the topics whose lines changed.
fn import_day(
    tx: &Transaction,
    root: &Path,
    day: &str,
    now: Option<Stamp>,
    before: Option<Stamp>,
    touched: &mut HashSet<i64>,
) -> rusqlite::Result<()> {
    let path = root.join(day).join("transcript.jsonl");
    let key = format!("day/{}", day);
    let grew = match (now, before) {
        (Some(n), Some(b)) => n.ino == b.ino && n.size >= b.size && b.size > 0 && ends_line(&path, b.size as u64),
        _ => false,
    };

    // A day written again, such as when its lines were reviewed, keeps the
    // rows whose line is byte for byte the same, so only changed lines are read.
    let mut kept: HashMap<i64, Vec<(i64, i64, Option<i64>)>> = HashMap::new();
    let (offset, mut line) = if grew {
        let next: i64 =
            tx.query_row("SELECT coalesce(max(line) + 1, 0) FROM segment WHERE day = ?1", [day], |r| r.get(0))?;
        (before.unwrap().size as u64, next)
    } else {
        let mut statement =
            tx.prepare_cached("SELECT id, line, hash, topic FROM segment WHERE day = ?1 ORDER BY line DESC")?;
        let mut rows = statement.query([day])?;
        while let Some(r) = rows.next()? {
            kept.entry(r.get(2)?).or_default().push((r.get(0)?, r.get(1)?, r.get(3)?));
        }
        (0, 0)
    };

    let mut consumed = offset;
    let file = now.and_then(|_| File::open(&path).ok());
    if let Some(mut file) = file {
        if file.seek(SeekFrom::Start(offset)).is_ok() {
            let mut reader = BufReader::with_capacity(64 * 1024, file);
            let mut insert_segment = tx.prepare_cached(
                "INSERT INTO segment(uuid, day, line, hash, start, \"end\", text, topic, aside)
                 SELECT ?1, ?2, ?3, ?4, ?5, ?6, ?7, a.topic, coalesce(a.aside, 0)
                 FROM (SELECT 1) LEFT JOIN assignment a ON a.segment = ?1
                 RETURNING id, topic",
            )?;
            let mut insert_said =
                tx.prepare_cached("INSERT INTO said(segment, seq, speaker, text) VALUES (?1, ?2, ?3, ?4)")?;
            let mut move_line = tx.prepare_cached("UPDATE segment SET line = ?2 WHERE id = ?1")?;
            let mut buffer = Vec::with_capacity(4096);
            loop {
                buffer.clear();
                match reader.read_until(b'\n', &mut buffer) {
                    Ok(0) | Err(_) => break,
                    Ok(_) => {}
                }
                // A line still being written is read next time.
                if buffer.last() != Some(&b'\n') {
                    break;
                }
                consumed += buffer.len() as u64;
                if buffer.iter().all(|c| c.is_ascii_whitespace()) {
                    continue;
                }
                let number = line;
                line += 1;
                let hash = fnv_bytes(&buffer);
                if let Some((id, was, topic)) = kept.get_mut(&hash).and_then(Vec::pop) {
                    if was != number {
                        move_line.execute(params![id, number])?;
                        touched.extend(topic);
                    }
                    continue;
                }
                let Ok(s) = serde_json::from_slice::<SegmentJson>(&buffer) else { continue };
                let (Some(start), Some(end)) = (parse_iso(&s.start), parse_iso(&s.end)) else { continue };
                let (segment, topic): (i64, Option<i64>) = insert_segment
                    .query_row(params![upper(&s.id), day, number, hash, start, end, s.text], |r| {
                        Ok((r.get(0)?, r.get(1)?))
                    })?;
                touched.extend(topic);
                let turns = s.turns.unwrap_or_default();
                if turns.is_empty() {
                    insert_said.execute(params![segment, -1, Option::<String>::None, s.text])?;
                }
                for (seq, turn) in turns.into_iter().enumerate() {
                    insert_said.execute(params![
                        segment,
                        seq as i64,
                        turn.speaker_id.as_deref().map(upper),
                        turn.text
                    ])?;
                }
            }
        }
    }

    // Lines no longer in the file.
    let mut delete_said = tx.prepare_cached("DELETE FROM said WHERE segment = ?1")?;
    let mut delete_segment = tx.prepare_cached("DELETE FROM segment WHERE id = ?1")?;
    for (id, _, topic) in kept.into_values().flatten() {
        delete_said.execute([id])?;
        delete_segment.execute([id])?;
        touched.extend(topic);
    }
    set_source(tx, &key, now.map(|now| Stamp { size: consumed as i64, ..now }))
}

fn fnv_bytes(bytes: &[u8]) -> i64 {
    let mut hash: u64 = 0xcbf29ce484222325;
    for &byte in bytes {
        hash ^= byte as u64;
        hash = hash.wrapping_mul(0x100000001b3);
    }
    hash as i64
}

/// Whether the byte before `size` ends a line, so what follows starts one.
fn ends_line(path: &Path, size: u64) -> bool {
    let mut byte = [0u8; 1];
    File::open(path)
        .and_then(|mut f| {
            f.seek(SeekFrom::Start(size - 1))?;
            f.read_exact(&mut byte)
        })
        .is_ok()
        && byte[0] == b'\n'
}

// MARK: Workspace

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct WorkspaceNoteJson {
    id: String,
    title: String,
    body: String,
    owner_id: String,
    owner_name: String,
    space_id: Option<String>,
    space_name: Option<String>,
    folder_id: Option<String>,
    started_at: String,
    duration_seconds: i64,
    transcript: Vec<ConversationJson>,
    people: Vec<serde_json::Value>,
    source_key: Option<String>,
}

#[derive(Deserialize)]
struct ConversationJson {
    end: String,
    lines: Vec<LineJson>,
}

#[derive(Deserialize)]
struct LineJson {
    speaker: Option<String>,
    start: String,
    text: String,
    aside: bool,
}

fn import_workspace_note(tx: &Transaction, folder: &Path, file: &str, stamp: Option<Stamp>) -> rusqlite::Result<()> {
    let old: Vec<String> = tx
        .prepare_cached("SELECT id FROM wnote WHERE file = ?1")?
        .query_map([file], |r| r.get(0))?
        .collect::<Result<_, _>>()?;
    for id in old {
        tx.execute("DELETE FROM said WHERE wnote = ?1", [&id])?;
        tx.execute("DELETE FROM wnote WHERE id = ?1", [&id])?;
    }
    set_source(tx, &format!("w/{}", file), stamp)?;
    if stamp.is_none() {
        return Ok(());
    }
    let Some(note) =
        fs::read(folder.join(file)).ok().and_then(|data| serde_json::from_slice::<WorkspaceNoteJson>(&data).ok())
    else {
        return Ok(());
    };
    let Some(started) = parse_iso(&note.started_at) else { return Ok(()) };
    tx.execute("DELETE FROM said WHERE wnote = ?1", [&note.id])?;
    tx.execute(
        "INSERT OR REPLACE INTO wnote(id, file, title, body, owner_id, owner_name, space_id, space_name, folder_id,
            started, duration, source_key, people) VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8, ?9, ?10, ?11, ?12, ?13)",
        params![
            note.id,
            file,
            note.title,
            note.body,
            note.owner_id,
            note.owner_name,
            note.space_id,
            note.space_name,
            note.folder_id,
            started,
            note.duration_seconds,
            note.source_key,
            serde_json::to_string(&note.people).unwrap_or_else(|_| "[]".into())
        ],
    )?;
    let mut insert = tx.prepare_cached(
        "INSERT INTO said(wnote, seq, speaker, text, start, \"end\", aside) VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7)",
    )?;
    let mut seq = 0i64;
    for conversation in &note.transcript {
        let conversation_end = parse_iso(&conversation.end);
        let starts: Vec<Option<f64>> = conversation.lines.iter().map(|l| parse_iso(&l.start)).collect();
        for (index, line) in conversation.lines.iter().enumerate() {
            let Some(start) = starts[index] else { continue };
            let next = starts.get(index + 1).copied().flatten().or(conversation_end).unwrap_or(start);
            seq += 1;
            insert.execute(params![note.id, seq, line.speaker, line.text, start, next.max(start), line.aside])?;
        }
    }
    Ok(())
}

/// Marks the workspace notes that are this Mac's own, which are topics here.
fn update_owners(tx: &Transaction) -> rusqlite::Result<()> {
    let install: Option<String> =
        tx.query_row("SELECT value FROM meta WHERE key = 'install'", [], |r| r.get(0)).optional()?.flatten();
    let topics: HashSet<i64> =
        tx.prepare("SELECT id FROM topic")?.query_map([], |r| r.get(0))?.collect::<Result<_, _>>()?;
    let notes: Vec<(String, Option<String>, Option<i64>)> = tx
        .prepare("SELECT id, source_key, own_topic FROM wnote")?
        .query_map([], |r| Ok((r.get(0)?, r.get(1)?, r.get(2)?)))?
        .collect::<Result<_, _>>()?;
    let prefix = install.map(|i| format!("{}:", i));
    let mut update = tx.prepare("UPDATE wnote SET own_topic = ?2 WHERE id = ?1")?;
    for (id, key, before) in notes {
        let own = match (&prefix, key) {
            (Some(prefix), Some(key)) => key
                .strip_prefix(prefix.as_str())
                .and_then(|rest| rest.parse::<i64>().ok())
                .filter(|topic| topics.contains(topic)),
            _ => None,
        };
        if own != before {
            update.execute(params![id, own])?;
        }
    }
    Ok(())
}

// MARK: Notes search

/// Rewrites the search rows whose text changed: each topic's title,
/// description and note, and each workspace note's, with names for handles.
fn update_docs(tx: &Transaction) -> rusqlite::Result<()> {
    let speakers = crate::library::Speakers::load(tx)?;
    let mut titles: HashMap<i64, String> = HashMap::new();
    let mut topics: Vec<(i64, String, String)> = Vec::new();
    {
        let mut statement = tx.prepare("SELECT id, title, description FROM topic ORDER BY id")?;
        let mut rows = statement.query([])?;
        while let Some(r) = rows.next()? {
            let (id, title, description): (i64, String, String) = (r.get(0)?, r.get(1)?, r.get(2)?);
            titles.insert(id, title.clone());
            topics.push((id, title, description));
        }
    }
    let mut notes: HashMap<i64, (String, String)> = HashMap::new();
    {
        let mut statement = tx.prepare("SELECT topic, title, body FROM note")?;
        let mut rows = statement.query([])?;
        while let Some(r) = rows.next()? {
            let topic: i64 = r.get(0)?;
            titles.insert(topic, r.get(1)?);
            notes.insert(topic, (r.get(1)?, r.get(2)?));
        }
    }
    let mut existing: HashMap<(Option<i64>, Option<String>), (i64, i64)> = HashMap::new();
    {
        let mut statement = tx.prepare("SELECT id, topic, wnote, hash FROM doc")?;
        let mut rows = statement.query([])?;
        while let Some(r) = rows.next()? {
            existing.insert((r.get(1)?, r.get(2)?), (r.get(0)?, r.get(3)?));
        }
    }
    let mut insert =
        tx.prepare("INSERT INTO doc(topic, wnote, hash, title, description, body) VALUES (?1, ?2, ?3, ?4, ?5, ?6)")?;
    let mut update = tx.prepare("UPDATE doc SET hash = ?2, title = ?3, description = ?4, body = ?5 WHERE id = ?1")?;
    let mut write = |key: (Option<i64>, Option<String>), title: &str, description: &str, body: &str| {
        let hash = fnv(&[title, description, body]);
        match existing.remove(&key) {
            Some((_, before)) if before == hash => Ok(()),
            Some((id, _)) => update.execute(params![id, hash, title, description, body]).map(|_| ()),
            None => insert.execute(params![key.0, key.1, hash, title, description, body]).map(|_| ()),
        }
    };

    for (id, title, description) in &topics {
        let (title, body) = match notes.get(id) {
            Some((note_title, body)) => (
                note_title.as_str(),
                text::resolve_local(body, |t| titles.get(&t).cloned(), |h| speakers.name_for_handle(h)),
            ),
            None => (title.as_str(), String::new()),
        };
        write((Some(*id), None), title, description, &body)?;
    }

    let own: HashMap<String, i64> = tx
        .prepare("SELECT id, own_topic FROM wnote WHERE own_topic IS NOT NULL")?
        .query_map([], |r| Ok((r.get(0)?, r.get(1)?)))?
        .collect::<Result<_, _>>()?;
    let shared: Vec<(String, String, String, String)> = tx
        .prepare("SELECT id, title, body, people FROM wnote WHERE own_topic IS NULL")?
        .query_map([], |r| Ok((r.get(0)?, r.get(1)?, r.get(2)?, r.get(3)?)))?
        .collect::<Result<_, _>>()?;
    let shared_ids: HashSet<&str> = shared.iter().map(|n| n.0.as_str()).collect();
    for (id, title, body, people) in &shared {
        let people = crate::library::Person::parse_all(people);
        let body = crate::library::resolve_shared(body, &people, |target| {
            if shared_ids.contains(target) {
                format!(" ({})", crate::library::short_id(target))
            } else {
                own.get(target).map(|t| format!(" (T{})", t)).unwrap_or_default()
            }
        });
        write((None, Some(id.clone())), title, "", &body)?;
    }
    let mut delete = tx.prepare("DELETE FROM doc WHERE id = ?1")?;
    for (_, (id, _)) in existing {
        delete.execute([id])?;
    }
    Ok(())
}

fn fnv(parts: &[&str]) -> i64 {
    let mut hash: u64 = 0xcbf29ce484222325;
    for part in parts {
        for &byte in part.as_bytes().iter().chain(std::iter::once(&0xff)) {
            hash ^= byte as u64;
            hash = hash.wrapping_mul(0x100000001b3);
        }
    }
    hash as i64
}
