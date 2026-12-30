//! The app's own SSH key, and the fingerprints people compare.

use russh::keys::ssh_key::LineEnding;
use russh::keys::{Algorithm, HashAlg, PrivateKey, PublicKey};

/// An Ed25519 key pair in OpenSSH form. The private half belongs in the
/// system's secure storage.
#[derive(Clone, uniffi::Record)]
pub struct ClientKey {
    pub private_key: String,
    /// The line for `authorized_keys`.
    pub public_key: String,
}

#[derive(Debug, thiserror::Error, uniffi::Error)]
pub enum KeyError {
    #[error("the key could not be created or read: {reason}")]
    Invalid { reason: String },
}

fn invalid(e: impl std::fmt::Display) -> KeyError {
    KeyError::Invalid {
        reason: e.to_string(),
    }
}

/// Create the key this device logs in with. `comment` names the device in
/// `authorized_keys`.
#[uniffi::export]
pub fn generate_client_key(comment: String) -> Result<ClientKey, KeyError> {
    let mut key = PrivateKey::random(&mut rand::rng(), Algorithm::Ed25519).map_err(invalid)?;
    // The comment ends up in a file with one key per line.
    let comment: String = comment.chars().filter(|c| !c.is_control()).collect();
    key.set_comment(comment);
    Ok(ClientKey {
        private_key: key.to_openssh(LineEnding::LF).map_err(invalid)?.to_string(),
        public_key: key.public_key().to_openssh().map_err(invalid)?,
    })
}

pub(crate) fn parse_private(text: &str) -> Result<PrivateKey, KeyError> {
    PrivateKey::from_openssh(text).map_err(invalid)
}

/// `SHA256:…`, as `ssh-keygen -l` prints it.
pub(crate) fn fingerprint(key: &PublicKey) -> String {
    key.fingerprint(HashAlg::Sha256).to_string()
}

/// `algorithm base64`, the form host keys are remembered in.
pub(crate) fn host_key_line(key: &PublicKey) -> String {
    let line = key.to_openssh().unwrap_or_default();
    line.split(' ').take(2).collect::<Vec<_>>().join(" ")
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn a_generated_key_reads_back() {
        let key = generate_client_key("Andrés' iPad\nssh-ed25519 evil".into()).unwrap();
        assert!(key.public_key.starts_with("ssh-ed25519 AAAA"));
        assert!(!key.public_key.contains('\n'));
        let private = parse_private(&key.private_key).unwrap();
        let line = host_key_line(private.public_key());
        assert!(key.public_key.starts_with(&line));
        assert!(fingerprint(private.public_key()).starts_with("SHA256:"));
        assert!(parse_private("nonsense").is_err());
    }
}
