//! Controller and relative-pointer passthrough. Gliff v1 has no gamepad or
//! relative-motion messages, so one long-lived auxiliary exec channel on the
//! verified SSH connection runs a fixed embedded helper that drives host uinput.
//! Packets are strictly validated, bounded and coalesced; they never queue latency.
//!
//! The channel's incoming side is drained continuously: russh delivers every
//! channel message into a small per-channel queue from the connection's single
//! reader task, so an undrained helper channel would stall video as well.
use russh::{client, ChannelMsg, ChannelWriteHalf};
use std::collections::VecDeque;
use std::future::Future;
use std::pin::Pin;
use std::sync::Mutex;
use std::time::Duration;
use tokio::sync::{mpsc, watch, Notify};

/// Pending packets awaiting the helper channel. Coalescing keeps this short.
pub const QUEUE: usize = 32;
/// Releases (neutral states, disconnects, release-all) are never refused for
/// space; each supersedes earlier entries of its kind, so at most this many
/// entries can ever be pending.
pub const MAX_PENDING: usize = QUEUE + 2 * PADS as usize + 1;
pub const MAX_PACKET: usize = 16;
pub const PADS: u8 = 4;
/// A, B, X, Y, LB, RB, Back, Start, Guide, L3, R3, Up, Down, Left, Right.
pub const BUTTON_MASK: u32 = 0x7fff;
pub const STATUS_EVENT: u8 = 15;
/// Unrecognised helper output tolerated per helper lifetime (login-shell
/// banners, motd); beyond this the helper is treated as broken.
pub const STRAY_LINES: usize = 64;
pub const STRAY_BYTES: usize = 16 * 1024;
/// Undelivered status events kept while Kotlin is not polling; oldest dropped.
const NOTICES: usize = 4;

pub const READY: &str = "Controller passthrough ready";
pub const NO_UINPUT: &str = "Controller passthrough needs access to /dev/uinput on the desktop";
pub const NO_PYTHON: &str = "Controller passthrough needs python3 on the desktop";
pub const FAILED: &str = "Controller passthrough failed on the desktop";
pub const START_FAILED: &str = "Controller passthrough could not start on the desktop";
pub const STOPPED: &str = "Controller passthrough stopped on the desktop";
pub const LINK_FAILED: &str = "Controller passthrough connection failed";

