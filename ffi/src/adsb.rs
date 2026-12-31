//! ADS-B received over the network in Beast format (WebSocket, TCP, UDP),
//! decoded by rs1090 as jet1090 does: positions (CPR, from a reference),
//! Comm-B replies sanitised, each message given to Swift as jet1090's JSON
//! line. Every receiver goes through the same decoder (`BeastHub`), and
//! the same frame received by several of them is kept once (jet1090's
//! deduplication: 450 ms, reordered over 200 ms).

use std::collections::BTreeMap;
use std::hash::{DefaultHasher, Hash, Hasher};
use std::sync::{Arc, Mutex};
use std::time::Duration;

use rs1090::decode::commb::MessageProcessor;
use rs1090::dedup::{deduplicate_messages, ClockGrids};
use rs1090::decode::cpr::{decode_sensor_position, reference_update_policy, update_global_reference, AircraftState, Position};
use rs1090::prelude::*;
use rs1090::source::beast::{self, BeastSource, ConnectionStatus};
use rs1090::source::sero::{self, SeroClient};
use tokio::sync::{mpsc, watch};

use crate::recording;

/// Where messages go: called from Rust threads.
#[uniffi::export(with_foreign)]
pub trait BeastListener: Send + Sync {
    /// jet1090's JSON lines, in batches.
    fn messages(&self, lines: Vec<String>);
    /// A source's state: "connecting", "connected", "reconnecting".
    fn status(&self, source: String, status: String);
    /// What each receiver heard, every second.
    fn statistics(&self, receivers: Vec<ReceiverStatistics>);
}

/// One receiver's last second, by its serial (`beast_serial`, a SeRo
/// sensor's serial).
#[derive(uniffi::Record)]
pub struct ReceiverStatistics {
    pub serial: u64,
    /// Messages in the last second (each receiver of a frame heard twice
    /// counts it).
    pub messages: u32,
    /// Aircraft heard in the last minute: the addresses of DF 11, 17, 18.
    pub aircraft: u32,
}

#[derive(Debug, thiserror::Error, uniffi::Error)]
pub enum BeastError {
    #[error("{0}")]
    Address(String),
    #[error("{0}")]
    Runtime(String),
}

/// One of jet1090's addresses: `ws://host:port/path`, `tcp://host:port`,
/// `udp://:port` (or `host:port`: TCP).
fn source(address: &str) -> Result<BeastSource, BeastError> {
    let address = address.trim();
    if address.starts_with("ws://") || address.starts_with("wss://") {
        Ok(BeastSource::Websocket(address.to_string()))
    } else if let Some(rest) = address.strip_prefix("tcp://") {
        Ok(BeastSource::Tcp(rest.to_string()))
    } else if let Some(rest) = address.strip_prefix("udp://") {
        Ok(BeastSource::Udp(rest.to_string()))
    } else if address.contains(':') && !address.contains("://") {
        Ok(BeastSource::Tcp(address.to_string()))
    } else {
        Err(BeastError::Address(format!(
            "{address}: not a Beast address (ws://, tcp:// or udp://)"
        )))
    }
}

/// The serial jet1090 gives a source: a hash of its address (the URL of
/// a WebSocket, host:port for TCP and UDP), the same in both.
#[uniffi::export]
pub fn beast_serial(address: String) -> u64 {
    serial(&address)
}

fn serial(address: &str) -> u64 {
    let address = address.trim();
    let name = address.strip_prefix("tcp://").or_else(|| address.strip_prefix("udp://")).unwrap_or(address);
    let mut hasher = DefaultHasher::new();
    name.hash(&mut hasher);
    hasher.finish()
}

/// A sensor of a SeRo Systems account.
#[derive(uniffi::Record)]
pub struct SeroSensor {
    pub serial: u64,
    /// Its name, set in SecureTrack: what streams are filtered on.
    pub alias: String,
    /// From its GNSS receiver, when known.
    pub latitude: Option<f64>,
    pub longitude: Option<f64>,
    /// When it was last heard from (ms since 1970).
    pub last_seen: u64,
}

fn sero_client(token: String, aliases: Vec<String>) -> SeroClient {
    // Several TLS providers are linked in (ring, aws-lc): rustls cannot
    // pick one by itself, and panics. Once per process.
    static PROVIDER: std::sync::Once = std::sync::Once::new();
    PROVIDER.call_once(|| {
        let _ = rustls::crypto::ring::default_provider().install_default();
    });
    SeroClient { token, df_filter: vec![], aircraft_filter: vec![], sensor_filter: aliases, jump: None }
}

