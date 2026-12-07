//! Desktop audio: the default sink's monitor is captured on the host (desktop
//! speakers keep playing), Opus-encoded by a fixed embedded helper on one
//! long-lived exec channel of the verified SSH connection, and handed to Kotlin
//! through a bounded drop-oldest ring that it polls.
//!
//! The channel's incoming side is drained continuously and synchronously:
//! russh delivers every channel message into a small per-channel queue from the
//! connection's single reader task, so an undrained audio channel would stall
//! video as well. Packets are therefore never awaited into anything; when the
//! ring is full the oldest packet is dropped. SSH gives the host no
//! back-pressure (the client reopens the window on arrival), so the helper keeps
//! its own output small and the ring drops packets that arrive too late to be
//! worth playing (see [`Ring`]). Audio never ends the video session: every
//! failure only stops audio.
//!
//! Every helper start belongs to a run, numbered by `setAudio(true)`; status
//! events carry it, so Kotlin can ignore a late status from a run it has
//! already replaced. Once a channel open has been sent it is always seen
//! through to an explicit close, even if audio is turned off meanwhile:
//! russh does not close a dropped `Channel`, and each leak would hold one of
//! sshd's session slots (and possibly a running helper) until disconnect.
use russh::{client, ChannelMsg, ChannelReadHalf, ChannelWriteHalf};
use std::collections::VecDeque;
use std::sync::Mutex;
use std::time::{Duration, Instant};
use tokio::sync::{mpsc, watch, Notify};

/// Event tag for audio status: `[16][state u8][run u32 LE][UTF-8 fixed message]`.
pub const STATUS_EVENT: u8 = 16;
/// Packets held for Kotlin: 32 x 10 ms. Beyond this the oldest is dropped.
pub const RING: usize = 32;
/// Largest single-frame Opus packet.
pub const MAX_OPUS: usize = 1275;
/// JNI packet header: `[sequence u32 LE][flags u8]`.
pub const PACKET_HEADER: usize = 5;
/// Largest audio record payload: sequence, flags and one Opus packet.
pub const MAX_RECORD: usize = PACKET_HEADER + MAX_OPUS;
/// The helper's first line. Exactly this format is supported.
pub const HEADER: &[u8] = b"SIGIL-AUDIO 1 opus 48000 2 480";
/// JNI packet flag: one or more packets before this one are missing (sequence
/// gap, dropped as too old, or dropped because Kotlin fell behind). Play on;
/// Opus resynchronises.
pub const DISCONTINUITY: u8 = 1;
/// JNI packet flag: first packet of a new encoder stream. Reset the decoder and
/// the jitter buffer before decoding it.
pub const RESTART: u8 = 2;
/// Helper record flag: the helper's first packet (a fresh encoder). Only the
/// first audio record of a helper lifetime may carry it.
pub const HELPER_FIRST: u8 = 1;
/// Helper record flag: packets before this one were dropped by the helper or
/// not captured (a restarted capture).
pub const HELPER_GAP: u8 = 2;
/// Unrecognised output tolerated before the header (login-shell banners, motd).
pub const STRAY_LINES: usize = 64;
pub const STRAY_BYTES: usize = 16 * 1024;
/// A packet is dropped instead of queued when it arrives this much later than
/// the stream's timeline predicts (see [`Ring`]).
pub const MAX_AGE: Duration = Duration::from_millis(300);
/// How fast the timeline's reference may move later on its own, as a divisor
/// of elapsed time: 1 ms per second, ten times the worst clock drift between
/// desktop and phone (100 ppm), yet negligible against a stalled backlog.
const CREEP_DIVISOR: i64 = 1000;
/// Every packet too old for this long without the lateness improving by at
/// least [`IMPROVING`]: the network delay itself has grown and stays (a slowly
/// draining backlog keeps improving). The timeline is rebased to it.
const REBASE: Duration = Duration::from_secs(2);
const IMPROVING: i64 = 10_000;
/// Desktop time per sequence number.
const FRAME_US: i64 = 10_000;

/// Timeouts of one helper lifetime; tests shorten them.
#[derive(Clone, Copy, Debug)]
struct Timing {
    /// From the channel open to the helper's streaming status. The helper
    /// itself gives up on a silent capture after 4 s and reports it.
    startup: Duration,
    /// No helper output at all for this long while streaming: the helper or its
    /// channel is stuck (silence is sent too, 100 packets/s). The helper itself
    /// restarts a capture that stalls for 1.5 s; this is far longer than that,
    /// than the pauses (up to 5 s) that video back-pressure can put on every
    /// channel of the connection, and than the multi-second freezes of the
    /// whole connection that Wi-Fi loss causes (measured on a phone streaming
    /// to Bluetooth earbuds: 0.4-0.6 s of loss froze it for 3-8 s by TCP
    /// back-off). Audio then simply resumes with the connection.
    quiet: Duration,
}
impl Default for Timing {
    fn default() -> Self {
        Self {
            startup: Duration::from_secs(10),
            quiet: Duration::from_secs(30),
        }
    }
}

/// Event 16 state byte.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
#[repr(u8)]
pub enum State {
    /// Turned off on request. Audio may be turned on again.
    Stopped = 0,
    /// The helper channel is opening.
    Starting = 1,
    /// Capture is running and packets are flowing.
    Streaming = 2,
    /// The desktop lacks something audio needs; turning it on again will not help.
    Unavailable = 3,
    /// Audio stopped by itself; turning it on again may help.
    Failed = 4,
}

pub const STARTING: &str = "Desktop audio starting";
pub const STREAMING: &str = "Desktop audio on";
pub const STOPPED: &str = "Desktop audio off";
pub const NO_PYTHON: &str = "Desktop audio needs python3 on the desktop";
pub const NO_PW_RECORD: &str = "Desktop audio needs PipeWire's pw-record on the desktop";
pub const NO_STDBUF: &str = "Desktop audio needs stdbuf (coreutils) on the desktop";
pub const NO_OPUS: &str = "Desktop audio needs libopus on the desktop";
pub const CAPTURE_FAILED: &str = "Desktop audio capture failed on the desktop";
pub const ENCODER_FAILED: &str = "Desktop audio encoder failed on the desktop";
pub const START_FAILED: &str = "Desktop audio could not start on the desktop";
pub const HELPER_STOPPED: &str = "Desktop audio stopped on the desktop";
pub const STALLED: &str = "Desktop audio stalled on the desktop";
pub const INVALID: &str = "Desktop audio stream from the desktop was invalid";

/// Helper status codes map to fixed client text; host output is never forwarded.
/// Code 1 is the only non-terminal status.
pub fn helper_status(code: u8) -> Option<(State, &'static str)> {
    match code {
        1 => Some((State::Streaming, STREAMING)),
        2 => Some((State::Unavailable, NO_PW_RECORD)),
        3 => Some((State::Unavailable, NO_STDBUF)),
        4 => Some((State::Unavailable, NO_OPUS)),
        5 => Some((State::Failed, CAPTURE_FAILED)),
        6 => Some((State::Failed, ENCODER_FAILED)),
        _ => None,
    }
}

pub fn status_event(state: State, run: u32, message: &str) -> Vec<u8> {
    let mut event = Vec::with_capacity(6 + message.len());
    event.extend_from_slice(&[STATUS_EVENT, state as u8]);
    event.extend_from_slice(&run.to_le_bytes());
    event.extend_from_slice(message.as_bytes());
    event
}

/// One parsed helper record.
#[derive(Debug, PartialEq, Eq)]
pub enum Record<'a> {
    Audio {
        sequence: u32,
        flags: u8,
        opus: &'a [u8],
    },
    Status(u8),
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Fault {
    /// More than the stray budget arrived before the header.
    Stray,
    /// A malformed header or record; the stream cannot be trusted further.
    Invalid,
}

/// Incremental parser for the helper's stdout. Before the header it reads lines
/// within a fixed budget; a line ending in [`HEADER`] starts the binary records
/// `[type u8][length u16 LE][payload]`. Lengths are validated from the 3-byte
/// prefix before any payload is buffered, so memory stays at one record.
#[derive(Default)]
pub struct Parser {
    header: bool,
    /// The last `HEADER.len()` bytes of the current pre-header line.
    tail: VecDeque<u8>,
    length: usize,
    stray_lines: usize,
    stray_bytes: usize,
    /// The record being assembled (prefix plus payload), at most 3 + MAX_RECORD.
    record: Vec<u8>,
    /// An audio record has been seen: a later "first packet" flag is invalid.
    audio: bool,
}

