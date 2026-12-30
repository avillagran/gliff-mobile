//! The SSH connection: one exec channel that runs `gliff-server` on the other
//! machine and carries the protocol.

use std::borrow::Cow;
use std::sync::{Arc, Mutex};
use std::time::Duration;

use russh::client::{self, AuthResult, KeyboardInteractiveAuthResponse};
use russh::keys::{PrivateKeyWithHashAlg, PublicKey, PublicKeyOrCertificate};
use russh::{Channel, ChannelMsg, ChannelReadHalf, Disconnect, MethodKind};
use tokio::io::{AsyncWrite, AsyncWriteExt, DuplexStream};
use tokio::net::TcpStream;
use tokio::sync::watch;
use tokio::time::timeout;

use crate::keys::{fingerprint, host_key_line, parse_private};
use crate::EndReason;

pub const SSH_PORT: u16 = 22;
/// Where gliff-osx and gliff-win serve SSH themselves.
pub const GLIFF_PORT: u16 = 2222;

const CONNECT_TIMEOUT: Duration = Duration::from_secs(8);
const LOGIN_TIMEOUT: Duration = Duration::from_secs(20);
/// The desktop apps ask their user before they accept a new key.
const APPROVAL_TIMEOUT: Duration = Duration::from_secs(120);
const BANNER_TIMEOUT: Duration = Duration::from_secs(2);
/// Room for a whole keyframe, so a slow moment in the app does not hold the
/// SSH connection up.
const PIPE: usize = 4 * 1024 * 1024;
const STDERR_LIMIT: usize = 4096;

/// A key this device already trusts for a machine's port.
#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct KnownHostKey {
    pub port: u16,
    /// `algorithm base64`.
    pub key: String,
}

#[derive(Debug, Clone)]
pub struct Login {
    pub host: String,
    pub user: String,
    pub private_key: String,
    pub password: Option<String>,
    pub known_host_keys: Vec<KnownHostKey>,
}

/// What the check of the server's key came to, for the error to tell.
#[derive(Debug, Clone)]
enum HostKeyVerdict {
    Trusted,
    Unknown(PublicKey),
    Changed(PublicKey),
}

struct Client {
    /// The keys on file for this port.
    known: Vec<String>,
    verdict: Arc<Mutex<Option<HostKeyVerdict>>>,
}

fn judge(known: &[String], key: &PublicKey) -> HostKeyVerdict {
    let line = host_key_line(key);
    if known.contains(&line) {
        HostKeyVerdict::Trusted
    } else if known.is_empty() {
        HostKeyVerdict::Unknown(key.clone())
    } else {
        // One of another algorithm counts as changed too: the server is
        // asked for the algorithm on file first.
        HostKeyVerdict::Changed(key.clone())
    }
}

impl client::Handler for Client {
    type Error = russh::Error;

    async fn check_server_key(
        &mut self,
        key: &PublicKeyOrCertificate,
    ) -> Result<bool, Self::Error> {
        // Certificates are never asked for, so one is not trusted.
        let PublicKeyOrCertificate::PublicKey { key, .. } = key else {
            return Ok(false);
        };
        let verdict = judge(&self.known, key);
        let trusted = matches!(verdict, HostKeyVerdict::Trusted);
        *self.verdict.lock().unwrap_or_else(|e| e.into_inner()) = Some(verdict);
        Ok(trusted)
    }
}

/// A machine that let us in.
pub struct Machine {
    handle: client::Handle<Client>,
    /// It is gliff-osx or gliff-win rather than a system SSH server.
    pub gliff_app: bool,
}

/// The remote command's streams.
pub struct Remote {
    pub reader: DuplexStream,
    pub writer: Box<dyn AsyncWrite + Send + Unpin>,
    stderr: Arc<Mutex<Vec<u8>>>,
    ended: watch::Receiver<Option<Option<u32>>>,
}

impl Remote {
    /// The command's exit status and what it wrote to stderr, once its output
    /// has ended.
    pub async fn outcome(&mut self) -> (Option<u32>, String) {
        let status = timeout(Duration::from_secs(2), self.ended.wait_for(Option::is_some))
            .await
            .ok()
            .and_then(|r| r.ok().and_then(|s| *s))
            .flatten();
        let stderr = self.stderr.lock().unwrap_or_else(|e| e.into_inner());
        (status, String::from_utf8_lossy(&stderr).trim().to_owned())
    }
}

fn unreachable_because(e: impl std::fmt::Display) -> EndReason {
    EndReason::Unreachable {
        message: e.to_string(),
    }
}

fn failed(e: impl std::fmt::Display) -> EndReason {
    EndReason::Failed {
        message: e.to_string(),
    }
}

async fn open(host: &str, port: u16) -> Result<TcpStream, EndReason> {
    let stream = timeout(CONNECT_TIMEOUT, TcpStream::connect((host, port)))
        .await
        .map_err(|_| unreachable_because("the machine did not answer"))?
        .map_err(unreachable_because)?;
    let _ = stream.set_nodelay(true);
    Ok(stream)
}