/// The sensors this token gives access to. Blocking.
#[uniffi::export]
pub fn sero_sensors(token: String) -> Result<Vec<SeroSensor>, BeastError> {
    let runtime = tokio::runtime::Builder::new_current_thread()
        .enable_all()
        .build()
        .map_err(|error| BeastError::Runtime(error.to_string()))?;
    let info = runtime
        .block_on(sero_client(token, vec![]).info())
        .map_err(|error| BeastError::Runtime(error.to_string()))?;
    Ok(info
        .sensor_info
        .into_iter()
        .filter_map(|info| {
            let sensor = info.sensor?;
            let position = info.gnss.and_then(|gnss| gnss.position);
            Some(SeroSensor {
                serial: sensor.serial,
                alias: info.alias,
                latitude: position.map(|p| p.latitude),
                longitude: position.map(|p| p.longitude),
                last_seen: info.last_seen,
            })
        })
        .collect())
}

/// What the decoder is told besides messages.
enum Control {
    /// A receiver's position: its positions decoded around it.
    Reference(u64, Option<Position>),
    /// Where to write what is decoded (Parquet) and the seconds of a
    /// file, or nothing.
    Record(Option<(String, u64)>),
}

/// Travel's jet1090: one decoder for every Beast receiver, added and
/// removed while it runs, a frame heard by several kept once.
#[derive(uniffi::Object)]
pub struct BeastHub {
    runtime: tokio::runtime::Runtime,
    tx: mpsc::Sender<TimedMessage>,
    control: mpsc::UnboundedSender<Control>,
    grids: ClockGrids,
    listener: Arc<dyn BeastListener>,
    /// Running receivers, by the id Travel gives them.
    receivers: Mutex<BTreeMap<String, watch::Sender<bool>>>,
    stop: watch::Sender<bool>,
}

#[uniffi::export]
impl BeastHub {
    #[uniffi::constructor]
    pub fn new(listener: Arc<dyn BeastListener>) -> Result<Arc<Self>, BeastError> {
        let runtime = tokio::runtime::Builder::new_multi_thread()
            .worker_threads(2)
            .thread_name("beast")
            .enable_all()
            .build()
            .map_err(|error| BeastError::Runtime(error.to_string()))?;
        let (stop, stopped) = watch::channel(false);
        let (tx, rx) = mpsc::channel::<TimedMessage>(4096);
        let (deduplicated, rx_decode) = mpsc::channel::<TimedMessage>(4096);
        let (control, rx_control) = mpsc::unbounded_channel();
        let grids = ClockGrids::default();
        let mut dedup_stopped = stopped.clone();
        let dedup_grids = grids.clone();
        runtime.spawn(async move {
            tokio::select! {
                _ = deduplicate_messages(rx, deduplicated, 450, 200, dedup_grids) => {}
                _ = dedup_stopped.changed() => {}
            }
        });
        // The decoder's state is not Send: a thread of its own.
        let decode_listener = listener.clone();
        let mut decode_stopped = stopped.clone();
        std::thread::Builder::new()
            .name("beast-decode".into())
            .spawn(move || {
                let Ok(runtime) = tokio::runtime::Builder::new_current_thread().enable_time().build() else { return };
                runtime.block_on(async move {
                    tokio::select! {
                        _ = decode(rx_decode, rx_control, decode_listener) => {}
                        _ = decode_stopped.changed() => {}
                    }
                });
            })
            .map_err(|error| BeastError::Runtime(error.to_string()))?;
        Ok(Arc::new(Self { runtime, tx, control, grids, listener, receivers: Mutex::new(BTreeMap::new()), stop }))
    }

    /// Starts receiving from a receiver (jet1090's address), its positions
    /// decoded around its own position; `id` names it in `status` and
    /// `remove`. An id already running is replaced.
    /// Writes every message decoded into this directory as jet1090 does
    /// (Parquet, `date=…/`), a file every `interval_seconds` (60 at least);
    /// `None` stops, the open file closed.
    pub fn record(&self, directory: Option<String>, interval_seconds: u64) {
        let _ = self.control.send(Control::Record(directory.map(|d| (d, interval_seconds))));
    }