/// Result of [`Input::submit`], returned to Kotlin as a jint by `sendInput`.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
#[repr(i32)]
pub enum SendStatus {
    /// Queued for the helper.
    Queued = 0,
    /// The channel is open but the bounded queue cannot take this packet now.
    /// Keep the latest state and resend it shortly. Never returned for
    /// releases (neutral pad state, disconnect, release-all).
    QueueFull = 1,
    /// No helper channel: never opened, the helper exited, or the session is
    /// closing or unknown. Sends keep failing until `openInput` succeeds again.
    NotOpen = 2,
    /// Malformed packet. A caller bug; retrying the same bytes cannot succeed.
    Rejected = 3,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct PadState {
    pub pad: u8,
    pub buttons: u32,
    /// lx, ly, rx, ry; +Y is down.
    pub sticks: [i16; 4],
    /// lt, rt.
    pub triggers: [u8; 2],
}
impl PadState {
    /// All buttons up, sticks centred, triggers released.
    pub fn neutral(&self) -> bool {
        self.buttons == 0 && self.sticks == [0; 4] && self.triggers == [0; 2]
    }
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Packet {
    Pad(PadState),
    Disconnect(u8),
    Motion {
        dx: i16,
        dy: i16,
    },
    /// Every host pad returns to neutral; the devices stay.
    ReleaseAll,
}

impl Packet {
    /// Exact little-endian wire formats; any other length or value is rejected.
    pub fn parse(bytes: &[u8]) -> Option<Self> {
        let i16_at = |at: usize| i16::from_le_bytes([bytes[at], bytes[at + 1]]);
        match (*bytes.first()?, bytes.len()) {
            (1, 16) => {
                let pad = bytes[1];
                let buttons = u32::from_le_bytes([bytes[2], bytes[3], bytes[4], bytes[5]]);
                (pad < PADS && buttons & !BUTTON_MASK == 0).then(|| {
                    Self::Pad(PadState {
                        pad,
                        buttons,
                        sticks: [i16_at(6), i16_at(8), i16_at(10), i16_at(12)],
                        triggers: [bytes[14], bytes[15]],
                    })
                })
            }
            (2, 2) => (bytes[1] < PADS).then_some(Self::Disconnect(bytes[1])),
            (3, 5) => Some(Self::Motion {
                dx: i16_at(1),
                dy: i16_at(3),
            }),
            (4, 1) => Some(Self::ReleaseAll),
            _ => None,
        }
    }
    pub fn encode(&self, out: &mut Vec<u8>) {
        match *self {
            Self::Pad(state) => {
                out.extend_from_slice(&[1, state.pad]);
                out.extend_from_slice(&state.buttons.to_le_bytes());
                for axis in state.sticks {
                    out.extend_from_slice(&axis.to_le_bytes());
                }
                out.extend_from_slice(&state.triggers);
            }
            Self::Disconnect(pad) => out.extend_from_slice(&[2, pad]),
            Self::Motion { dx, dy } => {
                out.push(3);
                out.extend_from_slice(&dx.to_le_bytes());
                out.extend_from_slice(&dy.to_le_bytes());
            }
            Self::ReleaseAll => out.push(4),
        }
    }
    fn pad(&self) -> Option<u8> {
        match self {
            Self::Pad(state) => Some(state.pad),
            Self::Disconnect(pad) => Some(*pad),
            Self::Motion { .. } | Self::ReleaseAll => None,
        }
    }
}

/// Bounded, coalescing packet queue. Axis-only pad changes replace the pad's
/// latest pending state; button changes append so taps survive, until the queue
/// is full, when they replace too. Relative motion is summed. Order per pad and
/// per pointer is preserved; the virtual devices are independent of each other.
/// Releases always fit: a neutral state, a disconnect or release-all replaces
/// the queued states it makes moot, so nothing can stay held for want of room.
#[derive(Default, Debug)]
pub struct Pending {
    packets: VecDeque<Packet>,
}

impl Pending {
    /// False only when the queue is full and the packet is not a release.
    pub fn push(&mut self, packet: Packet) -> bool {
        let full = self.packets.len() >= QUEUE;
        match packet {
            Packet::Motion { dx: 0, dy: 0 } => return true,
            Packet::Motion { dx, dy } => {
                let last = self
                    .packets
                    .iter_mut()
                    .rev()
                    .find(|p| matches!(p, Packet::Motion { .. }));
                if let Some(Packet::Motion { dx: x, dy: y }) = last {
                    if let (Some(sx), Some(sy)) = (x.checked_add(dx), y.checked_add(dy)) {
                        (*x, *y) = (sx, sy);
                        return true;
                    }
                }
            }
            Packet::Pad(state) => {
                let last = self
                    .packets
                    .iter_mut()
                    .rev()
                    .find(|p| p.pad() == Some(state.pad));
                if let Some(Packet::Pad(queued)) = last {
                    if queued.buttons == state.buttons || full {
                        *queued = state;
                        return true;
                    }
                }
                if full && state.neutral() {
                    // A release supersedes the pad's queued states.
                    self.packets
                        .retain(|p| !matches!(p, Packet::Pad(s) if s.pad == state.pad));
                    self.packets.push_back(packet);
                    return true;
                }
            }
            Packet::Disconnect(pad) => {
                // States queued for a pad being removed are moot.
                self.packets.retain(|p| p.pad() != Some(pad));
                self.packets.push_back(packet);
                return true;
            }
            Packet::ReleaseAll => {
                // Queued pad states are superseded; disconnects keep their order.
                self.packets
                    .retain(|p| !matches!(p, Packet::Pad(_) | Packet::ReleaseAll));
                self.packets.push_back(packet);
                return true;
            }
        }
        if full {
            return false;
        }
        self.packets.push_back(packet);
        true
    }
    pub fn drain(&mut self, out: &mut Vec<u8>) {
        for packet in self.packets.drain(..) {
            packet.encode(out);
        }
    }
    pub fn len(&self) -> usize {
        self.packets.len()
    }
    pub fn is_empty(&self) -> bool {
        self.packets.is_empty()
    }
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
enum Phase {
    Idle,
    Requested,
    Running,
    Closed,
}
struct State {
    phase: Phase,
    pending: Pending,
}
/// Shared between JNI and the session worker; JNI calls never block on IO.
pub struct Input {
    state: Mutex<State>,
    wake: Notify,
}
impl Default for Input {
    fn default() -> Self {
        Self::new()
    }
}
impl Input {
    pub fn new() -> Self {
        Self {
            state: Mutex::new(State {
                phase: Phase::Idle,
                pending: Pending::default(),
            }),
            wake: Notify::new(),
        }
    }
    fn lock(&self) -> std::sync::MutexGuard<'_, State> {
        self.state
            .lock()
            .unwrap_or_else(|poison| poison.into_inner())
    }
    /// Idempotent. False once the session is closing or finished.
    pub fn open(&self) -> bool {
        let mut state = self.lock();
        match state.phase {
            Phase::Closed => false,
            Phase::Requested | Phase::Running => true,
            Phase::Idle => {
                state.phase = Phase::Requested;
                drop(state);
                self.wake.notify_one();
                true
            }
        }
    }
    pub fn send(&self, packet: Packet) -> SendStatus {
        let mut state = self.lock();
        if !matches!(state.phase, Phase::Requested | Phase::Running) {
            return SendStatus::NotOpen;
        }
        if !state.pending.push(packet) {
            return SendStatus::QueueFull;
        }
        drop(state);
        self.wake.notify_one();
        SendStatus::Queued
    }
    /// Validates raw JNI bytes, then queues them.
    pub fn submit(&self, bytes: &[u8]) -> SendStatus {
        match Packet::parse(bytes) {
            Some(packet) => self.send(packet),
            None => SendStatus::Rejected,
        }
    }
    /// Permanent; later open/send calls fail.
    pub fn close(&self) {
        let mut state = self.lock();
        state.phase = Phase::Closed;
        state.pending = Pending::default();
    }
    fn begin(&self) -> bool {
        let mut state = self.lock();
        let requested = state.phase == Phase::Requested;
        if requested {
            state.phase = Phase::Running;
        }
        requested
    }
    fn end(&self) {
        let mut state = self.lock();
        if state.phase != Phase::Closed {
            state.phase = Phase::Idle;
        }
        state.pending = Pending::default();
    }
    fn take(&self, out: &mut Vec<u8>) {
        self.lock().pending.drain(out);
    }
}

pub fn status_event(ready: bool, message: &str) -> Vec<u8> {
    let mut event = Vec::with_capacity(2 + message.len());
    event.extend_from_slice(&[STATUS_EVENT, u8::from(ready)]);
    event.extend_from_slice(message.as_bytes());
    event
}
/// Helper status words map to fixed client text; host output is never forwarded.
fn status_line(line: &[u8]) -> Option<(bool, &'static str)> {
    match line {
        b"ready" => Some((true, READY)),
        b"nouinput" => Some((false, NO_UINPUT)),
        b"failed" => Some((false, FAILED)),
        _ => None,
    }
}

/// Splits helper stdout into lines. Status words are reported; anything else
/// (a login shell's banner or motd) is skipped within a fixed budget, so a
/// chatty shell cannot turn passthrough off and a runaway helper cannot grow
/// memory. Only the first bytes of a line are kept: status words are short.
#[derive(Default)]
struct StatusLines {
    /// The first [`Self::KEEP`] bytes of the current line.
    line: Vec<u8>,
    /// Full length of the current line.
    length: usize,
    stray_lines: usize,
    stray_bytes: usize,
}
impl StatusLines {
    const KEEP: usize = 16;
    /// Calls `status` per recognised word; false once the stray budget is spent.
    fn feed(&mut self, data: &[u8], mut status: impl FnMut(bool, &'static str)) -> bool {
        for &byte in data {
            if byte != b'\n' {
                if self.line.len() < Self::KEEP {
                    self.line.push(byte);
                }
                self.length += 1;
                continue;
            }
            let whole = self.length <= Self::KEEP;
            if whole && self.line.last() == Some(&b'\r') {
                self.line.pop();
            }
            match status_line(&self.line).filter(|_| whole) {
                Some((ready, message)) => status(ready, message),
                None => {
                    self.stray_lines += 1;
                    self.stray_bytes += self.length + 1;
                }
            }
            self.line.clear();
            self.length = 0;
        }
        self.stray_lines <= STRAY_LINES && self.stray_bytes + self.length <= STRAY_BYTES
    }
}

fn command() -> String {
    // Only the compile-time script is shell-quoted; no client data is in argv.
    format!(
        "python3 -c '{}'",
        include_str!("input_helper.py").replace('\'', "'\\''")
    )
}
async fn emit(events: &mpsc::Sender<Vec<u8>>, ready: bool, message: &str) {
    let _ = tokio::time::timeout(
        Duration::from_secs(2),
        events.send(status_event(ready, message)),
    )
    .await;
}
/// Bounded; the oldest undelivered status is dropped first.
fn notice(notices: &mut VecDeque<Vec<u8>>, ready: bool, message: &str) {
    if notices.len() >= NOTICES {
        notices.pop_front();
    }
    notices.push_back(status_event(ready, message));
}

type Write<'a> = Pin<Box<dyn Future<Output = bool> + Send + 'a>>;
/// Hands everything queued so far to the writer when it is idle.
fn next<'w>(
    input: &Input,
    writer: &'w ChannelWriteHalf<client::Msg>,
    writing: &mut Option<Write<'w>>,
) {
    if writing.is_none() {
        let mut buffer = Vec::new();
        input.take(&mut buffer);
        if !buffer.is_empty() {
            *writing = Some(write(writer, buffer));
        }
    }
}
/// One bounded write of already-coalesced packets, polled alongside the reader.
fn write(writer: &ChannelWriteHalf<client::Msg>, bytes: Vec<u8>) -> Write<'_> {
    Box::pin(async move {
        matches!(
            tokio::time::timeout(Duration::from_secs(2), writer.data(&bytes[..])).await,
            Ok(Ok(()))
        )
    })
}

/// One helper lifetime. Returns a final message, or None when stopped or
/// when the helper already reported why it ended. Status events the session
/// could not take yet are left in `notices`.
///
/// The select loop never awaits anything but its branches: incoming channel
/// messages are handled synchronously, the write and the status delivery are
/// futures polled alongside the reader. So the helper channel is always
/// drained and can never back-pressure the shared SSH connection.
async fn helper<H: client::Handler>(
    handle: &client::Handle<H>,
    input: &Input,
    events: &mpsc::Sender<Vec<u8>>,
    notices: &mut VecDeque<Vec<u8>>,
    stop: &mut watch::Receiver<bool>,
) -> Option<&'static str> {
    let opened = async {
        let channel = tokio::time::timeout(Duration::from_secs(3), handle.channel_open_session())
            .await
            .ok()?
            .ok()?;
        tokio::time::timeout(Duration::from_secs(3), channel.exec(true, command()))
            .await
            .ok()?
            .ok()?;
        Some(channel)
    };
    let channel = tokio::select! {
        biased;
        _ = crate::session::cancelled(stop) => return None,
        channel = opened => match channel { Some(channel) => channel, None => return Some(START_FAILED) },
    };
    let (mut reader, writer) = channel.split();
    let (mut accepted, mut ready, mut reported, mut stopped) = (false, false, false, false);
    let mut exit = None;
    let mut lines = StatusLines::default();
    let mut writing: Option<Write<'_>> = None;
    let startup = tokio::time::sleep(Duration::from_secs(6));
    tokio::pin!(startup);
    let outcome = loop {
        tokio::select! {
            _ = crate::session::cancelled(stop) => { stopped = true; break None; }
            message = reader.wait() => match message {
                Some(ChannelMsg::Success) => {
                    accepted = true;
                    // Flush anything queued while the channel was opening.
                    next(input, &writer, &mut writing);
                }
                Some(ChannelMsg::Failure) => break Some(START_FAILED),
                Some(ChannelMsg::Data { data }) => {
                    let within = lines.feed(&data, |state, message| {
                        ready |= state;
                        reported |= !state;
                        notice(notices, state, message);
                    });
                    if !within { break Some(FAILED); }
                }
                Some(ChannelMsg::ExitStatus { exit_status }) => exit = Some(exit_status),
                Some(ChannelMsg::Close) | None => break None,
                _ => {} // stderr is intentionally not retained or exposed.
            },
            written = async { writing.as_mut().expect("guarded").await }, if writing.is_some() => {
                writing = None;
                if !written { break Some(LINK_FAILED); }
                next(input, &writer, &mut writing);
            }
            _ = input.wake.notified(), if accepted && writing.is_none() => next(input, &writer, &mut writing),
            permit = events.reserve(), if !notices.is_empty() => match permit {
                Ok(permit) => permit.send(notices.pop_front().expect("guarded")),
                Err(_) => notices.clear(), // the session is gone
            },
            _ = &mut startup, if !ready && !reported => break Some(START_FAILED),
        }
    };
    drop(writing);
    if stopped {
        // EOF makes the helper release every pad and destroy its devices.
        // Keep draining while it does, so the connection never waits on us.
        let _ = tokio::time::timeout(Duration::from_millis(500), async {
            let _ = tokio::join!(
                tokio::time::timeout(Duration::from_millis(200), writer.eof()),
                async { while !matches!(reader.wait().await, Some(ChannelMsg::Close) | None) {} },
            );
        })
        .await;
    }
    // Undrained messages now fail fast inside russh instead of queueing.
    drop(reader);
    let _ = tokio::time::timeout(Duration::from_millis(100), writer.close()).await;
    if stopped || reported {
        None
    } else if outcome.is_some() {
        outcome
    } else if ready {
        Some(STOPPED)
    } else if exit == Some(127) {
        Some(NO_PYTHON)
    } else {
        Some(START_FAILED)
    }
}

