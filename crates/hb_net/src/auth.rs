//! Group identity + password auth primitives (docs/protocol.md §1「群组」).
//!
//! A group is identified by its **display name**; the 8-byte `gid` used by
//! both discovery channels is `SHA256("harmonicbus/group/v1" ‖ name)[0..8]`,
//! so differently named groups never collide and the default group
//! (empty name) is simply the absence of a gid on the wire — v1 discovery
//! packets *are* default-group packets.
//!
//! Passwords never cross the wire. Joining a password-protected group is a
//! challenge–response over the TCP control channel: the server sends a
//! one-shot 16-byte `nonce`, the client answers
//! `HMAC-SHA256(key, nonce)` with `key = SHA256("harmonicbus/auth/v1" ‖
//! group ‖ 0x00 ‖ password)`. A captured proof is useless on another
//! connection (fresh nonce), and the password itself is never transmitted.
//!
//! Pure functions only; the challenge flow lives in `control_server` /
//! `control_client`.

use hmac::{Hmac, Mac};
use sha2::{Digest, Sha256};

type HmacSha256 = Hmac<Sha256>;

/// Length of a group id (`gid`).
pub const GID_LEN: usize = 8;
/// Length of a handshake nonce.
pub const NONCE_LEN: usize = 16;
/// Length of a proof (HMAC-SHA256 tag).
pub const PROOF_LEN: usize = 32;

/// A fresh 16-byte nonce from the OS CSPRNG.
///
/// `getrandom` is already in the dependency graph (via the TLS-free hash
/// deps), so this adds no package; it works on every target we ship
/// (Windows/Android/HarmonyOS/Linux all expose a kernel entropy source).
/// A failure here is unrecoverable for authentication (a predictable nonce
/// would let a captured proof be replayed), so it panics rather than
/// silently degrade — this runs on the handshake thread, never an RT path.
pub fn new_nonce() -> [u8; NONCE_LEN] {
    let mut nonce = [0u8; NONCE_LEN];
    getrandom::fill(&mut nonce).expect("OS CSPRNG unavailable");
    nonce
}

/// Domain separator for the group id hash.
const GID_DOMAIN: &[u8] = b"harmonicbus/group/v1";
/// Domain separator for the auth key derivation.
const AUTH_DOMAIN: &[u8] = b"harmonicbus/auth/v1";

/// 8-byte group fingerprint for a group name. The empty name maps to the
/// default group, which has no on-wire gid — callers send `None` for it.
pub fn group_gid(group: &str) -> [u8; GID_LEN] {
    let mut h = Sha256::new();
    h.update(GID_DOMAIN);
    h.update(group.as_bytes());
    let out = h.finalize();
    let mut gid = [0u8; GID_LEN];
    gid.copy_from_slice(&out[..GID_LEN]);
    gid
}

/// `Some(gid)` for a non-empty group name; `None` for the default group.
pub fn optional_gid(group: &str) -> Option<[u8; GID_LEN]> {
    (!group.is_empty()).then(|| group_gid(group))
}

/// Shared auth key for `(group, password)`. Domain-separated from the gid so
/// the two hashes of the same name are unrelated.
pub fn group_key(group: &str, password: &str) -> [u8; 32] {
    let mut h = Sha256::new();
    h.update(AUTH_DOMAIN);
    h.update(group.as_bytes());
    h.update([0u8]);
    h.update(password.as_bytes());
    h.finalize().into()
}

/// Client-side proof for one server nonce.
pub fn proof(key: &[u8; 32], nonce: &[u8]) -> [u8; PROOF_LEN] {
    let mut mac = HmacSha256::new_from_slice(key).expect("HMAC accepts any key length");
    mac.update(nonce);
    mac.finalize().into_bytes().into()
}

/// Server-side verification: constant-time (HMAC) comparison.
pub fn verify(key: &[u8; 32], nonce: &[u8], proof_bytes: &[u8]) -> bool {
    let expected = proof(key, nonce);
    // `ct_eq` via hmac's `Mac` would need the tag type; a manual fold keeps
    // the dependency surface at sha2+hmac.
    if proof_bytes.len() != expected.len() {
        return false;
    }
    let mut diff = 0u8;
    for (a, b) in expected.iter().zip(proof_bytes.iter()) {
        diff |= a ^ b;
    }
    diff == 0
}

/// Hex-encode (lowercase) for the wire (TXT/JSON string fields).
pub fn hex_encode(bytes: &[u8]) -> String {
    const HEX: &[u8; 16] = b"0123456789abcdef";
    let mut out = String::with_capacity(bytes.len() * 2);
    for b in bytes {
        out.push(HEX[(b >> 4) as usize] as char);
        out.push(HEX[(b & 0xF) as usize] as char);
    }
    out
}

