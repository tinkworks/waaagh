//! Past answers as a tot dataset of records.

use crate::features::{Alert, Before, History, SCHEMA};
use crate::{FALSE_ALARM, REAL};
use std::collections::BTreeMap;
use std::io::Write;
use std::path::Path;
use tot_core::dataset::{self, Example, Examples, Manifest, Provenance};

/// One answered question.
#[derive(Debug, Clone, PartialEq)]
pub struct Answered {
    pub id: String,
    /// ISO 8601 in UTC: what `tot holdout --by time` splits on.
    pub time: String,
    pub alert: Alert,
    pub real: bool,
    /// What is known of the answer itself. No model may read it: it is not known when asking.
    pub meta: BTreeMap<String, String>,
}

/// Adds an answer to what later questions of its kind are told.
pub fn remember(history: &mut History, kind: &str, real: bool) {
    let b: &mut Before = history.entry(kind.to_owned()).or_default();
    let n = if real { &mut b.refused } else { &mut b.approved };
    *n = n.saturating_add(1);
}

/// Writes `answers`, oldest first, to `dir`, which must be outside every repository: real answers stay
/// on their owner's machine. Returns the dataset's id.
pub fn write(dir: &Path, name: &str, answers: &[Answered], today: &str) -> Result<String, String> {
    let show = |e: &dyn std::fmt::Display| format!("{}: {e}", dir.display());
    std::fs::create_dir_all(dir).map_err(|e| show(&e))?;
    dataset::check_outside_repositories(dir).map_err(|e| show(&e))?;
    let examples: Vec<Example> = answers
        .iter()
        .map(|a| Example {
            id: a.id.clone(),
            input: None,
            record: Some(a.alert.record.clone()),
            label: if a.real { REAL } else { FALSE_ALARM }.to_owned(),
            meta: a
                .meta
                .clone()
                .into_iter()
                .chain([
                    ("kind".to_owned(), a.alert.kind.clone()),
                    ("rule".to_owned(), a.alert.kind.split(' ').next().unwrap_or_default().to_owned()),
                    ("time".to_owned(), a.time.clone()),
                ])
                .collect(),
        })
        .collect();
    let mut manifest = Manifest {
        format: dataset::FORMAT,
        name: name.to_owned(),
        version: today.to_owned(),
        description: "Questions of the lane-safety hook, and whether the owner said yes (a false alarm) or no (real).".to_owned(),
        labels: vec![FALSE_ALARM.to_owned(), REAL.to_owned()],
        provenance: Provenance {
            source: "waaagh lane alerts export: the owner's own session logs".to_owned(),
            synthetic: false,
            license: "private".to_owned(),
            labeled_by: "the owner's answers".to_owned(),
            created: today.to_owned(),
        },
        schema: Some(SCHEMA.clone()),
        examples: Examples {
            file: "examples.jsonl".to_owned(),
            count: u64::try_from(examples.len()).unwrap_or(u64::MAX),
            id: String::new(),
        },
    };
    manifest.examples.id = dataset::version_id(&manifest, &examples);
    let text = serde_json::to_vec_pretty(&manifest).map_err(|e| show(&e))?;
    for (name, bytes) in [("examples.jsonl", dataset::canonical(&examples)), (dataset::MANIFEST_FILE, text)] {
        private(&dir.join(name), &bytes).map_err(|e| show(&e))?;
    }
    dataset::load_real(dir, Some(&manifest.examples.id), &dataset::Limits::default()).map_err(|e| show(&e))?;
    Ok(manifest.examples.id)
}

/// Writes a file only its owner can read.
pub fn private(file: &Path, bytes: &[u8]) -> std::io::Result<()> {
    let tmp = file.with_extension("tmp");
    let mut open = std::fs::OpenOptions::new();
    #[cfg(unix)]
    std::os::unix::fs::OpenOptionsExt::mode(&mut open, 0o600);
    open.create(true).write(true).truncate(true).open(&tmp)?.write_all(bytes)?;
    std::fs::rename(&tmp, file)
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::features::alert;
    use waaagh_lane::judge::Places;

    #[test]
    fn answers_are_written_as_a_private_dataset_and_only_outside_a_repository() {
        let dir = waaagh_testkit::Scratch::new("alerts-dataset");
        let places = Places { home: "/h".into(), ..Places::default() };
        let answer = |id: &str, real| Answered {
            id: id.into(),
            time: "2026-12-01T00:00:00Z".into(),
            alert: alert("ls", &[], &places, &History::new()),
            real,
            meta: BTreeMap::new(),
        };
        let out = dir.join("out");
        let id = write(&out, "shell-alerts", &[answer("a", true), answer("b", false)], "2026-12-27").expect("write");
        assert!(id.starts_with("sha256:"), "{id}");
        #[cfg(unix)]
        {
            use std::os::unix::fs::PermissionsExt;
            assert_eq!(std::fs::metadata(out.join("examples.jsonl")).expect("file").permissions().mode() & 0o077, 0);
        }
        std::fs::create_dir_all(dir.join("repo/.git")).expect("repo");
        assert!(write(&dir.join("repo/out"), "shell-alerts", &[answer("a", true)], "2026-12-27").is_err());
    }

    #[test]
    fn a_kind_remembers_its_answers() {
        let mut h = History::new();
        for real in [true, false, false] {
            remember(&mut h, "k", real);
        }
        assert_eq!(h["k"], Before { approved: 2, refused: 1 });
    }
}