impl Parser {
    pub fn started(&self) -> bool {
        self.header
    }
    pub fn feed(&mut self, mut data: &[u8], mut on: impl FnMut(Record<'_>)) -> Result<(), Fault> {
        while !self.header {
            let Some((&byte, rest)) = data.split_first() else {
                return if self.stray_bytes + self.length <= STRAY_BYTES {
                    Ok(())
                } else {
                    Err(Fault::Stray)
                };
            };
            data = rest;
            if byte != b'\n' {
                if self.tail.len() == HEADER.len() {
                    self.tail.pop_front();
                }
                self.tail.push_back(byte);
                self.length += 1;
                continue;
            }
            if self.tail.iter().eq(HEADER.iter()) {
                // Anything before the header on its line is unterminated shell output.
                self.header = true;
                self.stray_bytes += self.length - HEADER.len();
            } else {
                self.stray_lines += 1;
                self.stray_bytes += self.length + 1;
            }
            self.tail.clear();
            self.length = 0;
            if self.stray_lines > STRAY_LINES || self.stray_bytes > STRAY_BYTES {
                return Err(Fault::Stray);
            }
        }
        while !data.is_empty() {
            if self.record.len() < 3 {
                let take = (3 - self.record.len()).min(data.len());
                self.record.extend_from_slice(&data[..take]);
                data = &data[take..];
                if self.record.len() < 3 {
                    break;
                }
                let length = usize::from(u16::from_le_bytes([self.record[1], self.record[2]]));
                let valid = match self.record[0] {
                    1 => (PACKET_HEADER + 1..=MAX_RECORD).contains(&length),
                    2 => length == 1,
                    _ => false,
                };
                if !valid {
                    return Err(Fault::Invalid);
                }
            }
            let length = usize::from(u16::from_le_bytes([self.record[1], self.record[2]]));
            let take = (3 + length - self.record.len()).min(data.len());
            self.record.extend_from_slice(&data[..take]);
            data = &data[take..];
            if self.record.len() < 3 + length {
                break;
            }
            let payload = &self.record[3..];
            if self.record[0] == 1 {
                let flags = payload[4];
                // Unknown flags, or a second "first packet" (which would reset
                // the phone's decoder and jitter buffer on every record).
                if flags & !(HELPER_FIRST | HELPER_GAP) != 0
                    || (self.audio && flags & HELPER_FIRST != 0)
                {
                    return Err(Fault::Invalid);
                }
                self.audio = true;
                on(Record::Audio {
                    sequence: u32::from_le_bytes([payload[0], payload[1], payload[2], payload[3]]),
                    flags,
                    opus: &payload[PACKET_HEADER..],
                });
            } else {
                let code = payload[0];
                if helper_status(code).is_none() {
                    return Err(Fault::Invalid);
                }
                on(Record::Status(code));
            }
            self.record.clear();
        }
        Ok(())
    }
}

/// Where the stream's packets are expected to arrive. Each sequence number is
/// 10 ms of desktop time, so `arrival - sequence x 10 ms` is constant for
/// packets that arrive on time and grows by however late a packet is. The
/// reference is the smallest such offset seen, allowed to move later by itself
/// only slowly (see [`CREEP_DIVISOR`]) or by a rebase (see [`REBASE`]).
#[derive(Debug)]
struct Timeline {
    epoch: Instant,
    last: u32,
    /// Unwrapped sequence of `last`.
    sequence: i64,
    /// Reference offset and when it was last updated, in µs since `epoch`.
    floor: i64,
    at: i64,
    /// While every packet is too old: the least lateness seen and when it last
    /// improved, in µs since `epoch`.
    stale: Option<(i64, i64)>,
}
impl Timeline {
    fn new(sequence: u32, now: Instant) -> Self {
        Self {
            epoch: now,
            last: sequence,
            sequence: 0,
            floor: 0,
            at: 0,
            stale: None,
        }
    }
    /// Whether this packet arrived too late to be worth playing.
    fn too_old(&mut self, sequence: u32, now: Instant) -> bool {
        let now = i64::try_from(now.saturating_duration_since(self.epoch).as_micros())
            .unwrap_or(i64::MAX / 4);
        self.sequence += i64::from(sequence.wrapping_sub(self.last) as i32);
        self.last = sequence;
        let offset = now - self.sequence * FRAME_US;
        self.floor = (self.floor + (now - self.at).max(0) / CREEP_DIVISOR).min(offset);
        self.at = now;
        let lateness = offset - self.floor;
        if lateness <= MAX_AGE.as_micros() as i64 {
            self.stale = None;
            return false;
        }
        let (best, improved) = match self.stale {
            Some((best, improved)) if lateness > best - IMPROVING => (best, improved),
            _ => (lateness, now),
        };
        if now - improved >= REBASE.as_micros() as i64 {
            // A lasting increase in delay, not a backlog: follow it.
            self.floor = offset;
            self.stale = None;
            return false;
        }
        self.stale = Some((best, improved));
        true
    }
}

/// Bounded drop-oldest packet ring, already in JNI packet form.
///
/// It also bounds how old queued audio can be. SSH gives the desktop no
/// back-pressure, so after a network stall the backlog in sshd and TCP arrives
/// ahead of fresh data, possibly slowly. Packets arriving more than
/// [`MAX_AGE`] later than the stream's timeline predicts are dropped on
/// arrival, and the next kept packet is flagged as a discontinuity.
#[derive(Default, Debug)]
pub struct Ring {
    packets: VecDeque<Vec<u8>>,
    expected: Option<u32>,
    /// The next packet starts a new encoder stream.
    restart: bool,
    /// Packets before the next one were dropped as too old.
    gap: bool,
    timeline: Option<Timeline>,
    dropped: u64,
    stale: u64,
}

impl Ring {
    pub fn push(&mut self, sequence: u32, helper_flags: u8, opus: &[u8], now: Instant) {
        let first = self.restart || helper_flags & HELPER_FIRST != 0;
        if first || self.timeline.is_none() {
            self.timeline = Some(Timeline::new(sequence, now));
        } else if let Some(timeline) = &mut self.timeline {
            if timeline.too_old(sequence, now) {
                self.stale += 1;
                self.gap = true;
                return;
            }
        }
        let mut flags = 0;
        // The helper's first packet is a fresh encoder too.
        if first {
            flags |= RESTART;
        } else if self.gap || helper_flags & HELPER_GAP != 0 || self.expected != Some(sequence) {
            flags |= DISCONTINUITY;
        }
        self.restart = false;
        self.gap = false;
        self.expected = Some(sequence.wrapping_add(1));
        if self.packets.len() >= RING {
            let oldest = self.packets.pop_front().expect("ring is full");
            self.dropped += 1;
            // The new head follows a gap, and inherits a reset it would otherwise skip.
            if let Some(head) = self.packets.front_mut() {
                head[4] |= DISCONTINUITY | (oldest[4] & RESTART);
            }
        }
        let mut packet = Vec::with_capacity(PACKET_HEADER + opus.len());
        packet.extend_from_slice(&sequence.to_le_bytes());
        packet.push(flags);
        packet.extend_from_slice(opus);
        self.packets.push_back(packet);
    }
    pub fn pop(&mut self) -> Option<Vec<u8>> {
        self.packets.pop_front()
    }
    pub fn len(&self) -> usize {
        self.packets.len()
    }
    pub fn is_empty(&self) -> bool {
        self.packets.is_empty()
    }
    pub fn dropped(&self) -> u64 {
        self.dropped
    }
    /// Packets dropped on arrival because they were too old to play.
    pub fn stale(&self) -> u64 {
        self.stale
    }
    /// Discards everything; the next packet is marked as a restart.
    fn reset(&mut self) {
        self.packets.clear();
        self.expected = None;
        self.restart = true;
        self.gap = false;
        self.timeline = None;
    }
}

struct Shared {
    want: bool,
    closed: bool,
    /// The latest run requested by `set(true)`; statuses carry it.
    run: u32,
    /// The run whose helper is reading; packets are accepted only for the
    /// current run.
    live: Option<u32>,
    ring: Ring,
}
/// Shared between JNI and the session worker; JNI calls never block on IO.
pub struct Audio {
    state: Mutex<Shared>,
    wake: Notify,
}
impl Default for Audio {
    fn default() -> Self {
        Self::new()
    }
}
impl Audio {
    pub fn new() -> Self {
        Self {
            state: Mutex::new(Shared {
                want: false,
                closed: false,
                run: 0,
                live: None,
                ring: Ring::default(),
            }),
            wake: Notify::new(),
        }
    }
    fn lock(&self) -> std::sync::MutexGuard<'_, Shared> {
        self.state
            .lock()
            .unwrap_or_else(|poison| poison.into_inner())
    }
    /// Turns audio on or off. Idempotent; None once the session is closing or
    /// finished. Turning it on (from off) starts a new run; the current run
    /// number is returned. Off discards every queued packet at once.
    pub fn set(&self, on: bool) -> Option<u32> {
        let mut state = self.lock();
        if state.closed {
            return None;
        }
        if state.want != on {
            state.want = on;
            if on {
                // Positive in Java's int; 0 is never a run.
                state.run = if state.run >= i32::MAX as u32 { 1 } else { state.run + 1 };
            }
            state.ring.reset();
            let run = state.run;
            drop(state);
            self.wake.notify_one();
            return Some(run);
        }
        Some(state.run)
    }
    /// The oldest queued packet, `[sequence u32 LE][flags u8][Opus packet]`.
    pub fn poll(&self) -> Option<Vec<u8>> {
        self.lock().ring.pop()
    }
    /// Permanent; later calls fail and the ring is released.
    pub fn close(&self) {
        let mut state = self.lock();
        state.closed = true;
        state.want = false;
        state.ring = Ring::default();
        drop(state);
        self.wake.notify_one();
    }
    /// The run waiting to be served, if audio is on.
    fn requested(&self) -> Option<u32> {
        let state = self.lock();
        (state.want && !state.closed).then_some(state.run)
    }
    /// Audio is still on for this run (not turned off, nor off and on again).
    fn wanted(&self, run: u32) -> bool {
        self.requested() == Some(run)
    }
    /// A helper lifetime is starting: nothing stale may be played.
    fn begin(&self, run: u32) {
        let mut state = self.lock();
        state.live = Some(run);
        state.ring.reset();
    }
    /// The helper is ending; whatever it still sends while it drains is not played,
    /// even if audio is turned on again meanwhile.
    fn finish(&self) {
        self.lock().live = None;
    }
    /// Audio stopped by itself: it stays off until explicitly turned on again.
    /// A newer run that Kotlin already asked for is left alone.
    fn give_up(&self, run: u32) {
        let mut state = self.lock();
        if state.run == run && state.want {
            state.want = false;
            state.ring.reset();
        }
    }
    /// Never blocks on anything but this short lock. Packets arriving after
    /// audio was turned off, or for a run that is not current, are discarded.
    fn push(&self, sequence: u32, flags: u8, opus: &[u8], now: Instant) {
        let mut state = self.lock();
        if state.want && !state.closed && state.live == Some(state.run) {
            state.ring.push(sequence, flags, opus, now);
        }
    }
    #[cfg(test)]
    fn queued(&self) -> usize {
        self.lock().ring.len()
    }
}