    pub fn add(&self, id: String, address: String, latitude: Option<f64>, longitude: Option<f64>) -> Result<(), BeastError> {
        let source = source(&address)?;
        self.remove(id.clone());
        let serial = serial(&address);
        let reference = latitude.zip(longitude).map(|(latitude, longitude)| Position { latitude, longitude });
        let _ = self.control.send(Control::Reference(serial, reference));
        let (stop, mut stopped) = watch::channel(false);
        let mut all_stopped = self.stop.subscribe();
        let tx = self.tx.clone();
        let listener = self.listener.clone();
        let grids = self.grids.clone();
        let name = id.clone();
        self.runtime.spawn(async move {
            let status = |status: ConnectionStatus| {
                let text = match status {
                    ConnectionStatus::Connecting => "connecting",
                    ConnectionStatus::Healthy => "connected",
                    ConnectionStatus::Reconnecting => "reconnecting",
                };
                listener.status(name.clone(), text.to_string());
            };
            tokio::select! {
                // Whether the source's clock is GNSS-precise: preferred when merging.
                _ = beast::receiver_with_timing_callback(source, tx, serial, None, status, |precise| {
                    grids.lock().unwrap().insert(serial, precise);
                }) => {}
                _ = stopped.changed() => {}
                _ = all_stopped.changed() => {}
            }
        });
        self.receivers.lock().unwrap().insert(id, stop);
        Ok(())
    }

    /// Starts receiving the frames of these sensors of a SeRo Systems
    /// account (their aliases), each decoded around its GNSS position;
    /// connected again after failures.
    pub fn add_sero(&self, id: String, token: String, aliases: Vec<String>) {
        self.remove(id.clone());
        let (stop, mut stopped) = watch::channel(false);
        let mut all_stopped = self.stop.subscribe();
        let tx = self.tx.clone();
        let control = self.control.clone();
        let listener = self.listener.clone();
        let client = sero_client(token, aliases);
        let name = id.clone();
        self.runtime.spawn(async move {
            let id = name;
            let run = async {
                let mut backoff = Duration::from_secs(1);
                loop {
                    listener.status(id.clone(), "connecting".to_string());
                    if let Ok(info) = client.info().await {
                        for info in info.sensor_info {
                            let (Some(sensor), Some(position)) = (info.sensor, info.gnss.and_then(|gnss| gnss.position)) else { continue };
                            let reference = Position { latitude: position.latitude, longitude: position.longitude };
                            let _ = control.send(Control::Reference(sensor.serial, Some(reference)));
                        }
                    }
                    let connected = || listener.status(id.clone(), "connected".to_string());
                    let failure = match sero::receiver_with_connected_callback(client.clone(), tx.clone(), connected).await {
                        Ok(()) => "closed".to_string(),
                        Err(error) => error.to_string(),
                    };
                    listener.status(id.clone(), format!("error: {failure}"));
                    tokio::time::sleep(backoff).await;
                    backoff = (backoff * 2).min(Duration::from_secs(30));
                }
            };
            tokio::select! {
                _ = run => {}
                _ = stopped.changed() => {}
                _ = all_stopped.changed() => {}
            }
        });
        self.receivers.lock().unwrap().insert(id, stop);
    }

    pub fn remove(&self, id: String) {
        if let Some(stop) = self.receivers.lock().unwrap().remove(&id) {
            let _ = stop.send(true);
        }
    }

    /// Stops everything; the hub is not used afterwards.
    pub fn stop(&self) {
        self.receivers.lock().unwrap().clear();
        let _ = self.stop.send(true);
    }
}

impl Drop for BeastHub {
    fn drop(&mut self) {
        let _ = self.stop.send(true);
    }
}