/// Hex-decode; `None` on odd length or non-hex characters.
pub fn hex_decode(s: &str) -> Option<Vec<u8>> {
    let b = s.as_bytes();
    if !b.len().is_multiple_of(2) {
        return None;
    }
    let mut out = Vec::with_capacity(b.len() / 2);
    for pair in b.as_chunks::<2>().0 {
        let hi = (pair[0] as char).to_digit(16)?;
        let lo = (pair[1] as char).to_digit(16)?;
        out.push(((hi << 4) | lo) as u8);
    }
    Some(out)
}

/// Wire-format gid as 16 lowercase hex chars (mDNS TXT `gid` value).
pub fn gid_hex(gid: &[u8; GID_LEN]) -> String {
    hex_encode(gid)
}

/// Parse a `gid` hex string back to bytes; `None` on any malformed input.
pub fn gid_from_hex(s: &str) -> Option<[u8; GID_LEN]> {
    let v = hex_decode(s)?;
    (<[u8; GID_LEN]>::try_from(v.as_slice())).ok()
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn gid_is_deterministic_and_name_sensitive() {
        let a = group_gid("客厅");
        let b = group_gid("客厅");
        let c = group_gid("书房");
        assert_eq!(a, b);
        assert_ne!(a, c);
        assert_ne!(group_gid(""), group_gid("\u{0}"));
    }

    #[test]
    fn optional_gid_is_none_only_for_the_default_group() {
        assert_eq!(optional_gid(""), None);
        assert!(optional_gid("abc").is_some());
    }

    /// Known-answer test: SHA256("harmonicbus/group/v1abc")[0..8].
    #[test]
    fn gid_matches_reference_digest() {
        let mut h = Sha256::new();
        h.update(b"harmonicbus/group/v1");
        h.update(b"abc");
        let ref_gid: [u8; 8] = h.finalize()[..8].try_into().unwrap();
        assert_eq!(group_gid("abc"), ref_gid);
    }

    #[test]
    fn proof_roundtrip_and_rejects_wrong_inputs() {
        let key = group_key("abc", "hunter2");
        let nonce = [7u8; NONCE_LEN];
        let p = proof(&key, &nonce);
        assert!(verify(&key, &nonce, &p));
        // Wrong password / group → different key → proof fails.
        assert!(!verify(&group_key("abc", "hunter3"), &nonce, &p));
        assert!(!verify(&group_key("abd", "hunter2"), &nonce, &p));
        // Wrong nonce (replay from another session).
        assert!(!verify(&key, &[8u8; NONCE_LEN], &p));
        // Truncated/garbage proof.
        assert!(!verify(&key, &nonce, &p[..31]));
        assert!(!verify(&key, &nonce, &[]));
    }

    /// Known-answer test against an independent HMAC-SHA256 computation.
    #[test]
    fn proof_matches_reference_hmac() {
        let key = group_key("", "pw");
        let nonce = [1u8; 16];
        let mut mac = HmacSha256::new_from_slice(&key).unwrap();
        mac.update(&nonce);
        let expected: [u8; 32] = mac.finalize().into_bytes().into();
        assert_eq!(proof(&key, &nonce), expected);
    }

    #[test]
    fn hex_roundtrip_and_rejects() {
        let bytes = [0x00, 0x0f, 0xa5, 0xff];
        let s = hex_encode(&bytes);
        assert_eq!(s, "000fa5ff");
        assert_eq!(hex_decode(&s).as_deref(), Some(&bytes[..]));
        assert_eq!(hex_decode("0"), None);
        assert_eq!(hex_decode("zz"), None);
        assert_eq!(hex_decode(""), Some(vec![]));
    }

    #[test]
    fn gid_hex_roundtrip() {
        let gid = group_gid("群组A");
        assert_eq!(gid_from_hex(&gid_hex(&gid)), Some(gid));
        assert_eq!(gid_from_hex("nothex!"), None);
        assert_eq!(gid_from_hex("abcd"), None); // wrong length
    }

    #[test]
    fn nonces_are_unique_and_nonzero() {
        let a = new_nonce();
        let b = new_nonce();
        assert_eq!(a.len(), NONCE_LEN);
        assert_ne!(a, b, "two nonces must not collide");
        assert_ne!(a, [0u8; NONCE_LEN], "nonce must not be all zeroes");
    }
}