fn command() -> String {
    // Only the compile-time script is shell-quoted; no client data is in argv.
    format!(
        "python3 -c '{}'",
        include_str!("audio_helper.py").replace('\'', "'\\''")
    )
}

/// The status Kotlin has not taken yet. Only the latest matters (Kotlin acts on
/// the newest status of its current run), so a newer one replaces it. It is
/// held until delivered, never timed out, and delivery is always a select
/// branch beside the channel reader, so it never holds up the connection.
type Notice = Option<Vec<u8>>;
fn notice(slot: &mut Notice, state: State, run: u32, message: &str) {
    *slot = Some(status_event(state, run, message));
}
fn deliver(permit: Result<mpsc::Permit<'_, Vec<u8>>, mpsc::error::SendError<()>>, slot: &mut Notice) {
    match (permit, slot.take()) {
        (Ok(permit), Some(event)) => permit.send(event),
        _ => {} // the session is gone, or nothing to send
    }
}
/// Hands the held status over at once when the event queue has room, so
/// statuses arrive in order whenever Kotlin keeps up.
fn hand_over(events: &mpsc::Sender<Vec<u8>>, slot: &mut Notice) {
    if slot.is_some() {
        match events.try_reserve() {
            Ok(permit) => deliver(Ok(permit), slot),
            Err(mpsc::error::TrySendError::Closed(())) => *slot = None,
            Err(mpsc::error::TrySendError::Full(())) => {}
        }
    }
}

#[derive(Debug, PartialEq, Eq)]
enum Ending {
    /// The session is ending: say nothing.
    Cancelled,
    /// Turned off on request (or off and on again: a newer run follows).
    Off,
    /// A terminal status was already reported.
    Reported,
    Failed(State, &'static str),
}

/// EOF ends the helper, whose capture child dies with it. Keep draining while
/// it does, so the connection never waits on this channel, then close. Neither
/// message is abandoned unsent unless the session itself is ending (the
/// disconnect then ends everything).
async fn shut(
    mut reader: ChannelReadHalf,
    writer: ChannelWriteHalf<client::Msg>,
    stop: &mut watch::Receiver<bool>,
) {
    let mut ending = stop.clone();
    let _ = tokio::time::timeout(Duration::from_millis(300), async {
        let _ = tokio::join!(
            async {
                tokio::select! {
                    biased;
                    _ = writer.eof() => {}
                    _ = crate::session::cancelled(&mut ending) => {}
                }
            },
            async { while !matches!(reader.wait().await, Some(ChannelMsg::Close) | None) {} },
        );
    })
    .await;
    // Undrained messages now fail fast inside russh instead of queueing.
    drop(reader);
    tokio::select! {
        biased;
        _ = writer.close() => {}
        _ = crate::session::cancelled(stop) => {}
    }
}

/// One helper lifetime for `run`. The status Kotlin should see next is left in
/// `notice`.
///
/// The select loops never await anything but their branches: incoming channel
/// messages are parsed synchronously into the ring, and status delivery is a
/// branch polled alongside the reader. So the audio channel is always drained
/// and can never back-pressure the shared SSH connection.
async fn helper<H: client::Handler>(
    handle: &client::Handle<H>,
    audio: &Audio,
    run: u32,
    events: &mpsc::Sender<Vec<u8>>,
    notice: &mut Notice,
    stop: &mut watch::Receiver<bool>,
    timing: Timing,
) -> Ending {
    let startup = tokio::time::sleep(timing.startup);
    tokio::pin!(startup);
    // Once sent, the open is seen through (see the module comment): turning
    // audio off meanwhile is only remembered, and a startup timeout reports
    // the failure at once but still waits for the channel so it can be closed.
    let (mut off, mut reported) = (false, false);
    let opening = handle.channel_open_session();
    tokio::pin!(opening);
    let opened = loop {
        hand_over(events, notice);
        tokio::select! {
            biased;
            _ = crate::session::cancelled(stop) => return Ending::Cancelled,
            opened = &mut opening => break opened.ok(),
            _ = audio.wake.notified(), if !off => off = !audio.wanted(run),
            permit = events.reserve(), if notice.is_some() => deliver(permit, notice),
            _ = &mut startup, if !reported => {
                reported = true;
                audio.give_up(run);
                self::notice(notice, State::Failed, run, START_FAILED);
            }
        }
    };
    let Some(channel) = opened else {
        return match (reported, off) {
            (true, _) => Ending::Reported,
            (false, true) => Ending::Off,
            (false, false) => Ending::Failed(State::Failed, START_FAILED),
        };
    };
    let (mut reader, writer) = channel.split();
    if reported || off || !audio.wanted(run) {
        // Nothing was executed; closing the channel is enough.
        shut(reader, writer, stop).await;
        return if reported { Ending::Reported } else { Ending::Off };
    }
    // Sending exec only queues a message for the connection; it is not
    // abandoned midway either.
    let sent = tokio::select! {
        biased;
        _ = crate::session::cancelled(stop) => return Ending::Cancelled,
        sent = writer.exec(true, command()) => sent.is_ok(),
    };
    if !sent {
        shut(reader, writer, stop).await;
        return Ending::Failed(State::Failed, START_FAILED);
    }
    let mut parser = Parser::default();
    let (mut streaming, mut reported) = (false, false);
    let mut exit = None;
    let quiet = tokio::time::sleep(timing.quiet);
    tokio::pin!(quiet);
    let ending = loop {
        hand_over(events, notice);
        tokio::select! {
            _ = crate::session::cancelled(stop) => break Ending::Cancelled,
            _ = audio.wake.notified() => if !audio.wanted(run) { break Ending::Off },
            message = reader.wait() => match message {
                Some(ChannelMsg::Success) => {}
                Some(ChannelMsg::Failure) => break Ending::Failed(State::Failed, START_FAILED),
                Some(ChannelMsg::Data { data }) => {
                    let now = Instant::now();
                    quiet.as_mut().reset(tokio::time::Instant::from_std(now) + timing.quiet);
                    let fed = parser.feed(&data, |record| match record {
                        Record::Audio { sequence, flags, opus } => audio.push(sequence, flags, opus, now),
                        Record::Status(code) => {
                            let (state, message) = helper_status(code).expect("validated by the parser");
                            if state == State::Streaming {
                                if !streaming { self::notice(notice, state, run, message); }
                                streaming = true;
                            } else if !reported {
                                reported = true;
                                self::notice(notice, state, run, message);
                            }
                        }
                    });
                    match fed {
                        _ if reported => break Ending::Reported,
                        Ok(()) => {}
                        Err(Fault::Stray) => break Ending::Failed(State::Failed, START_FAILED),
                        Err(Fault::Invalid) => break Ending::Failed(State::Failed, INVALID),
                    }
                }
                Some(ChannelMsg::ExitStatus { exit_status }) => exit = Some(exit_status),
                Some(ChannelMsg::Close) | None => break if streaming {
                    Ending::Failed(State::Failed, HELPER_STOPPED)
                } else if exit == Some(127) && !parser.started() {
                    Ending::Failed(State::Unavailable, NO_PYTHON)
                } else {
                    Ending::Failed(State::Failed, START_FAILED)
                },
                _ => {} // stderr is intentionally not retained or exposed.
            },
            permit = events.reserve(), if notice.is_some() => deliver(permit, notice),
            _ = &mut startup, if !streaming => break Ending::Failed(State::Failed, START_FAILED),
            _ = &mut quiet, if streaming => break Ending::Failed(State::Failed, STALLED),
        }
    };
    audio.finish();
    shut(reader, writer, stop).await;
    ending
}

/// Runs until `stop` is set, starting the helper whenever audio is turned on
/// and stopping it when audio is turned off. Never ends the session: it returns
/// only once stopped, within roughly 500 ms.
pub async fn run<H: client::Handler>(
    handle: &client::Handle<H>,
    audio: &Audio,
    events: mpsc::Sender<Vec<u8>>,
    stop: watch::Receiver<bool>,
) {
    run_with(handle, audio, events, stop, Timing::default()).await
}

async fn run_with<H: client::Handler>(
    handle: &client::Handle<H>,
    audio: &Audio,
    events: mpsc::Sender<Vec<u8>>,
    mut stop: watch::Receiver<bool>,
    timing: Timing,
) {
    let mut notice: Notice = None;
    loop {
        let run = loop {
            if let Some(run) = audio.requested() {
                break run;
            }
            hand_over(&events, &mut notice);
            tokio::select! {
                biased;
                _ = crate::session::cancelled(&mut stop) => { audio.close(); return; }
                _ = audio.wake.notified() => {}
                permit = events.reserve(), if notice.is_some() => deliver(permit, &mut notice),
            }
        };
        audio.begin(run);
        self::notice(&mut notice, State::Starting, run, STARTING);
        let ending = helper(handle, audio, run, &events, &mut notice, &mut stop, timing).await;
        match ending {
            Ending::Cancelled => break,
            Ending::Off => self::notice(&mut notice, State::Stopped, run, STOPPED),
            Ending::Reported => audio.give_up(run),
            Ending::Failed(state, message) => {
                audio.give_up(run);
                self::notice(&mut notice, state, run, message);
            }
        }
        if *stop.borrow() {
            break;
        }
    }
    audio.close();
}

#[cfg(test)]
mod tests {
    use super::*;

    fn audio_record(sequence: u32, flags: u8, opus: &[u8]) -> Vec<u8> {
        let mut out = vec![1];
        out.extend_from_slice(&((PACKET_HEADER + opus.len()) as u16).to_le_bytes());
        out.extend_from_slice(&sequence.to_le_bytes());
        out.push(flags);
        out.extend_from_slice(opus);
        out
    }
    fn status_record(code: u8) -> Vec<u8> {
        vec![2, 1, 0, code]
    }
    fn header() -> Vec<u8> {
        let mut out = HEADER.to_vec();
        out.push(b'\n');
        out
    }
    #[derive(Debug, PartialEq, Eq)]
    enum Owned {
        Audio(u32, u8, Vec<u8>),
        Status(u8),
    }
    fn feed(parser: &mut Parser, data: &[u8]) -> (Result<(), Fault>, Vec<Owned>) {
        let mut seen = Vec::new();
        let result = parser.feed(data, |record| {
            seen.push(match record {
                Record::Audio {
                    sequence,
                    flags,
                    opus,
                } => Owned::Audio(sequence, flags, opus.to_vec()),
                Record::Status(code) => Owned::Status(code),
            })
        });
        (result, seen)
    }