/// Runs until `stop` is set, opening the helper whenever JNI requests it.
/// Bounded: once stopped, returns within roughly 700 ms.
pub async fn run<H: client::Handler>(
    handle: &client::Handle<H>,
    input: &Input,
    events: mpsc::Sender<Vec<u8>>,
    mut stop: watch::Receiver<bool>,
) {
    let mut notices = VecDeque::new();
    loop {
        tokio::select! {
            biased;
            _ = crate::session::cancelled(&mut stop) => break,
            _ = input.wake.notified() => {}
        }
        if !input.begin() {
            continue;
        }
        let message = helper(handle, input, &events, &mut notices, &mut stop).await;
        input.end();
        if *stop.borrow() {
            break;
        }
        // The helper channel is closed here, so waiting cannot stall the connection.
        for event in notices.drain(..) {
            let _ = tokio::time::timeout(Duration::from_secs(2), events.send(event)).await;
        }
        if let Some(message) = message {
            emit(&events, false, message).await;
        }
    }
    input.close();
}
#[cfg(test)]
mod tests {
    use super::*;

    fn pad_bytes(pad: u8, buttons: u32, sticks: [i16; 4], triggers: [u8; 2]) -> Vec<u8> {
        let mut out = vec![1, pad];
        out.extend_from_slice(&buttons.to_le_bytes());
        for axis in sticks {
            out.extend_from_slice(&axis.to_le_bytes());
        }
        out.extend_from_slice(&triggers);
        out
    }
    fn state(pad: u8, buttons: u32, lx: i16) -> Packet {
        Packet::Pad(PadState {
            pad,
            buttons,
            sticks: [lx, 0, 0, 0],
            triggers: [0, 0],
        })
    }
    fn queued(pending: &Pending) -> Vec<Packet> {
        pending.packets.iter().copied().collect()
    }

