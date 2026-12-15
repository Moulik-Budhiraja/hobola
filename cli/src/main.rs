//! `hobola`: the command coding agents use to look up the owner's notes and
//! transcripts, their own conversations on this Mac and the copy of the
//! workspace's notes the app keeps. Reading works from disk without the app,
//! through an index kept next to the data. `tools` and `run` ask the running
//! app to change things.

mod app;
mod index;
mod library;
mod text;
mod time;

use std::collections::HashMap;
use std::io::Write;
use std::path::PathBuf;

use library::Library;

const USAGE: &str = r#"Usage: hobola <command> [options]

  search "<query>" [--transcripts] [--with <person>] [--since <when>] [--until <when>] [--limit N]
                               Search notes, or what people said with --transcripts.
  recent [--with <person>] [--since <when>] [--until <when>] [--limit N]
                               Notes, newest first.
  show <note>                  One note in full.
  transcript <note> [--lines L10-L40]
                               A note's transcript.
  people                       Everyone with a name.

  tools                        What the running app can do: read and change
                               speakers, transcript lines and notes.
  run <tool> [key=value ...]   Runs one of those, such as
                               hobola run merge_speakers source=S7 into=S2
  run <tool> '<json>'          The same, with the arguments as JSON.

<note> is an ID like T42 for a conversation on this Mac, or W-1a2b3c4d
for a note from the workspace. <when> is today, yesterday, 3d, 2w or 2026-10-01.
Queries use SQLite FTS5 syntax: words, "exact phrase", OR, deck*."#;

/// Something to tell the person running the command.
#[derive(Debug)]
pub struct Failure(pub String);

/// Everything Hobola saves. `HOBOLA_DATA_DIR` overrides it, as it does for the app.
fn data_root() -> PathBuf {
    if let Some(dir) = std::env::var_os("HOBOLA_DATA_DIR") {
        return PathBuf::from(dir);
    }
    let home = std::env::var_os("HOME").map(PathBuf::from).unwrap_or_default();
    // Match ServerProfile, including the original installation's folder.
    let folder = match index::APP_DOMAIN {
        "dev.moulik.hobola" => "Hobola",
        id => id,
    };
    home.join("Library/Application Support").join(folder)
}

/// Take one snapshot per invocation, even if the app switches mid-command.
struct Profile {
    server: String,
    directory: PathBuf,
    install_key: String,
}

fn profile() -> &'static Profile {
    static ACTIVE: std::sync::OnceLock<Profile> = std::sync::OnceLock::new();
    ACTIVE.get_or_init(|| {
        let root = data_root();
        let configured = option_env!("HOBOLA_SERVER_URL").unwrap_or("http://localhost:3000");
        if let Ok(server) = std::env::var("HOBOLA_SERVER") {
            if std::env::var_os("HOBOLA_DATA_DIR").is_some() {
                return Profile::new(root, &server, None);
            }
            let server = server.trim().trim_end_matches('/').to_lowercase();
            let server = if server.contains("://") { server } else { format!("https://{server}") };
            let server = if server.starts_with("https://") {
                server.strip_suffix(":443").unwrap_or(&server)
            } else {
                server.strip_suffix(":80").unwrap_or(&server)
            };
            return Profile::new(root, configured, Some(server));
        }
        let selected = std::fs::read_to_string(root.join("server.txt")).ok();
        Profile::new(root, configured, selected.as_deref())
    })
}

impl Profile {
    fn new(root: PathBuf, configured: &str, selected: Option<&str>) -> Self {
        use sha2::{Digest, Sha256};
        let configured = configured.trim_end_matches('/');
        let Some(server) = selected.filter(|s| !s.is_empty() && !s.eq_ignore_ascii_case(configured)) else {
            return Self { server: configured.into(), directory: root, install_key: "sharingInstallId".into() };
        };
        // ServerProfile.swift writes the canonical origin without a trailing slash.
        let digest: String = Sha256::digest(server.as_bytes()).iter().map(|b| format!("{b:02x}")).collect();
        Self {
            server: server.into(),
            directory: root.join("Servers").join(&digest),
            install_key: format!("sharingInstallId.{digest}"),
        }
    }
}

pub fn data_dir() -> PathBuf {
    profile().directory.clone()
}

#[test]
fn follows_the_macs_server_selection() {
    let root = PathBuf::from("/library");
    let original = "https://original.example.org";
    let initial = Profile::new(root.clone(), original, None);
    assert_eq!(initial.directory, root);
    assert_eq!(initial.install_key, "sharingInstallId");
    let other = Profile::new(root.clone(), original, Some("https://notes.example.org"));
    let hash = "88a1042397372f4a00a06cbd55730d76221fe9da8b7c485848fc0568a1f4b4c6";
    assert_eq!(other.directory, root.join("Servers").join(hash));
    assert_eq!(other.install_key, format!("sharingInstallId.{hash}"));
    assert_eq!(other.server, "https://notes.example.org");
}

/// `--name value`, `--name=value` and switches like `--transcripts`.
pub struct Options {
    positionals: Vec<String>,
    flags: HashMap<String, String>,
}