    #[test]
    fn records_parse_across_arbitrary_chunk_boundaries() {
        let mut stream = header();
        stream.extend(status_record(1));
        stream.extend(audio_record(0, 1, &[0xfc, 0xff, 0xfe]));
        stream.extend(audio_record(1, 0, &[7; MAX_OPUS]));
        stream.extend(audio_record(u32::MAX, 0, &[9]));
        let expected = vec![
            Owned::Status(1),
            Owned::Audio(0, 1, vec![0xfc, 0xff, 0xfe]),
            Owned::Audio(1, 0, vec![7; MAX_OPUS]),
            Owned::Audio(u32::MAX, 0, vec![9]),
        ];
        for chunk in [1, 2, 3, 5, 7, 64, 1000, stream.len()] {
            let mut parser = Parser::default();
            let mut seen = Vec::new();
            for piece in stream.chunks(chunk) {
                let (result, mut got) = feed(&mut parser, piece);
                assert_eq!(result, Ok(()), "chunk {chunk}");
                seen.append(&mut got);
            }
            assert_eq!(seen, expected, "chunk {chunk}");
            assert!(parser.record.is_empty());
        }
    }

    #[test]
    fn record_bounds_are_strict() {
        let bad: Vec<Vec<u8>> = vec![
            vec![0, 1, 0, 0], // unknown type
            vec![3, 1, 0, 0], // unknown type
            vec![1, 5, 0],    // audio without Opus bytes
            vec![1, 0, 0],    // empty audio
            {
                let mut r = vec![1];
                r.extend_from_slice(&((MAX_RECORD + 1) as u16).to_le_bytes());
                r
            }, // Opus packet longer than 1275 bytes
            vec![1, 0xff, 0xff], // u16 max
            vec![2, 0, 0],    // empty status
            vec![2, 2, 0, 1, 1], // long status
            status_record(0), // unknown status code
            status_record(7),
            status_record(255),
        ];
        for record in bad {
            let mut parser = Parser::default();
            let mut stream = header();
            stream.extend(&record);
            let (result, seen) = feed(&mut parser, &stream);
            assert_eq!(result, Err(Fault::Invalid), "{record:?}");
            assert!(seen.is_empty(), "{record:?}");
            // Rejected from the prefix alone: no payload was buffered.
            assert!(parser.record.len() <= 3 + 1);
        }
        // The largest legal record is accepted.
        let mut parser = Parser::default();
        let mut stream = header();
        stream.extend(audio_record(5, 0, &[1; MAX_OPUS]));
        let (result, seen) = feed(&mut parser, &stream);
        assert_eq!(result, Ok(()));
        assert_eq!(seen.len(), 1);
    }

    #[test]
    fn header_must_match_exactly() {
        for header in [
            &b"SIGIL-AUDIO 2 opus 48000 2 480\n"[..],
            b"SIGIL-AUDIO 1 pcm 48000 2 480\n",
            b"SIGIL-AUDIO 1 opus 44100 2 480\n",
            b"SIGIL-AUDIO 1 opus 48000 2 480 \n",
            b"sigil-audio 1 opus 48000 2 480\n",
        ] {
            let mut parser = Parser::default();
            let mut stream = header.to_vec();
            stream.extend(status_record(1));
            let (result, seen) = feed(&mut parser, &stream);
            assert_eq!(
                result,
                Ok(()),
                "binary bytes count as one stray line at most"
            );
            assert!(seen.is_empty() && !parser.started(), "{header:?}");
        }
    }

    #[test]
    fn stray_lines_before_the_header_are_ignored_within_a_budget() {
        let mut parser = Parser::default();
        let long = vec![b'#'; 4000];
        assert_eq!(
            feed(&mut parser, b"Welcome to omarchy\nLast login: x\r\n"),
            (Ok(()), vec![])
        );
        assert_eq!(feed(&mut parser, &long), (Ok(()), vec![]));
        assert_eq!(feed(&mut parser, b"\n"), (Ok(()), vec![]));
        // A banner without a final newline, directly followed by the header.
        let mut stream = b"fish: no newline here ".to_vec();
        stream.extend(header());
        stream.extend(status_record(1));
        assert_eq!(feed(&mut parser, &stream), (Ok(()), vec![Owned::Status(1)]));
        assert!(parser.started());
        // After the header, text is no longer tolerated.
        assert_eq!(feed(&mut parser, b"motd\n").0, Err(Fault::Invalid));

        // CRLF after the header is not the header.
        let mut parser = Parser::default();
        let mut crlf = HEADER.to_vec();
        crlf.extend_from_slice(b"\r\n");
        assert_eq!(feed(&mut parser, &crlf), (Ok(()), vec![]));
        assert!(!parser.started());

        // Too many lines, too many bytes, or one endless line: give up.
        let mut parser = Parser::default();
        assert_eq!(feed(&mut parser, &b"x\n".repeat(STRAY_LINES)).0, Ok(()));
        assert_eq!(feed(&mut parser, b"x\n").0, Err(Fault::Stray));
        let mut parser = Parser::default();
        assert_eq!(feed(&mut parser, &vec![b'x'; STRAY_BYTES]).0, Ok(()));
        assert_eq!(
            feed(&mut parser, b"x").0,
            Err(Fault::Stray),
            "unterminated bytes count"
        );
        assert!(parser.tail.len() <= HEADER.len(), "memory stays bounded");
    }

    #[test]
    fn ring_drops_oldest_and_marks_the_gap() {
        let mut ring = Ring {
            restart: true,
            ..Ring::default()
        };
        let now = Instant::now();
        for sequence in 0..RING as u32 + 10 {
            ring.push(sequence, u8::from(sequence == 0), &[sequence as u8], now);
            assert!(ring.len() <= RING);
        }
        assert_eq!(ring.len(), RING);
        assert_eq!(ring.dropped(), 10);
        let head = ring.pop().unwrap();
        assert_eq!(
            u32::from_le_bytes(head[..4].try_into().unwrap()),
            10,
            "newest kept"
        );
        // The dropped first packet's reset is inherited, plus the gap.
        assert_eq!(head[4], DISCONTINUITY | RESTART);
        assert_eq!(head[5], 10);
        let next = ring.pop().unwrap();
        assert_eq!(next[4], 0);
        assert_eq!(next.len(), PACKET_HEADER + 1);
        while let Some(packet) = ring.pop() {
            assert_eq!(packet[4], 0);
        }
        assert!(ring.is_empty());
    }

    #[test]
    fn ring_flags_sequence_gaps_and_restarts() {
        let mut ring = Ring::default();
        ring.reset();
        let now = Instant::now();
        ring.push(7, 0, &[1], now);
        ring.push(8, 0, &[1], now);
        ring.push(10, 0, &[1], now); // 9 never arrived
        ring.push(11, HELPER_GAP, &[1], now); // the helper dropped or missed audio before 11
        ring.push(12, 0, &[1], now);
        ring.push(u32::MAX, 0, &[1], now); // backwards: not the expected next
        ring.push(0, 0, &[1], now); // wraps without a gap
        ring.push(0, HELPER_FIRST, &[1], now); // the helper's first packet: a new encoder
        let flags: Vec<u8> = std::iter::from_fn(|| ring.pop()).map(|p| p[4]).collect();
        assert_eq!(
            flags,
            vec![RESTART, 0, DISCONTINUITY, DISCONTINUITY, 0, DISCONTINUITY, 0, RESTART]
        );
    }

    #[test]
    fn audio_set_poll_and_close_follow_the_session() {
        let audio = Audio::new();
        let now = Instant::now();
        audio.push(0, 1, &[1], now);
        assert_eq!(audio.poll(), None, "nothing is queued while off");
        assert_eq!(audio.requested(), None);
        assert_eq!(audio.set(false), Some(0), "off while off is accepted");
        assert_eq!(audio.set(true), Some(1), "the first run");
        assert_eq!(audio.set(true), Some(1), "idempotent: same run");
        audio.push(0, 1, &[1], now);
        assert_eq!(audio.poll(), None, "nothing is queued before a helper runs");
        audio.begin(1);
        for sequence in 0..100 {
            audio.push(sequence, u8::from(sequence == 0), &[2; 3], now);
        }
        assert_eq!(audio.queued(), RING);
        let packet = audio.poll().unwrap();
        assert_eq!(packet[4] & RESTART, RESTART);
        assert_eq!(audio.set(false), Some(1));
        assert_eq!(audio.poll(), None, "off discards queued packets at once");
        audio.push(100, 0, &[1], now);
        assert_eq!(audio.poll(), None, "late packets after off are dropped");
        assert_eq!(audio.set(true), Some(2), "on again is a new run");
        audio.push(101, 0, &[1], now);
        assert_eq!(audio.poll(), None, "the old run's helper is never played");
        audio.begin(2);
        audio.push(0, 1, &[1], now);
        assert_eq!(audio.poll().unwrap()[4], RESTART, "a new run starts a new stream");
        audio.finish();
        audio.push(1, 0, &[1], now);
        assert_eq!(audio.poll(), None, "a draining helper is never played");
        audio.give_up(2);
        assert_eq!(audio.requested(), None, "a failure turns audio off until asked again");
        audio.close();
        assert_eq!(audio.set(true), None);
        assert_eq!(audio.requested(), None);
        assert_eq!(audio.poll(), None);
    }