    #[test]
    fn packets_are_exact_little_endian_and_round_trip() {
        let bytes = pad_bytes(3, 0x7fff, [-32768, 32767, -2, 258], [0, 255]);
        let packet = Packet::parse(&bytes).unwrap();
        assert_eq!(
            packet,
            Packet::Pad(PadState {
                pad: 3,
                buttons: 0x7fff,
                sticks: [-32768, 32767, -2, 258],
                triggers: [0, 255]
            })
        );
        let mut out = Vec::new();
        packet.encode(&mut out);
        assert_eq!(out, bytes);
        assert_eq!(Packet::parse(&[2, 1]), Some(Packet::Disconnect(1)));
        let motion = [3, 0xfe, 0xff, 0x02, 0x01];
        assert_eq!(
            Packet::parse(&motion),
            Some(Packet::Motion { dx: -2, dy: 258 })
        );
        let mut out = Vec::new();
        Packet::parse(&motion).unwrap().encode(&mut out);
        assert_eq!(out, motion);
    }

    #[test]
    fn malformed_packets_are_rejected() {
        let good = pad_bytes(0, 1, [0; 4], [0; 2]);
        let mut rejected = vec![
            vec![],
            vec![0],
            vec![4, 0],
            vec![2],
            vec![2, 4],
            vec![2, 0, 0],
            vec![3, 0, 0, 0],
            vec![3, 0, 0, 0, 0, 0],
            pad_bytes(4, 0, [0; 4], [0; 2]),
            pad_bytes(0, 1 << 15, [0; 4], [0; 2]),
            pad_bytes(0, 0x8000_0000, [0; 4], [0; 2]),
            good[..15].to_vec(),
        ];
        let mut long = good.clone();
        long.push(0);
        rejected.push(long);
        for bytes in rejected {
            assert_eq!(Packet::parse(&bytes), None, "{bytes:?}");
        }
        assert!(Packet::parse(&good).is_some());
    }

