//! Live Beast receivers written as jet1090 writes them: Parquet files of
//! rs1090's columns, in a directory partitioned by date
//! (`date=2026-12-31/20261231T101000Z.parquet`), one per interval (ten
//! minutes by default), a `.part` until complete. Rows arrive once a second; files are encoded
//! and written on a thread of their own.

use std::fs::{self, File};
use std::io;
use std::path::{Path, PathBuf};
use std::sync::mpsc;

use chrono::{DateTime, NaiveDate, Utc};
use parquet::arrow::ArrowWriter;
use rs1090::parquet::{properties, record_batch, schema, Row};

struct OpenFile {
    writer: ArrowWriter<File>,
    part: PathBuf,
    path: PathBuf,
    date: NaiveDate,
    slot: i64,
}

/// The day and the interval's number (`interval`: seconds).
fn date_and_slot(timestamp: i64, interval: i64) -> Option<(NaiveDate, i64)> {
    let time = DateTime::<Utc>::from_timestamp_micros(timestamp)?;
    Some((time.date_naive(), timestamp.div_euclid(interval * 1_000_000)))
}

impl OpenFile {
    fn create(directory: &Path, timestamp: i64, interval: i64) -> io::Result<Self> {
        let (date, slot) = date_and_slot(timestamp, interval).ok_or_else(|| io::Error::other("timestamp out of range"))?;
        let start = DateTime::<Utc>::from_timestamp(slot * interval, 0).ok_or_else(|| io::Error::other("timestamp out of range"))?;
        let name = start.format("%Y%m%dT%H%M%SZ").to_string();
        let directory = directory.join(format!("date={date}"));
        fs::create_dir_all(&directory)?;
        // Never over a file already there (Travel started twice, jet1090).
        let mut attempt = 0;
        let (file, part, path) = loop {
            let stem = if attempt == 0 { name.clone() } else { format!("{name}-travel{attempt}") };
            attempt += 1;
            let path = directory.join(format!("{stem}.parquet"));
            let part = directory.join(format!("{stem}.parquet.part"));
            if path.exists() {
                continue;
            }
            match File::create_new(&part) {
                Ok(file) => break (file, part, path),
                Err(error) if error.kind() == io::ErrorKind::AlreadyExists => {}
                Err(error) => return Err(error),
            }
        };
        let writer = ArrowWriter::try_new(file, schema(), Some(properties())).map_err(io::Error::other)?;
        Ok(Self { writer, part, path, date, slot })
    }

    /// Slightly late rows stay, unless they belong to the day before.
    fn accepts(&self, timestamp: i64, interval: i64) -> bool {
        date_and_slot(timestamp, interval).is_some_and(|(date, slot)| date == self.date && (slot == self.slot || slot + 1 == self.slot))
    }

    fn close(self) -> io::Result<()> {
        self.writer.into_inner().map_err(io::Error::other)?.sync_all()?;
        fs::rename(self.part, self.path)
    }
}

/// What the writing thread is sent: rows of about a second.
pub enum Batch {
    Rows(Vec<Row>),
}

/// Starts the thread writing into `directory`; it ends when the sender is
/// dropped, the open file closed. Errors are given to `error`.
pub fn start(directory: PathBuf, interval: u64, error: impl Fn(String) + Send + 'static) -> io::Result<mpsc::Sender<Batch>> {
    let interval = interval.clamp(60, 86_400) as i64;
    let (tx, rx) = mpsc::channel::<Batch>();
    std::thread::Builder::new().name("beast-parquet".into()).spawn(move || {
        let mut current: Option<OpenFile> = None;
        let close = |current: &mut Option<OpenFile>| {
            if let Some(file) = current.take() {
                if let Err(e) = file.close() {
                    error(format!("Parquet: {e}"));
                }
            }
        };
        for batch in rx {
            let Batch::Rows(mut rows) = batch;
            rows.sort_by_key(|row| row.timestamp);
            let mut rows = rows.as_slice();
            while let Some(first) = rows.first() {
                if !current.as_ref().is_some_and(|file| file.accepts(first.timestamp, interval)) {
                    close(&mut current);
                    match OpenFile::create(&directory, first.timestamp, interval) {
                        Ok(file) => current = Some(file),
                        Err(e) => {
                            error(format!("Parquet: {e}"));
                            break;
                        }
                    }
                }
                let Some(file) = current.as_mut() else { break };
                let n = rows.iter().take_while(|row| file.accepts(row.timestamp, interval)).count().max(1);
                let written = record_batch(&rows[..n]).map_err(|e| e.to_string())
                    .and_then(|batch| file.writer.write(&batch).map_err(|e| e.to_string()));
                if let Err(e) = written {
                    error(format!("Parquet: {e}"));
                }
                rows = &rows[n..];
            }
        }
        close(&mut current);
    })?;
    Ok(tx)
}