    /// Finding: a late failure of run N must not turn off run N+1 that Kotlin
    /// already asked for.
    #[test]
    fn a_failure_of_a_replaced_run_leaves_the_new_run_alone() {
        let audio = Audio::new();
        assert_eq!(audio.set(true), Some(1));
        audio.begin(1);
        // Kotlin turns audio off and on again before run 1's failure is handled.
        assert_eq!(audio.set(false), Some(1));
        assert_eq!(audio.set(true), Some(2));
        assert!(!audio.wanted(1), "run 1 is replaced");
        audio.give_up(1);
        assert_eq!(audio.requested(), Some(2), "run 2 stays on");
        assert!(audio.wanted(2));
        audio.give_up(2);
        assert_eq!(audio.requested(), None);
        // Wrapping never yields run 0, which JNI reserves for "rejected".
        audio.lock().run = i32::MAX as u32;
        assert_eq!(audio.set(true), Some(1));
    }

    #[test]
    fn helper_flags_are_strict() {
        let mut stream = header();
        stream.extend(audio_record(0, HELPER_FIRST, &[1]));
        stream.extend(audio_record(1, HELPER_GAP, &[1]));
        stream.extend(audio_record(2, 0, &[1]));
        let mut parser = Parser::default();
        let (result, seen) = feed(&mut parser, &stream);
        assert_eq!(result, Ok(()));
        assert_eq!(seen.len(), 3);
        for bad in [
            audio_record(3, HELPER_FIRST, &[1]), // a second "first packet"
            audio_record(3, 4, &[1]),            // unknown bit
            audio_record(3, 0x80, &[1]),
        ] {
            let mut again = Parser::default();
            let mut stream = header();
            stream.extend(audio_record(0, HELPER_FIRST, &[1]));
            stream.extend(&bad);
            assert_eq!(feed(&mut again, &stream).0, Err(Fault::Invalid), "{bad:?}");
        }
    }

    fn at(start: Instant, ms: f64) -> Instant {
        start + Duration::from_micros((ms * 1000.0) as u64)
    }
    fn sequences(ring: &mut Ring) -> Vec<(u32, u8)> {
        std::iter::from_fn(|| ring.pop())
            .map(|p| (u32::from_le_bytes(p[..4].try_into().unwrap()), p[4]))
            .collect()
    }

    /// Finding 4, receiver side: after a stall, the backlog arrives ahead of
    /// fresh audio. Only packets within MAX_AGE of the timeline are kept.
    #[test]
    fn audio_from_a_stalled_link_is_dropped_by_age() {
        let start = Instant::now();
        let mut ring = Ring::default();
        ring.reset();
        // One second on time.
        for s in 0..100u32 {
            ring.push(s, u8::from(s == 0), &[1], at(start, f64::from(s) * 10.0));
            assert_eq!(sequences(&mut ring).len(), 1);
        }
        // Nothing for 5 s, then the whole backlog at once (the stall ended).
        let resume = 6000.0;
        for s in 100..600u32 {
            ring.push(s, 0, &[1], at(start, resume));
        }
        let kept = sequences(&mut ring);
        assert!(ring.stale() > 400, "old audio dropped on arrival: {}", ring.stale());
        let (first, flags) = kept[0];
        assert_eq!(flags, DISCONTINUITY, "the gap is marked");
        // Everything kept is at most MAX_AGE (plus the bounded drift allowance) old.
        let age_ms = resume - f64::from(first) * 10.0;
        assert!(age_ms <= 300.0 + 10.0, "oldest kept packet is {age_ms} ms old");
        assert!(kept.len() <= RING);
        // Back to normal: on time and contiguous, nothing more dropped.
        let stale = ring.stale();
        for s in 600..700u32 {
            ring.push(s, 0, &[1], at(start, resume + f64::from(s - 599) * 10.0));
            assert_eq!(sequences(&mut ring), vec![(s, 0)]);
        }
        assert_eq!(ring.stale(), stale);
    }

    /// A slowly recovering link: the 4 s backlog drains at 1.25x real time.
    /// Without age awareness every packet would be played seconds late.
    #[test]
    fn a_slowly_draining_backlog_is_not_played_late() {
        let start = Instant::now();
        let mut ring = Ring::default();
        ring.reset();
        for s in 0..100u32 {
            ring.push(s, u8::from(s == 0), &[1], at(start, f64::from(s) * 10.0));
        }
        sequences(&mut ring);
        let mut worst = 0.0f64;
        let mut t = 5000.0; // the link stalls at 1 s and recovers at 5 s
        for s in 100..3000u32 {
            let sent = f64::from(s) * 10.0;
            t = f64::max(t + 8.0, sent); // drains 25% faster than real time, never early
            ring.push(s, 0, &[1], at(start, t));
            for (kept, _) in sequences(&mut ring) {
                worst = worst.max(t - f64::from(kept) * 10.0);
            }
        }
        assert!(worst <= 300.0 + 40.0, "kept audio was up to {worst} ms late");
    }

    /// Clock drift between desktop and phone (+/-100 ppm) over 30 minutes and
    /// ordinary jitter never drop anything.
    #[test]
    fn drift_and_jitter_are_not_mistaken_for_staleness() {
        for ppm in [-100.0, 100.0] {
            let start = Instant::now();
            let mut ring = Ring::default();
            ring.reset();
            for s in 0..180_000u32 {
                let jitter = f64::from((s * 7919) % 41); // 0..40 ms, deterministic
                let t = f64::from(s) * 10.0 * (1.0 + ppm / 1e6) + jitter;
                ring.push(s, u8::from(s == 0), &[1], at(start, t));
                ring.pop();
            }
            assert_eq!(ring.stale(), 0, "{ppm} ppm");
        }
        // A lasting 400 ms step in network delay is adopted after REBASE.
        let start = Instant::now();
        let mut ring = Ring::default();
        ring.reset();
        let mut last_drop = 0;
        for s in 0..3000u32 {
            let t = f64::from(s) * 10.0 + if s >= 1000 { 400.0 } else { 0.0 };
            ring.push(s, u8::from(s == 0), &[1], at(start, t));
            if ring.pop().is_none() {
                last_drop = s;
            }
        }
        assert!(
            (1000..1000 + 250).contains(&last_drop),
            "adopted after {} packets",
            last_drop - 1000
        );
    }

    #[test]
    fn status_text_is_fixed_and_tagged() {
        assert_eq!(helper_status(1), Some((State::Streaming, STREAMING)));
        assert_eq!(helper_status(2), Some((State::Unavailable, NO_PW_RECORD)));
        assert_eq!(helper_status(3), Some((State::Unavailable, NO_STDBUF)));
        assert_eq!(helper_status(4), Some((State::Unavailable, NO_OPUS)));
        assert_eq!(helper_status(5), Some((State::Failed, CAPTURE_FAILED)));
        assert_eq!(helper_status(6), Some((State::Failed, ENCODER_FAILED)));
        assert_eq!(helper_status(0), None);
        assert_eq!(helper_status(7), None);
        // Kotlin sees these exact bytes.
        assert_eq!(
            [
                State::Stopped as u8,
                State::Starting as u8,
                State::Streaming as u8,
                State::Unavailable as u8,
                State::Failed as u8
            ],
            [0, 1, 2, 3, 4]
        );
        let event = status_event(State::Unavailable, 0x0403_0201, NO_OPUS);
        assert_eq!(&event[..2], &[16, 3]);
        assert_eq!(&event[2..6], &[1, 2, 3, 4], "run, little endian");
        assert_eq!(&event[6..], NO_OPUS.as_bytes());
    }

    #[test]
    fn helper_script_survives_fish_and_posix_single_quotes() {
        // fish interprets backslashes inside single quotes; the script has none.
        let script = include_str!("audio_helper.py");
        assert!(!script.contains('\\') && !script.contains('\0'));
        assert!(script.contains(std::str::from_utf8(HEADER).unwrap()));
        let command = command();
        assert!(command.starts_with("python3 -c '") && command.ends_with('\''));
        assert!(command.len() < 64 * 1024);
    }
}

#[cfg(test)]
mod channel_tests {
    use super::*;
    use russh::keys::{self, PublicKeyOrCertificate};
    use russh::server::{self, ChannelOpenHandle};
    use russh::{Channel, ChannelId};
    use std::sync::Arc;