/// Whether gliff-osx or gliff-win greets on `stream`, which is left unread.
/// Not proof of who answers: its key is checked like any other.
async fn greets_as_gliff(stream: &TcpStream) -> bool {
    const GREETING: &[u8] = b"SSH-2.0-gliff";
    let greeting = async {
        let mut start = [0u8; GREETING.len()];
        loop {
            let n = stream.peek(&mut start).await.unwrap_or(0);
            if n == 0 || start[..n] != GREETING[..n] {
                return false;
            }
            if n == GREETING.len() {
                return true;
            }
            // Part of it is here, so the rest is about to be.
            tokio::time::sleep(Duration::from_millis(10)).await;
        }
    };
    timeout(BANNER_TIMEOUT, greeting).await.unwrap_or(false)
}

/// Whether gliff-osx or gliff-win serves on this port. A firewall may drop
/// the attempt, so it is given up on early.
pub async fn gliff_answers(host: &str, port: u16) -> bool {
    match timeout(BANNER_TIMEOUT, open(host, port)).await {
        Ok(Ok(stream)) => greets_as_gliff(&stream).await,
        _ => false,
    }
}

impl Machine {
    pub async fn log_in(login: &Login, port: u16) -> Result<Self, EndReason> {
        let known: Vec<String> = login
            .known_host_keys
            .iter()
            .filter(|k| k.port == port)
            .map(|k| k.key.clone())
            .collect();
        let mut config = client::Config::default();
        config.window_size = 8 * 1024 * 1024;
        config.maximum_packet_size = 32 * 1024;
        config.channel_buffer_size = 256;
        config.keepalive_interval = Some(Duration::from_secs(5));
        config.keepalive_max = 3;
        config.nodelay = true;
        // Ask for the kind of key on file first, so a server with several
        // does not look like a different one.
        let mut wanted = config.preferred.key.to_vec();
        wanted.sort_by_key(|a| {
            !known
                .iter()
                .any(|k| k.split(' ').next() == Some(a.as_str()))
        });
        config.preferred.key = Cow::Owned(wanted);

        let verdict = Arc::new(Mutex::new(None));
        let client = Client {
            known,
            verdict: verdict.clone(),
        };
        let stream = open(&login.host, port).await?;
        let gliff_app = greets_as_gliff(&stream).await;
        let connecting = client::connect_stream(Arc::new(config), stream, client);
        let mut handle = match timeout(LOGIN_TIMEOUT, connecting).await {
            Ok(Ok(handle)) => handle,
            Ok(Err(e)) => {
                let verdict = verdict.lock().unwrap_or_else(|e| e.into_inner()).take();
                return Err(match verdict {
                    Some(HostKeyVerdict::Unknown(key)) => EndReason::HostKeyUnknown {
                        port,
                        key: host_key_line(&key),
                        fingerprint: fingerprint(&key),
                    },
                    Some(HostKeyVerdict::Changed(key)) => EndReason::HostKeyChanged {
                        port,
                        key: host_key_line(&key),
                        fingerprint: fingerprint(&key),
                    },
                    _ => unreachable_because(e),
                });
            }
            Err(_) => return Err(unreachable_because("the machine did not answer")),
        };
        let wait = if gliff_app {
            APPROVAL_TIMEOUT
        } else {
            LOGIN_TIMEOUT
        };
        timeout(wait, authenticate(&mut handle, login))
            .await
            .map_err(|_| unreachable_because("the login was not answered"))??;
        Ok(Self { handle, gliff_app })
    }

    /// Run `command`, with its output going to [`Remote::reader`].
    pub async fn exec(&self, command: &str) -> Result<Remote, EndReason> {
        let channel = self.handle.channel_open_session().await.map_err(failed)?;
        channel.exec(true, command).await.map_err(failed)?;
        let (near, far) = tokio::io::duplex(PIPE);
        let stderr = Arc::new(Mutex::new(Vec::new()));
        let (ended_tx, ended) = watch::channel(None);
        let (read, write) = channel.split();
        tokio::spawn(pump(read, far, stderr.clone(), ended_tx));
        Ok(Remote {
            reader: near,
            writer: Box::new(write.make_writer()),
            stderr,
            ended,
        })
    }

