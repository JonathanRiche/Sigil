//! Typed desktop actions over auxiliary channels of the verified SSH connection.
use russh::{client, ChannelMsg};
use std::time::Duration;
use tokio::sync::{mpsc, watch};

pub const QUEUE: usize = 8;
pub struct Action {
    pub kind: u32,
    pub identity: String,
}
impl Action {
    pub fn new(kind: i32, identity: String) -> Option<Self> {
        let valid = match kind {
            2 => window_address(&identity),
            5 => {
                !identity.is_empty()
                    && identity.len() <= 9
                    && identity.bytes().all(|b| b.is_ascii_digit())
            }
            16 | 18 => {
                (1..=128).contains(&identity.len())
                    && identity.as_bytes()[0].is_ascii_alphanumeric()
                    && identity
                        .bytes()
                        .all(|b| b.is_ascii_alphanumeric() || b"-_.".contains(&b))
            }
            15 => !identity.is_empty() && identity.len() <= 16384 && !identity.contains('\0'),
            // Phone-sized screen: move a workspace or window onto this session's headless output,
            // or return every workspace on it to a real monitor. Only Gliff's own headless outputs
            // (`gliff-<pid>`) can be named, so these cannot rearrange arbitrary monitors.
            19 => identity.split_once('/').is_some_and(|(id, output)| {
                !id.is_empty()
                    && id.len() <= 9
                    && id.bytes().all(|b| b.is_ascii_digit())
                    && id.bytes().any(|b| b != b'0')
                    && gliff_output(output)
            }),
            20 => identity
                .split_once('/')
                .is_some_and(|(address, output)| window_address(address) && gliff_output(output)),
            21 => gliff_output(&identity),
            1 | 3 | 4 | 6..=14 | 17 => identity.is_empty(),
            _ => false,
        };
        valid.then_some(Self {
            kind: kind as u32,
            identity,
        })
    }
}
fn window_address(identity: &str) -> bool {
    identity.starts_with("0x")
        && (3..=18).contains(&identity.len())
        && identity[2..].bytes().all(|b| b.is_ascii_hexdigit())
}
/// A headless output created by gliff-server: `gliff-` and the server's process id.
pub fn gliff_output(name: &str) -> bool {
    name.strip_prefix("gliff-")
        .is_some_and(|pid| (1..=10).contains(&pid.len()) && pid.bytes().all(|b| b.is_ascii_digit()))
}
pub fn valid_output(name: &str) -> bool {
    !name.is_empty()
        && name.len() <= 128
        && name.as_bytes()[0].is_ascii_alphanumeric()
        && name
            .bytes()
            .all(|b| b.is_ascii_alphanumeric() || b"-_.:".contains(&b))
}
fn command(action: &Action) -> String {
    // Only the compile-time script is shell-quoted; identities are strict ASCII
    // address/decimal literals, never executable fragments or arbitrary strings.
    let script = include_str!("desktop.py").replace('\'', "'\\''");
    format!(
        "python3 -c '{}' {} {}",
        script,
        action.kind,
        if action.kind == 15 {
            ""
        } else {
            action.identity.as_str()
        }
    )
}
async fn execute<H: client::Handler>(
    handle: &client::Handle<H>,
    action: &Action,
) -> Result<Vec<u8>, &'static str> {
    let mut channel = tokio::time::timeout(Duration::from_secs(3), handle.channel_open_session())
        .await
        .map_err(|_| "desktop channel timed out")?
        .map_err(|_| "desktop channel failed")?;
    let result = tokio::time::timeout(Duration::from_secs(8), async {
        channel
            .exec(true, command(action))
            .await
            .map_err(|_| "desktop exec failed")?;
        let mut accepted = false;
        let mut status = None;
        let mut output = Vec::new();
        while let Some(message) = channel.wait().await {
            match message {
                ChannelMsg::Success => {
                    accepted = true;
                    if action.kind == 15 {
                        channel
                            .data(action.identity.as_bytes())
                            .await
                            .map_err(|_| "text input failed")?;
                    }
                    channel
                        .eof()
                        .await
                        .map_err(|_| "desktop stdin close failed")?;
                }
                ChannelMsg::Failure => return Err("desktop command rejected"),
                ChannelMsg::Data { data } => {
                    if output.len().saturating_add(data.len()) > 65536 {
                        return Err("desktop response too large");
                    }
                    output.extend_from_slice(&data);
                }
                ChannelMsg::ExitStatus { exit_status } => status = Some(exit_status),
                ChannelMsg::Close => break,
                _ => {} // stderr is intentionally not retained or exposed.
            }
        }
        if !accepted || status != Some(0) {
            return Err("desktop action unavailable or failed");
        }
        if action.kind == 1 {
            std::str::from_utf8(&output).map_err(|_| "invalid desktop metadata")?;
        }
        Ok(output)
    })
    .await
    .unwrap_or(Err("desktop action timed out"));
    let _ = tokio::time::timeout(Duration::from_millis(200), channel.close()).await;
    result
}
/// Wakes switched-off host displays before a mirror starts and waits, bounded, until they are lit
/// and stable. Internal to the connect path only: `Action::new` never accepts this kind from Kotlin.
/// Returns the helper's verdict: `awake`, `woke` or `asleep`.
pub(crate) async fn wake_displays<H: client::Handler>(
    handle: &client::Handle<H>,
) -> Result<Vec<u8>, &'static str> {
    execute(
        handle,
        &Action {
            kind: 22,
            identity: String::new(),
        },
    )
    .await
}
pub async fn run<H: client::Handler>(
    handle: &client::Handle<H>,
    mut actions: mpsc::Receiver<Action>,
    events: mpsc::Sender<Vec<u8>>,
    mut cancel: watch::Receiver<bool>,
) {
    loop {
        tokio::select! {
            biased;
            _ = crate::session::cancelled(&mut cancel) => return,
            action = actions.recv() => {
                let Some(action) = action else { return; };
                let work = async {
                    let result = execute(handle, &action).await;
                    if action.kind == 1 {
                        if let Ok(data) = &result {
                            let mut event = Vec::with_capacity(data.len()+1); event.push(11); event.extend_from_slice(data);
                            tokio::time::timeout(Duration::from_secs(2),events.send(event)).await.ok();
                        }
                    }
                    if action.kind == 16 {
                        if let Ok(data) = &result {
                            // Icon bytes, tagged with the class they were requested for.
                            let mut event = Vec::with_capacity(data.len()+action.identity.len()+2); event.push(13); event.push(action.identity.len() as u8); event.extend_from_slice(action.identity.as_bytes()); event.extend_from_slice(data);
                            tokio::time::timeout(Duration::from_secs(2),events.send(event)).await.ok();
                        }
                    }
                    if action.kind == 17 {
                        if let Ok(data) = &result {
                            let mut event = Vec::with_capacity(data.len()+1); event.push(14); event.extend_from_slice(data);
                            tokio::time::timeout(Duration::from_secs(2),events.send(event)).await.ok();
                        }
                    }
                    let mut event = vec![12]; event.extend_from_slice(&action.kind.to_le_bytes()); event.push(u8::from(result.is_ok()));
                    if let Err(message) = result { event.extend_from_slice(message.as_bytes()); }
                    tokio::time::timeout(Duration::from_secs(2),events.send(event)).await.ok();
                };
                tokio::select! { biased; _ = crate::session::cancelled(&mut cancel) => return, _ = work => {} }
            }
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn valid(kind: i32, identity: &str) -> bool {
        Action::new(kind, identity.to_string()).is_some()
    }

    #[test]
    fn phone_screen_actions_accept_only_gliff_outputs_and_literal_targets() {
        assert!(valid(19, "3/gliff-2496124"));
        assert!(valid(19, "999999999/gliff-1"));
        assert!(valid(20, "0x55d0c0ffee/gliff-42"));
        assert!(valid(21, "gliff-42"));
        for (kind, identity) in [
            (19, "3/HDMI-A-1"),
            (19, "0/gliff-1"),
            (19, "-3/gliff-1"),
            (19, "1234567890/gliff-1"),
            (19, "3/gliff-"),
            (19, "3/gliff-12345678901"),
            (19, "3"),
            (19, "3/gliff-1/x"),
            (19, "3/gliff-1;reboot"),
            (19, "3 /gliff-1"),
            (20, "0x/gliff-1"),
            (20, "55d0/gliff-1"),
            (20, "0x55d0/DP-1"),
            (20, "0x12345678901234567/gliff-1"),
            (21, "HDMI-A-1"),
            (21, ""),
            (21, "gliff-1 HDMI-A-1"),
            (21, "special:gliff-1"),
        ] {
            assert!(!valid(kind, identity), "{kind} {identity:?}");
        }
    }

    #[test]
    fn phone_screen_commands_pass_the_validated_identity_as_one_argument() {
        let action = Action::new(19, "3/gliff-42".into()).unwrap();
        let command = command(&action);
        assert!(command.starts_with("python3 -c '"));
        assert!(command.ends_with("' 19 3/gliff-42"));
        let action = Action::new(21, "gliff-42".into()).unwrap();
        assert!(command_tail(&action).eq(" 21 gliff-42"));
        let action = Action::new(20, "0xabc/gliff-42".into()).unwrap();
        assert!(command_tail(&action).eq(" 20 0xabc/gliff-42"));
    }

    fn command_tail(action: &Action) -> String {
        let command = command(action);
        command[command.rfind('\'').unwrap() + 1..].to_string()
    }

    #[test]
    fn existing_actions_keep_their_validation() {
        assert!(valid(2, "0xabc"));
        assert!(!valid(2, "abc"));
        assert!(valid(5, "3"));
        assert!(!valid(5, "3/gliff-1"));
        assert!(valid(1, ""));
        assert!(!valid(22, ""));
        assert!(gliff_output("gliff-2496124"));
        assert!(!gliff_output("gliff-abc"));
        assert!(valid_output("HDMI-A-1"));
    }
}