    #[derive(Default)]
    struct Seen {
        commands: Vec<Vec<u8>>,
        eof: bool,
        /// Channels the server accepted, those that ran a helper, probe
        /// channels, and channels the client released (EOF or close).
        opened: Vec<ChannelId>,
        executed: Vec<ChannelId>,
        probes: Vec<ChannelId>,
        released: std::collections::HashSet<ChannelId>,
    }
    impl Seen {
        /// Audio channels the client never released: each would hold an sshd
        /// session slot, and the executed ones a running helper.
        fn leaked(&self) -> (usize, usize) {
            let open = |id: &&ChannelId| !self.probes.contains(id) && !self.released.contains(id);
            (
                self.opened.iter().filter(open).count(),
                self.executed.iter().filter(open).count(),
            )
        }
    }
    /// What the fake helper does when executed.
    #[derive(Clone)]
    struct Script {
        /// Written to stdout right after the exec is accepted.
        greeting: Vec<u8>,
        /// Audio records sent after the greeting, one SSH data message each.
        packets: u32,
        /// Exit with this status after the output, as the real helper does after a failure.
        exit: Option<u32>,
    }
    fn header() -> Vec<u8> {
        let mut out = HEADER.to_vec();
        out.push(b'\n');
        out
    }
    fn record(sequence: u32) -> Vec<u8> {
        let mut out = vec![1, 8, 0];
        out.extend_from_slice(&sequence.to_le_bytes());
        out.push(u8::from(sequence == 0));
        out.extend_from_slice(&[0xfc, 0xff, 0xfe]);
        out
    }
    impl Script {
        fn streaming(packets: u32) -> Self {
            let mut greeting = header();
            greeting.extend_from_slice(&[2, 1, 0, 1]);
            Self {
                greeting,
                packets,
                exit: None,
            }
        }
        fn failing(code: u8) -> Self {
            let mut greeting = header();
            greeting.extend_from_slice(&[2, 1, 0, code]);
            Self {
                greeting,
                packets: 0,
                exit: Some(3),
            }
        }
    }
    /// Any other exec command is a probe on another channel of the same
    /// connection (standing in for the video stream): it answers at once.
    const PROBE: &[u8] = b"probe";
    struct Host {
        seen: Arc<Mutex<Seen>>,
        script: Script,
        /// How long the server takes to accept a channel, like a busy sshd.
        open_delay: Duration,
    }
    impl server::Handler for Host {
        type Error = russh::Error;
        async fn auth_none(&mut self, _user: &str) -> Result<server::Auth, Self::Error> {
            Ok(server::Auth::Accept)
        }
        async fn channel_open_session(
            &mut self,
            channel: Channel<server::Msg>,
            reply: ChannelOpenHandle,
            _session: &mut server::Session,
        ) -> Result<(), Self::Error> {
            let (seen, delay, id) = (self.seen.clone(), self.open_delay, channel.id());
            tokio::spawn(async move {
                tokio::time::sleep(delay).await;
                seen.lock().unwrap().opened.push(id);
                reply.accept().await;
            });
            Ok(())
        }
        async fn exec_request(
            &mut self,
            channel: ChannelId,
            data: &[u8],
            session: &mut server::Session,
        ) -> Result<(), Self::Error> {
            session.channel_success(channel)?;
            if data == PROBE {
                self.seen.lock().unwrap().probes.push(channel);
                session.data(channel, b"pong".to_vec())?;
                session.eof(channel)?;
                session.close(channel)?;
                return Ok(());
            }
            {
                let mut seen = self.seen.lock().unwrap();
                seen.commands.push(data.to_vec());
                seen.executed.push(channel);
            }
            session.data(channel, self.script.greeting.clone())?;
            for sequence in 0..self.script.packets {
                session.data(channel, record(sequence))?;
            }
            if let Some(code) = self.script.exit {
                session.exit_status_request(channel, code)?;
                session.eof(channel)?;
                session.close(channel)?;
            }
            Ok(())
        }
        async fn channel_eof(
            &mut self,
            channel: ChannelId,
            session: &mut server::Session,
        ) -> Result<(), Self::Error> {
            {
                let mut seen = self.seen.lock().unwrap();
                seen.eof = true;
                seen.released.insert(channel);
            }
            session.exit_status_request(channel, 0)?;
            session.eof(channel)?;
            session.close(channel)?;
            Ok(())
        }
        async fn channel_close(
            &mut self,
            channel: ChannelId,
            _session: &mut server::Session,
        ) -> Result<(), Self::Error> {
            self.seen.lock().unwrap().released.insert(channel);
            Ok(())
        }
    }
    struct AnyHost;
    impl client::Handler for AnyHost {
        type Error = russh::Error;
        async fn check_server_key(
            &mut self,
            _key: &PublicKeyOrCertificate,
        ) -> Result<bool, Self::Error> {
            Ok(true) // in-memory fixture only
        }
    }

    async fn connect(
        script: Script,
    ) -> (
        client::Handle<AnyHost>,
        Arc<Mutex<Seen>>,
        tokio::task::JoinHandle<()>,
    ) {
        connect_with(script, Duration::ZERO).await
    }
    async fn connect_with(
        script: Script,
        open_delay: Duration,
    ) -> (
        client::Handle<AnyHost>,
        Arc<Mutex<Seen>>,
        tokio::task::JoinHandle<()>,
    ) {
        let seen = Arc::new(Mutex::new(Seen::default()));
        let config = server::Config {
            keys: vec![keys::ssh_key::private::Ed25519Keypair::from_seed(&[9; 32]).into()],
            ..Default::default()
        };
        let (client_io, server_io) = tokio::io::duplex(262144);
        let host = Host {
            seen: seen.clone(),
            script,
            open_delay,
        };
        let server = tokio::spawn(async move {
            if let Ok(running) = server::run_stream(Arc::new(config), server_io, host).await {
                let _ = running.await;
            }
        });
        // The production per-channel queue and window (transport.rs), so back-pressure matches.
        let config = client::Config {
            channel_buffer_size: 16,
            window_size: 256 * 1024,
            maximum_packet_size: 32768,
            ..Default::default()
        };
        let mut handle = client::connect_stream(Arc::new(config), client_io, AnyHost)
            .await
            .unwrap();
        assert!(handle.authenticate_none("test").await.unwrap().success());
        (handle, seen, server)
    }

    async fn probe(handle: &client::Handle<AnyHost>) -> Vec<u8> {
        let mut channel = handle.channel_open_session().await.unwrap();
        channel.exec(true, PROBE).await.unwrap();
        loop {
            match channel.wait().await {
                Some(ChannelMsg::Data { data }) => break data.to_vec(),
                Some(_) => {}
                None => panic!("probe closed without data"),
            }
        }
    }

    async fn queued_at_least(audio: &Audio, count: usize) {
        for _ in 0..300 {
            if audio.queued() >= count {
                return;
            }
            tokio::time::sleep(Duration::from_millis(10)).await;
        }
        panic!("only {} packets queued", audio.queued());
    }

    /// The audio equivalent of input's chatty-helper regression: a helper that
    /// streams far more than the ring holds, nobody polling the ring and the
    /// event queue full. Another channel must still answer promptly.
    #[tokio::test]
    async fn unpolled_audio_never_stalls_the_connection() {
        let (handle, seen, server) = connect(Script::streaming(2000)).await;
        let audio = Audio::new();
        // Kotlin is busy: the only event slot is already taken.
        let (events, mut output) = mpsc::channel(1);
        events.try_send(vec![1]).unwrap();
        let (stop, stop_rx) = watch::channel(false);
        let driver = async {
            assert!(audio.set(true).is_some());
            queued_at_least(&audio, RING).await;
            tokio::time::sleep(Duration::from_millis(200)).await;
            for _ in 0..3 {
                let answer = tokio::time::timeout(Duration::from_millis(1000), probe(&handle))
                    .await
                    .expect("connection stalled behind the audio channel");
                assert_eq!(answer, b"pong");
            }
            // Bounded, newest kept, the gap marked.
            assert_eq!(audio.queued(), RING);
            let head = audio.poll().unwrap();
            assert_eq!(
                u32::from_le_bytes(head[..4].try_into().unwrap()),
                2000 - RING as u32
            );
            assert_eq!(head[4], DISCONTINUITY | RESTART);
            // Once Kotlin polls, the latest held status arrives (it replaced "starting").
            assert_eq!(output.recv().await.unwrap(), vec![1]);
            assert_eq!(
                output.recv().await.unwrap(),
                status_event(State::Streaming, 1, STREAMING)
            );
            stop.send(true).unwrap();
        };
        tokio::time::timeout(Duration::from_secs(10), async {
            tokio::join!(run(&handle, &audio, events, stop_rx), driver)
        })
        .await
        .unwrap();
        let seen = seen.lock().unwrap();
        assert!(seen.eof, "stop sends EOF so the helper and its capture end");
        assert_eq!(seen.commands, vec![command().into_bytes()]);
        assert_eq!(audio.set(true), None, "closed with the session");
        assert!(
            output.try_recv().is_err(),
            "nothing reported on session end"
        );
        server.abort();
    }

    #[tokio::test]
    async fn turning_audio_off_ends_the_helper_and_can_restart() {
        let (handle, seen, server) = connect(Script::streaming(5)).await;
        let audio = Audio::new();
        let (events, mut output) = mpsc::channel(8);
        let (stop, stop_rx) = watch::channel(false);
        let driver = async {
            assert!(audio.set(true).is_some());
            assert_eq!(
                output.recv().await.unwrap(),
                status_event(State::Starting, 1, STARTING)
            );
            assert_eq!(
                output.recv().await.unwrap(),
                status_event(State::Streaming, 1, STREAMING)
            );
            queued_at_least(&audio, 5).await;
            assert!(audio.set(false).is_some());
            assert_eq!(audio.poll(), None);
            assert_eq!(
                output.recv().await.unwrap(),
                status_event(State::Stopped, 1, STOPPED)
            );
            assert!(seen.lock().unwrap().eof);
            // On again: a fresh helper, a fresh stream.
            assert!(audio.set(true).is_some());
            assert_eq!(
                output.recv().await.unwrap(),
                status_event(State::Starting, 2, STARTING)
            );
            assert_eq!(
                output.recv().await.unwrap(),
                status_event(State::Streaming, 2, STREAMING)
            );
            queued_at_least(&audio, 5).await;
            assert_eq!(audio.poll().unwrap()[4], RESTART);
            assert_eq!(seen.lock().unwrap().commands.len(), 2);
            stop.send(true).unwrap();
        };
        tokio::time::timeout(Duration::from_secs(10), async {
            tokio::join!(run(&handle, &audio, events, stop_rx), driver)
        })
        .await
        .unwrap();
        server.abort();
    }

    #[tokio::test]
    async fn missing_host_pieces_are_reported_once_and_audio_stays_off() {
        for (code, state, message) in [
            (2, State::Unavailable, NO_PW_RECORD),
            (4, State::Unavailable, NO_OPUS),
            (5, State::Failed, CAPTURE_FAILED),
        ] {
            let (handle, seen, server) = connect(Script::failing(code)).await;
            let audio = Audio::new();
            let (events, mut output) = mpsc::channel(8);
            let (stop, stop_rx) = watch::channel(false);
            let driver = async {
                assert!(audio.set(true).is_some());
                assert_eq!(
                    output.recv().await.unwrap(),
                    status_event(State::Starting, 1, STARTING)
                );
                assert_eq!(output.recv().await.unwrap(), status_event(state, 1, message));
                // No retry loop: it stays off until explicitly turned on again.
                tokio::time::sleep(Duration::from_millis(100)).await;
                assert!(output.try_recv().is_err());
                assert_eq!(audio.requested(), None);
                assert_eq!(seen.lock().unwrap().commands.len(), 1);
                // The video side of the connection is unaffected.
                assert_eq!(probe(&handle).await, b"pong");
                assert!(audio.set(true).is_some());
                assert_eq!(
                    output.recv().await.unwrap(),
                    status_event(State::Starting, 2, STARTING)
                );
                assert_eq!(output.recv().await.unwrap(), status_event(state, 2, message));
                stop.send(true).unwrap();
            };
            tokio::time::timeout(Duration::from_secs(10), async {
                tokio::join!(run(&handle, &audio, events, stop_rx), driver)
            })
            .await
            .unwrap();
            server.abort();
        }
    }