    /// Let this device in by its key from now on. Only for a system SSH
    /// server: the desktop apps keep their own list.
    pub async fn install_key(&self, public_key: &str) -> Result<(), EndReason> {
        const SCRIPT: &str = "sh -c 'umask 077 && k=$(cat) && [ -n \"$k\" ] && mkdir -p ~/.ssh \
             && touch ~/.ssh/authorized_keys && (grep -qxF \"$k\" ~/.ssh/authorized_keys \
             || printf \"%s\\n\" \"$k\" >> ~/.ssh/authorized_keys)'";
        let mut channel: Channel<_> = self.handle.channel_open_session().await.map_err(failed)?;
        channel.exec(true, SCRIPT).await.map_err(failed)?;
        let mut writer = channel.make_writer();
        writer
            .write_all(public_key.trim().as_bytes())
            .await
            .map_err(failed)?;
        channel.eof().await.map_err(failed)?;
        let status = async {
            while let Some(msg) = channel.wait().await {
                if let ChannelMsg::ExitStatus { exit_status } = msg {
                    return Some(exit_status);
                }
            }
            None
        };
        match timeout(LOGIN_TIMEOUT, status).await {
            Ok(Some(0)) => Ok(()),
            _ => Err(failed("the key could not be saved on the machine")),
        }
    }

    pub async fn disconnect(&self) {
        let bye = self.handle.disconnect(Disconnect::ByApplication, "", "");
        let _ = timeout(Duration::from_millis(500), bye).await;
    }
}

/// Move the channel's output to `out` until it ends.
async fn pump(
    mut channel: ChannelReadHalf,
    mut out: DuplexStream,
    stderr: Arc<Mutex<Vec<u8>>>,
    ended: watch::Sender<Option<Option<u32>>>,
) {
    let mut status = None;
    let mut open = true;
    while let Some(msg) = channel.wait().await {
        match msg {
            ChannelMsg::Data { data } if open => open = out.write_all(&data).await.is_ok(),
            ChannelMsg::ExtendedData { data, .. } => {
                let mut stderr = stderr.lock().unwrap_or_else(|e| e.into_inner());
                stderr.extend_from_slice(&data);
                let over = stderr.len().saturating_sub(STDERR_LIMIT);
                stderr.drain(..over);
            }
            ChannelMsg::ExitStatus { exit_status } => status = Some(exit_status),
            _ => {}
        }
    }
    // Before the reader sees the end, so it can ask why.
    let _ = ended.send(Some(status));
}

async fn authenticate(handle: &mut client::Handle<Client>, login: &Login) -> Result<(), EndReason> {
    let key = parse_private(&login.private_key).map_err(failed)?;
    let key = PrivateKeyWithHashAlg::new(Arc::new(key), None);
    let result = handle
        .authenticate_publickey(&login.user, key)
        .await
        .map_err(unreachable_because)?;
    let AuthResult::Failure {
        remaining_methods, ..
    } = result
    else {
        return Ok(());
    };
    let password = remaining_methods.contains(&MethodKind::Password);
    let interactive = remaining_methods.contains(&MethodKind::KeyboardInteractive);
    let refused = EndReason::LoginRefused {
        password_allowed: password || interactive,
    };
    let Some(secret) = &login.password else {
        return Err(refused);
    };
    if password {
        let result = handle
            .authenticate_password(&login.user, secret)
            .await
            .map_err(unreachable_because)?;
        if result.success() {
            return Ok(());
        }
    }
    if interactive && answer_prompts(handle, login, secret).await? {
        return Ok(());
    }
    Err(refused)
}

/// Answer the server's one hidden prompt with the password. Anything else it
/// asks, such as a one-time code, is not something this app can answer.
async fn answer_prompts(
    handle: &mut client::Handle<Client>,
    login: &Login,
    secret: &str,
) -> Result<bool, EndReason> {
    let mut response = handle
        .authenticate_keyboard_interactive_start(&login.user, None)
        .await
        .map_err(unreachable_because)?;
    let mut answered = false;
    loop {
        match response {
            KeyboardInteractiveAuthResponse::Success => return Ok(true),
            KeyboardInteractiveAuthResponse::Failure { .. } => return Ok(false),
            KeyboardInteractiveAuthResponse::InfoRequest { prompts, .. } => {
                let answers = match prompts.as_slice() {
                    [] => Vec::new(),
                    [prompt] if !prompt.echo && !answered => {
                        answered = true;
                        vec![secret.to_owned()]
                    }
                    _ => return Ok(false),
                };
                response = handle
                    .authenticate_keyboard_interactive_respond(answers)
                    .await
                    .map_err(unreachable_because)?;
            }
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::keys::generate_client_key;

    #[test]
    fn a_host_key_has_to_be_the_one_on_file() {
        let key = |_| {
            let pair = generate_client_key(String::new()).unwrap();
            PublicKey::from_openssh(&pair.public_key).unwrap()
        };
        let (a, b) = (key(0), key(1));
        assert!(matches!(judge(&[], &a), HostKeyVerdict::Unknown(k) if k == a));
        let known = vec![host_key_line(&a)];
        assert!(matches!(judge(&known, &a), HostKeyVerdict::Trusted));
        assert!(matches!(judge(&known, &b), HostKeyVerdict::Changed(k) if k == b));
        let rsa = vec!["ssh-rsa AAAA".to_owned()];
        assert!(matches!(judge(&rsa, &a), HostKeyVerdict::Changed(_)));
    }
}