    #[test]
    fn axis_changes_coalesce_but_button_taps_survive() {
        let mut pending = Pending::default();
        for lx in 0..100 {
            assert!(pending.push(state(0, 0, lx)));
        }
        assert_eq!(queued(&pending), vec![state(0, 0, 99)]);
        // A tap (press then release) is preserved in order.
        assert!(pending.push(state(0, 1, 99)));
        assert!(pending.push(state(0, 0, 99)));
        assert!(pending.push(state(0, 0, 5)));
        assert_eq!(
            queued(&pending),
            vec![state(0, 0, 99), state(0, 1, 99), state(0, 0, 5)]
        );
        // Another pad's state does not merge into pad 0.
        assert!(pending.push(state(1, 0, 7)));
        assert!(pending.push(state(0, 0, 6)));
        assert_eq!(pending.len(), 4);
        assert_eq!(queued(&pending)[2], state(0, 0, 6));
    }

    #[test]
    fn full_queue_replaces_latest_state_instead_of_growing() {
        let mut pending = Pending::default();
        for i in 0..QUEUE as u32 {
            assert!(pending.push(state(0, i & 1, 0)));
        }
        assert_eq!(pending.len(), QUEUE);
        for i in 0..1000u32 {
            assert!(pending.push(state(0, (i & 1) ^ 1, i as i16)));
        }
        assert_eq!(pending.len(), QUEUE);
        assert_eq!(queued(&pending)[QUEUE - 1], state(0, 0, 999)); // latest wins
                                                                   // No pending entry to merge into: rejected rather than growing.
        assert!(!pending.push(state(2, 0, 1)));
        assert!(!pending.push(Packet::Motion { dx: 1, dy: 1 }));
        assert_eq!(pending.len(), QUEUE);
        // Disconnect frees the pad's slots, so it is always accepted for a queued pad.
        assert!(pending.push(Packet::Disconnect(0)));
        assert_eq!(queued(&pending), vec![Packet::Disconnect(0)]);
    }

    #[test]
    fn motion_sums_without_overflow_and_zero_is_dropped() {
        let mut pending = Pending::default();
        assert!(pending.push(Packet::Motion { dx: 0, dy: 0 }));
        assert!(pending.is_empty());
        assert!(pending.push(Packet::Motion { dx: 3, dy: -4 }));
        assert!(pending.push(state(0, 0, 1)));
        assert!(pending.push(Packet::Motion { dx: 5, dy: 6 }));
        assert_eq!(
            queued(&pending),
            vec![Packet::Motion { dx: 8, dy: 2 }, state(0, 0, 1)]
        );
        assert!(pending.push(Packet::Motion { dx: 32767, dy: 0 }));
        assert_eq!(
            queued(&pending)[2],
            Packet::Motion { dx: 32767, dy: 0 },
            "overflow appends a separate motion"
        );
        let mut out = Vec::new();
        pending.drain(&mut out);
        assert_eq!(out.len(), 5 + 16 + 5);
        assert!(pending.is_empty());
    }

    #[test]
    fn disconnect_drops_stale_states_and_deduplicates() {
        let mut pending = Pending::default();
        assert!(pending.push(state(1, 1, 0)));
        assert!(pending.push(state(0, 1, 0)));
        assert!(pending.push(Packet::Disconnect(1)));
        assert!(pending.push(Packet::Disconnect(1)));
        assert_eq!(
            queued(&pending),
            vec![state(0, 1, 0), Packet::Disconnect(1)]
        );
        // Reconnect after disconnect keeps the order.
        assert!(pending.push(state(1, 0, 0)));
        assert_eq!(queued(&pending)[2], state(1, 0, 0));
    }

    #[test]
    fn open_send_and_close_follow_the_session_lifecycle() {
        use SendStatus::*;
        let input = Input::new();
        assert_eq!(input.send(Packet::Disconnect(0)), NotOpen);
        assert!(input.open());
        assert!(input.open(), "idempotent");
        assert_eq!(input.send(Packet::Motion { dx: 1, dy: 0 }), Queued);
        assert!(input.begin());
        assert!(!input.begin());
        assert!(input.open());
        input.end();
        assert!(input.lock().pending.is_empty());
        assert_eq!(input.send(Packet::Disconnect(0)), NotOpen, "helper ended");
        assert!(input.open(), "reopen after the helper ended");
        input.close();
        assert!(!input.open());
        assert_eq!(input.send(Packet::Disconnect(0)), NotOpen);
        input.end();
        assert!(!input.open(), "close is permanent");
    }

    #[test]
    fn send_status_distinguishes_full_not_open_and_rejected() {
        use SendStatus::*;
        // Kotlin sees these exact integers.
        assert_eq!(
            [
                Queued as i32,
                QueueFull as i32,
                NotOpen as i32,
                Rejected as i32
            ],
            [0, 1, 2, 3]
        );
        let input = Input::new();
        let held = pad_bytes(0, 1, [0; 4], [0; 2]);
        assert_eq!(input.submit(&held), NotOpen);
        assert_eq!(input.submit(&[9]), Rejected, "malformed wins over state");
        assert!(input.open());
        assert_eq!(input.submit(&held), Queued);
        assert_eq!(input.submit(&held[..15]), Rejected);
        assert_eq!(input.submit(&[]), Rejected);
        // Fill the queue with motion that cannot merge (each would overflow i16).
        for _ in 1..QUEUE {
            assert_eq!(input.submit(&[3, 0xff, 0x7f, 0, 0]), Queued);
        }
        assert_eq!(input.lock().pending.len(), QUEUE);
        // Full, and pad 1 has nothing queued to merge into: retry later, still open.
        assert_eq!(input.submit(&pad_bytes(1, 2, [0; 4], [0; 2])), QueueFull);
        assert_eq!(input.submit(&[3, 1, 0, 0, 0]), QueueFull);
        assert!(input.open(), "a full queue never closes the channel");
        // Releases still go through.
        assert_eq!(input.submit(&pad_bytes(1, 0, [0; 4], [0; 2])), Queued);
        assert_eq!(input.submit(&[2, 2]), Queued);
        assert_eq!(input.submit(&[4]), Queued);
        input.close();
        assert_eq!(input.submit(&[4]), NotOpen);
    }