    #[tokio::test]
    async fn missing_python_and_invalid_streams_map_to_fixed_messages() {
        let cases = [
            (
                Script {
                    greeting: b"fish: Unknown command: python3\n".to_vec(),
                    packets: 0,
                    exit: Some(127),
                },
                status_event(State::Unavailable, 1, NO_PYTHON),
            ),
            (
                Script {
                    greeting: {
                        let mut g = header();
                        g.extend_from_slice(&[9, 1, 0, 0]);
                        g
                    },
                    packets: 0,
                    exit: None,
                },
                status_event(State::Failed, 1, INVALID),
            ),
            (
                Script {
                    greeting: vec![b'x'; STRAY_BYTES + 1],
                    packets: 0,
                    exit: None,
                },
                status_event(State::Failed, 1, START_FAILED),
            ),
            (
                // Streaming, then the helper vanishes without a status.
                Script {
                    exit: Some(0),
                    ..Script::streaming(3)
                },
                status_event(State::Failed, 1, HELPER_STOPPED),
            ),
        ];
        for (script, expected) in cases {
            let streams = script.packets > 0;
            let (handle, _seen, server) = connect(script).await;
            let audio = Audio::new();
            let (events, mut output) = mpsc::channel(8);
            let (stop, stop_rx) = watch::channel(false);
            let driver = async {
                assert!(audio.set(true).is_some());
                assert_eq!(
                    output.recv().await.unwrap(),
                    status_event(State::Starting, 1, STARTING)
                );
                if streams {
                    assert_eq!(
                        output.recv().await.unwrap(),
                        status_event(State::Streaming, 1, STREAMING)
                    );
                }
                assert_eq!(output.recv().await.unwrap(), expected);
                assert_eq!(audio.requested(), None);
                assert_eq!(audio.poll(), None, "a failed stream leaves nothing to play");
                stop.send(true).unwrap();
            };
            tokio::time::timeout(Duration::from_secs(10), async {
                tokio::join!(run(&handle, &audio, events, stop_rx), driver)
            })
            .await
            .unwrap();
            server.abort();
        }
    }

    #[tokio::test]
    async fn stop_is_bounded_even_while_starting() {
        let (handle, _seen, server) = connect(Script {
            greeting: Vec::new(), // never sends a header
            packets: 0,
            exit: None,
        })
        .await;
        let audio = Audio::new();
        let (events, _output) = mpsc::channel(8);
        let (stop, stop_rx) = watch::channel(false);
        assert!(audio.set(true).is_some());
        let task = run(&handle, &audio, events, stop_rx);
        tokio::pin!(task);
        assert!(tokio::time::timeout(Duration::from_millis(200), &mut task)
            .await
            .is_err());
        stop.send(true).unwrap();
        tokio::time::timeout(Duration::from_millis(700), &mut task)
            .await
            .expect("audio stops within the transport's shutdown budget");
        assert_eq!(audio.set(true), None);
        server.abort();
    }

    /// Finding 1: audio turned off (or off and on) while its channel is still
    /// opening must not leak the channel or leave a helper running. The server
    /// accepts opens slowly, so many toggles land mid-open; every opened audio
    /// channel must end up released by the client, and audio still works.
    #[tokio::test]
    async fn rapid_on_off_never_leaks_channels_or_helpers() {
        let (handle, seen, server) =
            connect_with(Script::streaming(3), Duration::from_millis(40)).await;
        let audio = Audio::new();
        let (events, mut output) = mpsc::channel::<Vec<u8>>(4);
        let (stop, stop_rx) = watch::channel(false);
        let settled = |seen: &Arc<Mutex<Seen>>| seen.lock().unwrap().leaked() == (0, 0);
        let driver = async {
            for cycle in 0..25u64 {
                assert!(audio.set(true).is_some());
                tokio::time::sleep(Duration::from_millis((cycle * 7) % 60)).await;
                assert!(audio.set(false).is_some());
                tokio::time::sleep(Duration::from_millis((cycle * 13) % 25)).await;
                // Kotlin's event loop keeps up meanwhile.
                while output.try_recv().is_ok() {}
            }
            // Everything settles: no audio channel or helper is left behind.
            let mut clean = false;
            for _ in 0..200 {
                if settled(&seen) {
                    clean = true;
                    break;
                }
                tokio::time::sleep(Duration::from_millis(10)).await;
            }
            {
                let seen = seen.lock().unwrap();
                println!(
                    "{} audio channels opened, {} helpers executed, leaked {:?}",
                    seen.opened.len(),
                    seen.executed.len(),
                    seen.leaked()
                );
                assert!(clean, "leaked (channels, helpers): {:?}", seen.leaked());
                assert!(
                    seen.opened.len() > seen.executed.len(),
                    "some toggles landed while a channel was opening"
                );
            }
            // The connection and audio still work afterwards.
            assert_eq!(probe(&handle).await, b"pong");
            let run = audio.set(true).unwrap();
            loop {
                let event = output.recv().await.unwrap();
                if event == status_event(State::Streaming, run, STREAMING) {
                    break;
                }
                assert_ne!(event[1], State::Failed as u8, "{event:?}");
            }
            assert!(audio.set(false).is_some());
            assert_eq!(output.recv().await.unwrap(), status_event(State::Stopped, run, STOPPED));
            stop.send(true).unwrap();
        };
        tokio::time::timeout(Duration::from_secs(20), async {
            tokio::join!(run(&handle, &audio, events, stop_rx), driver)
        })
        .await
        .unwrap();
        assert!(settled(&seen));
        server.abort();
    }

    /// Finding 1, the timeout path: an open the server answers only after the
    /// startup deadline is reported as failed at once, and the late channel is
    /// still closed instead of being dropped (and leaked) by a timeout.
    #[tokio::test]
    async fn a_late_open_is_reported_and_still_closed() {
        let (handle, seen, server) =
            connect_with(Script::streaming(3), Duration::from_millis(600)).await;
        let audio = Audio::new();
        let (events, mut output) = mpsc::channel(4);
        let (stop, stop_rx) = watch::channel(false);
        let timing = Timing {
            startup: Duration::from_millis(200),
            ..Timing::default()
        };
        let driver = async {
            assert_eq!(audio.set(true), Some(1));
            assert_eq!(output.recv().await.unwrap(), status_event(State::Starting, 1, STARTING));
            let failed = tokio::time::timeout(Duration::from_millis(450), output.recv())
                .await
                .expect("reported before the open completes")
                .unwrap();
            assert_eq!(failed, status_event(State::Failed, 1, START_FAILED));
            assert_eq!(audio.requested(), None);
            for _ in 0..200 {
                let done = {
                    let seen = seen.lock().unwrap();
                    seen.opened.len() == 1 && seen.leaked() == (0, 0)
                };
                if done {
                    break;
                }
                tokio::time::sleep(Duration::from_millis(10)).await;
            }
            let seen = seen.lock().unwrap();
            assert_eq!(seen.opened.len(), 1);
            assert!(seen.executed.is_empty(), "no helper is started for a failed run");
            assert_eq!(seen.leaked(), (0, 0));
            drop(seen);
            stop.send(true).unwrap();
        };
        tokio::time::timeout(Duration::from_secs(10), async {
            tokio::join!(run_with(&handle, &audio, events, stop_rx, timing), driver)
        })
        .await
        .unwrap();
        server.abort();
    }

    /// Finding 2: a terminal status is held until Kotlin takes it, however
    /// long that is (no 2 s timeout), without blocking the channel reader.
    #[tokio::test]
    async fn a_failure_waits_for_kotlin_however_long_it_takes() {
        let (handle, seen, server) = connect(Script::failing(5)).await;
        let audio = Audio::new();
        let (events, mut output) = mpsc::channel(1);
        events.try_send(vec![1]).unwrap(); // Kotlin is not polling (waiting for a surface)
        let (stop, stop_rx) = watch::channel(false);
        let driver = async {
            assert_eq!(audio.set(true), Some(1));
            tokio::time::sleep(Duration::from_millis(2600)).await;
            assert_eq!(seen.lock().unwrap().commands.len(), 1);
            assert_eq!(probe(&handle).await, b"pong", "the connection is not held up");
            assert_eq!(output.recv().await.unwrap(), vec![1]);
            assert_eq!(
                output.recv().await.unwrap(),
                status_event(State::Failed, 1, CAPTURE_FAILED),
                "the failure, tagged with its run, was kept"
            );
            // Turned on again: statuses now belong to run 2.
            assert_eq!(audio.set(true), Some(2));
            assert_eq!(output.recv().await.unwrap(), status_event(State::Starting, 2, STARTING));
            assert_eq!(output.recv().await.unwrap(), status_event(State::Failed, 2, CAPTURE_FAILED));
            stop.send(true).unwrap();
        };
        tokio::time::timeout(Duration::from_secs(10), async {
            tokio::join!(run(&handle, &audio, events, stop_rx), driver)
        })
        .await
        .unwrap();
        server.abort();
    }