/// jet1090's chain after deduplication (which decoded the frames):
/// positions, Comm-B; batched to the listener every 100 ms.
async fn decode(
    mut rx: mpsc::Receiver<TimedMessage>,
    mut control: mpsc::UnboundedReceiver<Control>,
    listener: Arc<dyn BeastListener>,
) {
    let mut references = BTreeMap::<u64, Option<Position>>::new();
    let mut aircraft = BTreeMap::<ICAO, AircraftState>::new();
    let update_reference = reference_update_policy(false);
    let mut last_reference_update = 0.0;
    let mut lines = Vec::new();
    let mut tick = tokio::time::interval(Duration::from_millis(100));
    let mut second = tokio::time::interval(Duration::from_secs(1));
    // Per receiver: messages this second, aircraft with when last heard.
    let mut counts = BTreeMap::<u64, u32>::new();
    let mut heard = BTreeMap::<u64, BTreeMap<u32, std::time::Instant>>::new();
    let mut recorder: Option<((String, u64), std::sync::mpsc::Sender<recording::Batch>)> = None;
    let mut rows = Vec::<rs1090::parquet::Row>::new();
    loop {
        tokio::select! {
            Some(control) = control.recv() => match control {
                Control::Reference(serial, reference) => {
                    references.insert(serial, reference);
                }
                Control::Record(directory) => {
                    if recorder.as_ref().map(|(d, _)| d) == directory.as_ref() { continue }
                    if let Some((_, tx)) = recorder.take() {
                        let _ = tx.send(recording::Batch::Rows(std::mem::take(&mut rows)));
                    }
                    rows.clear();
                    if let Some(directory) = directory {
                        let failed = listener.clone();
                        match recording::start(directory.0.clone().into(), directory.1, move |error| failed.status("parquet".into(), format!("error: {error}"))) {
                            Ok(tx) => recorder = Some((directory, tx)),
                            Err(error) => listener.status("parquet".into(), format!("error: {error}")),
                        }
                    }
                }
            },
            message = rx.recv() => {
                let Some(mut message) = message else { break };
                let address = match message.frame.first().map(|b| b >> 3) {
                    Some(11 | 17 | 18) if message.frame.len() >= 4 =>
                        Some(u32::from_be_bytes([0, message.frame[1], message.frame[2], message.frame[3]])),
                    _ => None,
                };
                let now = std::time::Instant::now();
                for sensor in &message.metadata {
                    *counts.entry(sensor.serial).or_default() += 1;
                    if let Some(address) = address {
                        heard.entry(sensor.serial).or_default().insert(address, now);
                    }
                }
                if message.message.is_none() {
                    let Ok((_, decoded)) = Message::from_bytes((&message.frame, 0)) else { continue };
                    message.message = Some(decoded);
                }
                if message.timestamp - last_reference_update > 300.0 {
                    for reference in references.values_mut() {
                        update_global_reference(&aircraft, reference, message.timestamp);
                    }
                    last_reference_update = message.timestamp;
                }
                decode_sensor_position(&mut message, &mut aircraft, &mut references, &update_reference, false);
                if let Some(decoded) = &mut message.message {
                    MessageProcessor::new(decoded, &mut aircraft).sanitize_commb().record_observed_bds().finish();
                }
                if recorder.is_some() {
                    rows.push(rs1090::parquet::Row::from(&message));
                }
                if let Ok(json) = serde_json::to_string(&message) {
                    lines.push(json);
                }
            }
            _ = tick.tick() => {
                if !lines.is_empty() {
                    listener.messages(std::mem::take(&mut lines));
                }
            }
            _ = second.tick() => {
                if let Some((_, tx)) = &recorder {
                    if !rows.is_empty() {
                        let _ = tx.send(recording::Batch::Rows(std::mem::take(&mut rows)));
                    }
                }
                let minute = Duration::from_secs(60);
                for aircraft in heard.values_mut() {
                    aircraft.retain(|_, last| last.elapsed() < minute);
                }
                let serials: std::collections::BTreeSet<u64> = counts.keys().chain(heard.keys()).copied().collect();
                let statistics = serials.into_iter().map(|serial| ReceiverStatistics {
                    serial,
                    messages: counts.get(&serial).copied().unwrap_or(0),
                    aircraft: heard.get(&serial).map_or(0, |a| a.len() as u32),
                }).collect::<Vec<_>>();
                counts.clear();
                heard.retain(|_, aircraft| !aircraft.is_empty());
                if !statistics.is_empty() {
                    listener.statistics(statistics);
                }
            }
        }
    }
    if !lines.is_empty() {
        listener.messages(lines);
    }
    if let Some((_, tx)) = recorder {
        let _ = tx.send(recording::Batch::Rows(rows));
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn addresses() {
        assert!(matches!(source("ws://localhost:9876/1234"), Ok(BeastSource::Websocket(_))));
        assert!(matches!(source("tcp://localhost:30005"), Ok(BeastSource::Tcp(a)) if a == "localhost:30005"));
        assert!(matches!(source("localhost:10003"), Ok(BeastSource::Tcp(_))));
        assert!(matches!(source("udp://:1234"), Ok(BeastSource::Udp(a)) if a == ":1234"));
        assert!(source("rtlsdr://").is_err());
    }

    /// As jet1090 names them: its Parquet files say which receiver heard what.
    #[test]
    fn serials_match_jet1090() {
        assert_eq!(serial("ws://feedme.mode-s.org:9876/40133"), 15062563530181522537);
        assert_eq!(serial("tcp://localhost:30005"), serial("localhost:30005"));
    }

    /// Asks SeRo's server (network): a wrong token is an error, not a panic.
    #[test]
    #[ignore]
    fn sero_with_a_wrong_token() {
        assert!(sero_sensors("not a token".into()).is_err());
    }

    /// TRAVEL_SERO_TOKEN: the sensors of that account (network).
    #[test]
    #[ignore]
    fn sero_sensors_of_a_token() {
        let Ok(token) = std::env::var("TRAVEL_SERO_TOKEN") else { return };
        match sero_sensors(token) {
            Ok(sensors) => for s in sensors { println!("SENSOR {} {:?} {:?} {:?} {}", s.serial, s.alias, s.latitude, s.longitude, s.last_seen) },
            Err(error) => println!("SERO ERROR {error}"),
        }
    }

    struct Collect(Mutex<Vec<String>>);

    impl BeastListener for Collect {
        fn messages(&self, lines: Vec<String>) {
            self.0.lock().unwrap().extend(lines);
        }
        fn status(&self, _: String, _: String) {}
        fn statistics(&self, _: Vec<ReceiverStatistics>) {}
    }

    /// A Beast frame (long Mode S), escaped.
    fn beast(frame: &str) -> Vec<u8> {
        let mut out = vec![0x1a, 0x33];
        let body: Vec<u8> = [0u8; 6].into_iter().chain([0x80]).chain((0..frame.len()).step_by(2).map(|i| {
            u8::from_str_radix(&frame[i..i + 2], 16).unwrap()
        })).collect();
        for byte in body {
            out.push(byte);
            if byte == 0x1a {
                out.push(0x1a);
            }
        }
        out
    }

    /// Two TCP sources sending the same frame: decoded once.
    #[test]
    fn two_sources_deduplicated() {
        use std::io::Write;
        let frame = "8d406b902015a678d4d220aa4bda";
        let servers: Vec<_> = (0..2).map(|_| std::net::TcpListener::bind("127.0.0.1:0").unwrap()).collect();
        let addresses: Vec<String> = servers.iter().map(|s| format!("tcp://{}", s.local_addr().unwrap())).collect();
        let listener = Arc::new(Collect(Mutex::new(Vec::new())));
        let hub = BeastHub::new(listener.clone()).unwrap();
        for (n, address) in addresses.into_iter().enumerate() {
            hub.add(format!("r{n}"), address, Some(43.6), Some(1.36)).unwrap();
        }
        let streams: Vec<_> = servers.iter().map(|s| s.accept().unwrap().0).collect();
        for mut stream in &streams {
            stream.write_all(&beast(frame)).unwrap();
        }
        std::thread::sleep(Duration::from_secs(3));
        hub.stop();
        let lines = listener.0.lock().unwrap();
        assert_eq!(lines.len(), 1, "{lines:?}");
        let json: serde_json::Value = serde_json::from_str(&lines[0]).unwrap();
        assert_eq!(json["icao24"], "406b90");
        assert_eq!(json["callsign"], "EZY85MH");
        assert_eq!(json["metadata"].as_array().unwrap().len(), 2);
    }

    /// Recorded: one Parquet file in date=…/, complete once stopped.
    #[test]
    fn recorded_as_jet1090() {
        use std::io::Write;
        let directory = std::env::temp_dir().join(format!("travel-parquet-{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&directory);
        let server = std::net::TcpListener::bind("127.0.0.1:0").unwrap();
        let listener = Arc::new(Collect(Mutex::new(Vec::new())));
        let hub = BeastHub::new(listener.clone()).unwrap();
        hub.record(Some(directory.to_string_lossy().into_owned()), 600);
        hub.add("r".into(), format!("tcp://{}", server.local_addr().unwrap()), Some(43.6), Some(1.36)).unwrap();
        let mut stream = server.accept().unwrap().0;
        stream.write_all(&beast("8d406b902015a678d4d220aa4bda")).unwrap();
        std::thread::sleep(Duration::from_secs(3));
        hub.stop();
        std::thread::sleep(Duration::from_secs(1));
        let days: Vec<_> = std::fs::read_dir(&directory).unwrap().flatten().map(|e| e.path()).collect();
        assert_eq!(days.len(), 1);
        assert!(days[0].file_name().unwrap().to_string_lossy().starts_with("date="));
        let files: Vec<_> = std::fs::read_dir(&days[0]).unwrap().flatten().map(|e| e.file_name().to_string_lossy().into_owned()).collect();
        assert_eq!(files.len(), 1, "{files:?}");
        assert!(files[0].ends_with(".parquet"), "{files:?}");
        println!("PARQUET {}", days[0].join(&files[0]).display());
    }
}