    #[test]
    fn releases_are_never_refused_by_a_full_queue() {
        let neutral = |pad| state(pad, 0, 0);
        let mut pending = Pending::default();
        // Pad 0 holds A with queued taps, the rest is unmergeable motion.
        assert!(pending.push(state(0, 1, 5)));
        assert!(pending.push(state(0, 0, 5)));
        assert!(pending.push(state(0, 1, 5)));
        while pending.len() < QUEUE {
            assert!(pending.push(Packet::Motion {
                dx: i16::MAX,
                dy: 0
            }));
        }
        assert!(!pending.push(state(1, 4, 0)), "ordinary state is refused");
        // Neutral for a pad with queued states replaces its latest.
        assert!(pending.push(neutral(0)));
        assert_eq!(pending.len(), QUEUE);
        assert_eq!(queued(&pending)[2], neutral(0));
        // Neutral for a pad with nothing queued still gets in.
        assert!(pending.push(neutral(1)));
        assert_eq!(*queued(&pending).last().unwrap(), neutral(1));
        // Disconnect drops the pad's states and always gets in.
        assert!(pending.push(Packet::Disconnect(2)));
        assert!(pending.push(Packet::Disconnect(0)));
        assert!(!queued(&pending).contains(&state(0, 1, 5)));
        // Release-all supersedes every queued pad state but keeps disconnects.
        assert!(pending.push(state(3, 0, 0)));
        assert!(pending.push(Packet::ReleaseAll));
        let now = queued(&pending);
        assert!(now.iter().all(|p| !matches!(p, Packet::Pad(_))));
        assert_eq!(*now.last().unwrap(), Packet::ReleaseAll);
        assert!(now.contains(&Packet::Disconnect(2)) && now.contains(&Packet::Disconnect(0)));
        let mut out = Vec::new();
        pending.drain(&mut out);
        assert_eq!(*out.last().unwrap(), 4);

        // However releases interleave with a full queue, it stays bounded.
        let mut pending = Pending::default();
        while pending.len() < QUEUE {
            assert!(pending.push(Packet::Motion {
                dx: i16::MAX,
                dy: 0
            }));
        }
        for round in 0..2000u32 {
            let pad = (round % 4) as u8;
            let packet = match round % 7 {
                0 => Packet::Disconnect(pad),
                1 => Packet::ReleaseAll,
                2 => state(pad, round & 3, 0),
                _ => neutral(pad),
            };
            let release = !matches!(packet, Packet::Pad(s) if !s.neutral());
            let accepted = pending.push(packet);
            assert!(accepted || !release, "{packet:?} refused");
            assert!(pending.len() <= MAX_PENDING, "{}", pending.len());
        }
    }

    #[test]
    fn status_text_is_fixed_and_tagged() {
        assert_eq!(status_line(b"ready"), Some((true, READY)));
        assert_eq!(status_line(b"nouinput"), Some((false, NO_UINPUT)));
        assert_eq!(status_line(b"failed"), Some((false, FAILED)));
        assert_eq!(status_line(b"<script>"), None);
        let event = status_event(false, NO_UINPUT);
        assert_eq!(&event[..2], &[15, 0]);
        assert_eq!(&event[2..], NO_UINPUT.as_bytes());
    }