    /// Finding 7: a helper that stops sending (silence is sent too, so this
    /// means it hung) is detected, reported and ended with EOF.
    #[tokio::test]
    async fn a_helper_that_goes_quiet_is_reported_and_ended() {
        let (handle, seen, server) = connect(Script::streaming(5)).await;
        let audio = Audio::new();
        let (events, mut output) = mpsc::channel(8);
        let (stop, stop_rx) = watch::channel(false);
        let timing = Timing {
            quiet: Duration::from_millis(300),
            ..Timing::default()
        };
        let driver = async {
            assert_eq!(audio.set(true), Some(1));
            assert_eq!(output.recv().await.unwrap(), status_event(State::Starting, 1, STARTING));
            assert_eq!(output.recv().await.unwrap(), status_event(State::Streaming, 1, STREAMING));
            let began = Instant::now();
            assert_eq!(output.recv().await.unwrap(), status_event(State::Failed, 1, STALLED));
            assert!(began.elapsed() >= Duration::from_millis(250));
            assert!(seen.lock().unwrap().eof, "the stuck helper is sent EOF");
            assert_eq!(seen.lock().unwrap().leaked(), (0, 0));
            assert_eq!(audio.requested(), None);
            stop.send(true).unwrap();
        };
        tokio::time::timeout(Duration::from_secs(10), async {
            tokio::join!(run_with(&handle, &audio, events, stop_rx, timing), driver)
        })
        .await
        .unwrap();
        server.abort();
    }
}

/// End to end on a real desktop: an in-memory SSH server executes the exact
/// production command through the login shell (fish when installed) with a
/// stripped environment, so the real helper, PipeWire capture and libopus feed
/// the real parser and ring. Needs PipeWire, pw-record, stdbuf and libopus, so
/// it is ignored by default:
/// `cargo test -p gliff-android-core audio::live_tests -- --ignored --nocapture`
#[cfg(test)]
mod live_tests {
    use super::*;
    use russh::keys::{self, PublicKeyOrCertificate};
    use russh::server::{self, ChannelOpenHandle};
    use russh::{Channel, ChannelId};
    use std::io::Read;
    use std::process::{Child, ChildStdin, Command, Stdio};
    use std::sync::Arc;

    #[derive(Default)]
    struct Spawned {
        stdin: Option<ChildStdin>,
        children: Vec<Child>,
    }
    struct LiveHost(Arc<Mutex<Spawned>>);
    impl server::Handler for LiveHost {
        type Error = russh::Error;
        async fn auth_none(&mut self, _user: &str) -> Result<server::Auth, Self::Error> {
            Ok(server::Auth::Accept)
        }
        async fn channel_open_session(
            &mut self,
            _channel: Channel<server::Msg>,
            reply: ChannelOpenHandle,
            _session: &mut server::Session,
        ) -> Result<(), Self::Error> {
            reply.accept().await;
            Ok(())
        }
        async fn exec_request(
            &mut self,
            channel: ChannelId,
            data: &[u8],
            session: &mut server::Session,
        ) -> Result<(), Self::Error> {
            let shell = ["/usr/bin/fish", "/bin/sh"]
                .into_iter()
                .find(|path| std::path::Path::new(path).exists())
                .unwrap();
            let mut child = Command::new(shell)
                .arg("-c")
                .arg(String::from_utf8(data.to_vec()).unwrap())
                .env_clear()
                .env("PATH", "/usr/local/bin:/usr/bin:/bin")
                .env("HOME", std::env::var("HOME").unwrap_or_default())
                .stdin(Stdio::piped())
                .stdout(Stdio::piped())
                .stderr(Stdio::null())
                .spawn()
                .expect("spawn helper");
            session.channel_success(channel)?;
            let mut stdout = child.stdout.take().unwrap();
            {
                let mut spawned = self.0.lock().unwrap();
                spawned.stdin = child.stdin.take();
                spawned.children.push(child);
            }
            let (tx, mut rx) = mpsc::unbounded_channel::<Vec<u8>>();
            std::thread::spawn(move || {
                let mut buffer = vec![0; 65536];
                while let Ok(n) = stdout.read(&mut buffer) {
                    if n == 0 || tx.send(buffer[..n].to_vec()).is_err() {
                        break;
                    }
                }
            });
            let handle = session.handle();
            tokio::spawn(async move {
                while let Some(chunk) = rx.recv().await {
                    if handle.data(channel, chunk).await.is_err() {
                        return;
                    }
                }
                let _ = handle.exit_status_request(channel, 0).await;
                let _ = handle.eof(channel).await;
                let _ = handle.close(channel).await;
            });
            Ok(())
        }
        async fn channel_eof(
            &mut self,
            _channel: ChannelId,
            _session: &mut server::Session,
        ) -> Result<(), Self::Error> {
            // Like sshd: the helper sees EOF on stdin.
            self.0.lock().unwrap().stdin = None;
            Ok(())
        }
    }
    struct AnyHost;
    impl client::Handler for AnyHost {
        type Error = russh::Error;
        async fn check_server_key(
            &mut self,
            _key: &PublicKeyOrCertificate,
        ) -> Result<bool, Self::Error> {
            Ok(true) // in-memory fixture only
        }
    }
    fn capture_running() -> bool {
        Command::new("pgrep")
            // Only the capture process itself (stdbuf execs pw-record), not shells
            // whose command line happens to mention the marker.
            .args(["-f", "^pw-record .*Sigil-desktop-audio"])
            .stdout(Stdio::null())
            .status()
            .map(|status| status.success())
            .unwrap_or(false)
    }
    fn sequence(packet: &[u8]) -> u32 {
        u32::from_le_bytes(packet[..4].try_into().unwrap())
    }

    #[tokio::test]
    #[ignore = "needs PipeWire, pw-record, stdbuf and libopus on this machine"]
    async fn real_helper_streams_through_the_parser_and_ring() {
        let spawned = Arc::new(Mutex::new(Spawned::default()));
        let config = server::Config {
            keys: vec![keys::ssh_key::private::Ed25519Keypair::from_seed(&[5; 32]).into()],
            ..Default::default()
        };
        let (client_io, server_io) = tokio::io::duplex(262144);
        let host = LiveHost(spawned.clone());
        let server = tokio::spawn(async move {
            if let Ok(running) = server::run_stream(Arc::new(config), server_io, host).await {
                let _ = running.await;
            }
        });
        let config = client::Config {
            channel_buffer_size: 16,
            window_size: 256 * 1024,
            maximum_packet_size: 32768,
            ..Default::default()
        };
        let mut handle = client::connect_stream(Arc::new(config), client_io, AnyHost)
            .await
            .unwrap();
        assert!(handle.authenticate_none("test").await.unwrap().success());
        let audio = Audio::new();
        let (events, mut output) = mpsc::channel(8);
        let (stop, stop_rx) = watch::channel(false);
        let driver = async {
            let started = std::time::Instant::now();
            assert!(audio.set(true).is_some());
            assert_eq!(
                output.recv().await.unwrap(),
                status_event(State::Starting, 1, STARTING)
            );
            assert_eq!(
                output.recv().await.unwrap(),
                status_event(State::Streaming, 1, STREAMING)
            );
            println!("streaming status after {:?}", started.elapsed());
            // Poll like Kotlin for two seconds.
            let mut packets = Vec::new();
            let begin = std::time::Instant::now();
            while begin.elapsed() < Duration::from_secs(2) {
                while let Some(packet) = audio.poll() {
                    packets.push(packet);
                }
                tokio::time::sleep(Duration::from_millis(5)).await;
            }
            let first = sequence(&packets[0]);
            assert_eq!(first, 0);
            assert_eq!(packets[0][4], RESTART);
            for (i, packet) in packets.iter().enumerate() {
                assert_eq!(sequence(packet), first + i as u32, "contiguous");
                assert!((PACKET_HEADER + 1..=MAX_RECORD).contains(&packet.len()));
                if i > 0 {
                    assert_eq!(packet[4], 0, "no gaps while polled");
                }
            }
            println!(
                "{} packets polled in 2 s ({} per second)",
                packets.len(),
                packets.len() / 2
            );
            assert!((185..=215).contains(&packets.len()));
            assert!(capture_running(), "capture child running");
            // Nobody polls for a second: the ring keeps only the newest 320 ms.
            tokio::time::sleep(Duration::from_secs(1)).await;
            assert_eq!(audio.queued(), RING);
            let head = audio.poll().unwrap();
            assert_eq!(head[4], DISCONTINUITY);
            let last = sequence(packets.last().unwrap());
            assert!(sequence(&head) > last + 60, "stale audio was dropped");
            // Off: EOF ends the helper, and its capture child with it.
            assert!(audio.set(false).is_some());
            assert_eq!(
                output.recv().await.unwrap(),
                status_event(State::Stopped, 1, STOPPED)
            );
            let mut exited = false;
            for _ in 0..100 {
                let mut spawned = spawned.lock().unwrap();
                if spawned
                    .children
                    .iter_mut()
                    .all(|child| child.try_wait().unwrap().is_some())
                    && !capture_running()
                {
                    exited = true;
                    break;
                }
                drop(spawned);
                tokio::time::sleep(Duration::from_millis(20)).await;
            }
            assert!(exited, "helper and capture exit after audio is turned off");
            // On again, then end the session while streaming.
            assert!(audio.set(true).is_some());
            assert_eq!(
                output.recv().await.unwrap(),
                status_event(State::Starting, 2, STARTING)
            );
            assert_eq!(
                output.recv().await.unwrap(),
                status_event(State::Streaming, 2, STREAMING)
            );
            assert!(capture_running());
            stop.send(true).unwrap();
        };
        tokio::time::timeout(Duration::from_secs(20), async {
            tokio::join!(run(&handle, &audio, events, stop_rx), driver)
        })
        .await
        .unwrap();
        for _ in 0..100 {
            if !capture_running() {
                break;
            }
            tokio::time::sleep(Duration::from_millis(20)).await;
        }
        assert!(!capture_running(), "session end stops the capture");
        for mut child in std::mem::take(&mut spawned.lock().unwrap().children) {
            let _ = child.kill();
            let _ = child.wait();
        }
        server.abort();
    }
}