impl Options {
    fn new(arguments: &[String], switches: &[&str]) -> Options {
        let mut options = Options { positionals: Vec::new(), flags: HashMap::new() };
        let mut index = 0;
        while index < arguments.len() {
            let argument = &arguments[index];
            if let Some(name) = argument.strip_prefix("--") {
                if switches.contains(&name) {
                    options.flags.insert(name.to_string(), String::new());
                } else if let Some((key, value)) = name.split_once('=') {
                    options.flags.insert(key.to_string(), value.to_string());
                } else if index + 1 < arguments.len() {
                    options.flags.insert(name.to_string(), arguments[index + 1].clone());
                    index += 1;
                } else {
                    options.flags.insert(name.to_string(), String::new());
                }
            } else {
                options.positionals.push(argument.clone());
            }
            index += 1;
        }
        options
    }

    fn value(&self, name: &str) -> Option<&str> {
        self.flags.get(name).map(String::as_str)
    }

    fn has(&self, name: &str) -> bool {
        self.flags.contains_key(name)
    }

    fn positional(&self, index: usize, name: &str) -> Result<&str, Failure> {
        self.positionals.get(index).map(String::as_str).ok_or_else(|| Failure(format!("Missing <{}>.", name)))
    }

    fn limit(&self, default: usize) -> Result<usize, Failure> {
        let Some(text) = self.value("limit") else { return Ok(default) };
        match text.parse::<i64>() {
            Ok(n) if n > 0 => Ok(n as usize),
            _ => Err(Failure("--limit takes a number, like --limit 5.".into())),
        }
    }
}

fn main() {
    let arguments: Vec<String> = std::env::args().skip(1).collect();
    std::process::exit(run(&arguments));
}

fn run(arguments: &[String]) -> i32 {
    mark("start");
    let Some(command) = arguments.first() else {
        println!("{}", USAGE);
        return 1;
    };
    let options = Options::new(&arguments[1..], &["transcripts", "help"]);
    if ["help", "--help", "-h"].contains(&command.as_str()) || options.has("help") {
        println!("{}", USAGE);
        return 0;
    }
    let result = match command.as_str() {
        "tools" | "run" => app::run(command, &arguments[1..]),
        // Brings the index up to date and prints nothing. The app runs this when its data changes.
        "index" => open_index().map(|_| None),
        _ => read(command, &options),
    };
    match result {
        Ok(text) => {
            if let Some(text) = text {
                let mut out = std::io::stdout().lock();
                // A closed pipe, as with `| head`, isn't an error worth reporting.
                let _ = out.write_all(text.as_bytes()).and_then(|_| out.write_all(b"\n"));
            }
            0
        }
        Err(Failure(message)) => {
            eprintln!("error: {}", message);
            1
        }
    }
}

fn open_index() -> Result<rusqlite::Connection, Failure> {
    let data = data_dir();
    if !data.is_dir() {
        return Err(Failure(format!(
            "Hobola has no notes yet. It keeps them in {}, and keeps the workspace's notes there once you sign in.",
            library::data_path(&data)
        )));
    }
    index::open(&index::Paths::new(data))
}

fn read(command: &str, options: &Options) -> Result<Option<String>, Failure> {
    let db = open_index()?;
    // One snapshot for the whole command, so an update the app makes meanwhile
    // can't mix two versions of the index into one answer.
    db.execute_batch("BEGIN; SELECT 1 FROM meta LIMIT 1;").map_err(|e| index::sql_failure("read the index", e))?;
    mark("index open");
    let library = Library::load(&db, data_dir())?;
    mark("library loaded");
    let filter = || library.filter(options.value("with"), options.value("since"), options.value("until"));
    let text = match command {
        "search" => {
            let query = options.positional(0, "query")?;
            let filter = filter()?;
            let limit = options.limit(10)?;
            if options.has("transcripts") {
                library.search_transcripts(query, &filter, limit)?
            } else {
                library.search_notes(query, &filter, limit)?
            }
        }
        "recent" => {
            let filter = filter()?;
            library.recent(&filter, options.limit(20)?)
        }
        "show" => library.show(library.item(options.positional(0, "note")?)?)?,
        "transcript" => {
            let item = library.item(options.positional(0, "note")?)?;
            library.transcript(item, options.value("lines"))?
        }
        "people" => library.people(),
        _ => return Err(Failure(format!("Unknown command \"{}\".\n\n{}", command, USAGE))),
    };
    Ok(Some(text))
}

/// With `HOBOLA_PROFILE` set, prints how long the command has run at each mark.
pub fn mark(label: &str) {
    use std::sync::OnceLock;
    static START: OnceLock<Option<std::time::Instant>> = OnceLock::new();
    if let Some(start) = START.get_or_init(|| std::env::var_os("HOBOLA_PROFILE").map(|_| std::time::Instant::now())) {
        eprintln!("{:>8.3} ms  {}", start.elapsed().as_secs_f64() * 1000.0, label);
    }
}