    fn feed(lines: &mut StatusLines, data: &[u8]) -> (bool, Vec<(bool, &'static str)>) {
        let mut seen = Vec::new();
        let within = lines.feed(data, |ready, message| seen.push((ready, message)));
        (within, seen)
    }

    #[test]
    fn stray_lines_before_the_status_word_are_ignored_within_a_budget() {
        let mut lines = StatusLines::default();
        // A banner, an overlong motd line split across chunks, CRLF, then the word.
        let long = vec![b'#'; 4000];
        assert_eq!(
            feed(&mut lines, b"Welcome to omarchy\nLast login: x\r\n"),
            (true, vec![])
        );
        assert_eq!(feed(&mut lines, &long), (true, vec![]));
        assert_eq!(feed(&mut lines, &long), (true, vec![]));
        assert_eq!(
            feed(&mut lines, b"\nready"),
            (true, vec![]),
            "line not ended yet"
        );
        assert_eq!(feed(&mut lines, b"\r\n"), (true, vec![(true, READY)]));
        // A status word inside a longer line is not a status.
        assert_eq!(feed(&mut lines, b"not ready\nreadyready\n"), (true, vec![]));
        assert_eq!(feed(&mut lines, b"failed\n"), (true, vec![(false, FAILED)]));

        // Too many lines, too many bytes, or one endless line: give up.
        let mut lines = StatusLines::default();
        let many = b"x\n".repeat(STRAY_LINES);
        assert!(feed(&mut lines, &many).0);
        assert!(!feed(&mut lines, b"x\n").0);
        let mut lines = StatusLines::default();
        assert!(feed(&mut lines, &vec![b'x'; STRAY_BYTES]).0);
        assert!(!feed(&mut lines, b"x").0, "unterminated bytes count too");
        assert!(
            lines.line.len() <= StatusLines::KEEP,
            "memory stays bounded"
        );
    }

    #[test]
    fn helper_script_survives_fish_and_posix_single_quotes() {
        // fish interprets backslashes inside single quotes; the script has none.
        let script = include_str!("input_helper.py");
        assert!(!script.contains('\\') && !script.contains('\0'));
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
        data: Vec<u8>,
        eof: bool,
    }
    /// What the fake helper does when executed.
    #[derive(Clone, Copy)]
    struct Script {
        /// Written to stdout right after the exec is accepted.
        greeting: &'static [u8],
        /// Exit after the greeting, as the real helper does after a failure.
        exit: bool,
        /// Separate stderr messages sent after the greeting.
        chatter: usize,
    }
    impl Script {
        const READY: Self = Self {
            greeting: b"ready\n",
            exit: false,
            chatter: 0,
        };
        fn failing(greeting: &'static [u8]) -> Self {
            Self {
                greeting,
                exit: true,
                chatter: 0,
            }
        }
    }
    /// Any other exec command is a probe on another channel of the same
    /// connection (standing in for the video stream): it answers at once.
    const PROBE: &[u8] = b"probe";
    struct Host {
        seen: Arc<Mutex<Seen>>,
        script: Script,
    }
    impl server::Handler for Host {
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
            session.channel_success(channel)?;
            if data == PROBE {
                session.data(channel, b"pong".to_vec())?;
                session.eof(channel)?;
                session.close(channel)?;
                return Ok(());
            }
            self.seen.lock().unwrap().commands.push(data.to_vec());
            session.data(channel, self.script.greeting.to_vec())?;
            for _ in 0..self.script.chatter {
                session.extended_data(channel, 2, b"warning: chatty helper\n".to_vec())?;
            }
            if self.script.exit {
                session.exit_status_request(channel, 3)?;
                session.eof(channel)?;
                session.close(channel)?;
            }
            Ok(())
        }
        async fn data(
            &mut self,
            _channel: ChannelId,
            data: &[u8],
            _session: &mut server::Session,
        ) -> Result<(), Self::Error> {
            self.seen.lock().unwrap().data.extend_from_slice(data);
            Ok(())
        }
        async fn channel_eof(
            &mut self,
            channel: ChannelId,
            session: &mut server::Session,
        ) -> Result<(), Self::Error> {
            self.seen.lock().unwrap().eof = true;
            session.exit_status_request(channel, 0)?;
            session.eof(channel)?;
            session.close(channel)?;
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
        let seen = Arc::new(Mutex::new(Seen::default()));
        let config = server::Config {
            keys: vec![keys::ssh_key::private::Ed25519Keypair::from_seed(&[7; 32]).into()],
            ..Default::default()
        };
        let (client_io, server_io) = tokio::io::duplex(262144);
        let host = Host {
            seen: seen.clone(),
            script,
        };
        let server = tokio::spawn(async move {
            if let Ok(running) = server::run_stream(Arc::new(config), server_io, host).await {
                let _ = running.await;
            }
        });
        // The production per-channel queue (transport.rs), so back-pressure matches.
        let config = client::Config {
            channel_buffer_size: 16,
            ..Default::default()
        };
        let mut handle = client::connect_stream(Arc::new(config), client_io, AnyHost)
            .await
            .unwrap();
        assert!(handle.authenticate_none("test").await.unwrap().success());
        (handle, seen, server)
    }

    async fn wait_for_data(seen: &Mutex<Seen>, expected: &[u8]) {
        for _ in 0..200 {
            if seen.lock().unwrap().data == expected {
                break;
            }
            tokio::time::sleep(Duration::from_millis(10)).await;
        }
        assert_eq!(seen.lock().unwrap().data, expected);
    }

    #[tokio::test]
    async fn helper_channel_reports_ready_forwards_packets_and_closes_with_eof() {
        let (handle, seen, server) = connect(Script::READY).await;
        let input = Input::new();
        let (events, mut output) = mpsc::channel(8);
        let (stop, stop_rx) = watch::channel(false);
        let driver = async {
            assert!(input.open());
            // Queued before the exec reply; must still be flushed after it.
            assert_eq!(
                input.send(Packet::Motion { dx: 2, dy: -1 }),
                SendStatus::Queued
            );
            assert_eq!(output.recv().await.unwrap(), status_event(true, READY));
            assert_eq!(input.send(state_packet()), SendStatus::Queued);
            let mut expected = vec![3, 2, 0, 0xff, 0xff];
            state_packet().encode(&mut expected);
            wait_for_data(&seen, &expected).await;
            stop.send(true).unwrap();
        };
        tokio::time::timeout(Duration::from_secs(5), async {
            tokio::join!(run(&handle, &input, events, stop_rx), driver)
        })
        .await
        .unwrap();
        let seen = seen.lock().unwrap();
        assert!(seen.eof, "stop sends EOF so the helper releases pads");
        assert_eq!(seen.commands, vec![command().into_bytes()]);
        assert!(!input.open(), "closed with the session");
        assert!(
            output.try_recv().is_err(),
            "no failure reported on clean stop"
        );
        server.abort();
    }

    #[tokio::test]
    async fn missing_uinput_is_reported_once_and_input_can_reopen() {
        let (handle, _seen, server) = connect(Script::failing(b"nouinput\n")).await;
        let input = Input::new();
        let (events, mut output) = mpsc::channel(8);
        let (stop, stop_rx) = watch::channel(false);
        let driver = async {
            assert!(input.open());
            assert_eq!(output.recv().await.unwrap(), status_event(false, NO_UINPUT));
            // The helper exited; sends report not-open until passthrough is reopened.
            for _ in 0..200 {
                if input.send(Packet::Disconnect(0)) == SendStatus::NotOpen {
                    break;
                }
                tokio::time::sleep(Duration::from_millis(10)).await;
            }
            assert_eq!(input.send(Packet::Disconnect(0)), SendStatus::NotOpen);
            assert!(input.open());
            assert_eq!(output.recv().await.unwrap(), status_event(false, NO_UINPUT));
            stop.send(true).unwrap();
        };
        tokio::time::timeout(Duration::from_secs(5), async {
            tokio::join!(run(&handle, &input, events, stop_rx), driver)
        })
        .await
        .unwrap();
        assert!(output.try_recv().is_err());
        server.abort();
    }

    #[tokio::test]
    async fn login_banner_before_the_status_word_does_not_fail_passthrough() {
        let script = Script {
            greeting: b"Welcome to the desktop\nLast login: Thu from 100.64.0.2\r\n\
                ################################################################\n\
                ready\n",
            exit: false,
            chatter: 0,
        };
        let (handle, seen, server) = connect(script).await;
        let input = Input::new();
        let (events, mut output) = mpsc::channel(8);
        let (stop, stop_rx) = watch::channel(false);
        let driver = async {
            assert!(input.open());
            assert_eq!(output.recv().await.unwrap(), status_event(true, READY));
            assert_eq!(input.send(state_packet()), SendStatus::Queued);
            let mut expected = Vec::new();
            state_packet().encode(&mut expected);
            wait_for_data(&seen, &expected).await;
            stop.send(true).unwrap();
        };
        tokio::time::timeout(Duration::from_secs(5), async {
            tokio::join!(run(&handle, &input, events, stop_rx), driver)
        })
        .await
        .unwrap();
        assert!(output.try_recv().is_err(), "no failure after a banner");
        server.abort();
    }

    #[tokio::test]
    async fn endless_stray_output_fails_instead_of_buffering() {
        static FLOOD: [u8; STRAY_BYTES + 1] = [b'x'; STRAY_BYTES + 1];
        let script = Script {
            greeting: &FLOOD,
            exit: false,
            chatter: 0,
        };
        let (handle, _seen, server) = connect(script).await;
        let input = Input::new();
        let (events, mut output) = mpsc::channel(8);
        let (stop, stop_rx) = watch::channel(false);
        let driver = async {
            assert!(input.open());
            assert_eq!(output.recv().await.unwrap(), status_event(false, FAILED));
            stop.send(true).unwrap();
        };
        tokio::time::timeout(Duration::from_secs(5), async {
            tokio::join!(run(&handle, &input, events, stop_rx), driver)
        })
        .await
        .unwrap();
        server.abort();
    }

    /// Regression: the loop used to await status delivery (and writes) without
    /// reading the channel. With Kotlin not polling, a helper that kept talking
    /// filled russh's per-channel queue and froze the whole connection.
    #[tokio::test]
    async fn chatty_helper_never_stalls_the_connection() {
        let script = Script {
            greeting: b"ready\n",
            exit: false,
            chatter: 400,
        };
        let (handle, seen, server) = connect(script).await;
        let input = Input::new();
        // Kotlin is busy: the only event slot is already taken.
        let (events, mut output) = mpsc::channel(1);
        events.try_send(vec![1]).unwrap();
        let (stop, stop_rx) = watch::channel(false);
        let driver = async {
            assert!(input.open());
            // Let the greeting and all chatter reach the client.
            tokio::time::sleep(Duration::from_millis(300)).await;
            // Another channel on the same connection still answers promptly.
            let probe = async {
                let mut channel = handle.channel_open_session().await.unwrap();
                channel.exec(true, PROBE).await.unwrap();
                loop {
                    match channel.wait().await {
                        Some(ChannelMsg::Data { data }) => break data.to_vec(),
                        Some(_) => {}
                        None => panic!("probe closed without data"),
                    }
                }
            };
            let answer = tokio::time::timeout(Duration::from_millis(1000), probe)
                .await
                .expect("connection stalled behind the helper channel");
            assert_eq!(answer, b"pong");
            // Packets still flow while the status event waits for Kotlin.
            assert_eq!(input.send(state_packet()), SendStatus::Queued);
            let mut expected = Vec::new();
            state_packet().encode(&mut expected);
            wait_for_data(&seen, &expected).await;
            // Once Kotlin polls, the held status arrives.
            assert_eq!(output.recv().await.unwrap(), vec![1]);
            assert_eq!(output.recv().await.unwrap(), status_event(true, READY));
            stop.send(true).unwrap();
        };
        tokio::time::timeout(Duration::from_secs(10), async {
            tokio::join!(run(&handle, &input, events, stop_rx), driver)
        })
        .await
        .unwrap();
        assert!(seen.lock().unwrap().eof);
        server.abort();
    }

    fn state_packet() -> Packet {
        Packet::Pad(PadState {
            pad: 1,
            buttons: 0b101,
            sticks: [1, -1, 300, -300],
            triggers: [9, 200],
        })
    }
}
