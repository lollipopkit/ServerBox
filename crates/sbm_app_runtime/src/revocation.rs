//! The list of packages ServerBox has withdrawn (a kill switch for a malicious
//! or dangerously broken one), signed with a first-party key.
//!
//! The official catalog carries it as `revocations: { list, key, signature }`:
//! `list` is the list as JSON text, exactly what was signed, so whoever serves
//! the catalog can neither forge one nor go back to an older one. Leaving it out
//! only keeps the list a host already has.

use serde::{Deserialize, Serialize};
use sha2::{Digest, Sha256};

use crate::package::{Manifest, localized_text};
use crate::sign::verify_first_party;

/// Told apart from a package's listing, which the same key signs.
const DOMAIN: &str = "serverbox-revocations\n";
const MAX_LIST_BYTES: usize = 256 << 10;

/// What the catalog carries, and what a host keeps on disk.
#[derive(Debug, Clone, Serialize, Deserialize)]
struct Envelope {
    list: String,
    key: String,
    signature: String,
}

/// The packages one entry means: of [id], of [publisher_key], or both; every
/// version when none is named.
#[derive(Debug, Clone, PartialEq, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct Entry {
    #[serde(default)]
    pub id: Option<String>,
    #[serde(default)]
    pub publisher_key: Option<String>,
    #[serde(default)]
    pub versions: Vec<String>,
    /// For the owner: a text, or one by locale.
    pub reason: serde_json::Value,
}

impl Entry {
    fn matches(&self, id: &str, version: &str, publisher_key: Option<&str>) -> bool {
        (self.id.is_some() || self.publisher_key.is_some())
            && self.id.as_deref().is_none_or(|i| i == id)
            && self.publisher_key.as_deref().is_none_or(|k| Some(k) == publisher_key)
            && (self.versions.is_empty() || self.versions.iter().any(|v| v == version))
    }

    pub fn reason_for(&self, locale: &str) -> String {
        localized_text(&self.reason, locale).unwrap_or_default()
    }
}

#[derive(Debug, Clone, Default, Deserialize)]
struct List {
    /// When it was made, in Unix seconds: a list replaces only an older one.
    issued: u64,
    entries: Vec<Entry>,
}

/// The list in force, empty until one is read.
#[derive(Debug, Clone, Default)]
pub struct Revocations {
    list: List,
    raw: Option<String>,
}

impl Revocations {
    /// [raw] (the catalog's `revocations`, or a host's own copy) once its
    /// signature holds.
    pub fn read(raw: &str) -> Result<Self, &'static str> {
        Self::read_with(raw, verify_first_party)
    }

    fn read_with(raw: &str, verify: impl Fn(&str, &[u8], &str) -> Result<(), &'static str>) -> Result<Self, &'static str> {
        if raw.len() > 2 * MAX_LIST_BYTES {
            return Err("tooLarge");
        }
        let envelope: Envelope = serde_json::from_str(raw).map_err(|_| "malformed")?;
        if envelope.list.len() > MAX_LIST_BYTES {
            return Err("tooLarge");
        }
        let digest = Sha256::new().chain_update(DOMAIN).chain_update(&envelope.list).finalize();
        verify(&envelope.key, &digest, &envelope.signature)?;
        let list = serde_json::from_str(&envelope.list).map_err(|_| "malformed")?;
        Ok(Self { list, raw: Some(raw.to_string()) })
    }

    /// Whether [other] was made after this one.
    pub fn is_older_than(&self, other: &Self) -> bool {
        other.raw.is_some() && (self.raw.is_none() || self.list.issued < other.list.issued)
    }

    /// Whether [other] carries the exact same signed list as this one.
    pub fn is_same_as(&self, other: &Self) -> bool {
        self.raw.is_some() && self.raw == other.raw && self.list.issued == other.list.issued
    }

    /// What it was read from, to keep.
    pub fn raw(&self) -> Option<&str> {
        self.raw.as_deref()
    }

    /// The entry that withdraws version [version] of [id], signed with
    /// [publisher_key].
    pub fn find(&self, id: &str, version: &str, publisher_key: Option<&str>) -> Option<&Entry> {
        self.list.entries.iter().find(|e| e.matches(id, version, publisher_key))
    }

    /// [`Self::find`] for a package.
    pub fn of(&self, manifest: &Manifest, publisher_key: Option<&str>) -> Option<&Entry> {
        self.find(&manifest.id(), &manifest.version, publisher_key)
    }

    /// The entry that withdraws every version (`versions` empty) of [id]
    /// signed with [publisher_key], used when an unresolved record's version
    /// cannot be read from disk or cached metadata.
    pub fn matches_any_version(&self, id: &str, publisher_key: Option<&str>) -> Option<&Entry> {
        self.list.entries.iter().find(|e| {
            e.versions.is_empty()
                && (e.id.is_some() || e.publisher_key.is_some())
                && e.id.as_deref().is_none_or(|i| i == id)
                && e.publisher_key.as_deref().is_none_or(|k| Some(k) == publisher_key)
        })
    }
}

#[cfg(any(test, feature = "test-revocations"))]
impl Revocations {
    /// A list nobody signed, for a test.
    pub fn unsigned(issued: u64, entries: serde_json::Value) -> Self {
        let list = serde_json::json!({ "issued": issued, "entries": entries }).to_string();
        let raw = serde_json::json!({ "list": list, "key": "", "signature": "" }).to_string();
        Self::read_with(&raw, |_, _, _| Ok(())).expect("a well-formed list")
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use aws_lc_rs::signature::{KeyPair, ML_DSA_87, ML_DSA_87_SIGNING, PqdsaKeyPair, UnparsedPublicKey};
    use base64::Engine as _;
    use base64::engine::general_purpose::STANDARD;
    use serde_json::json;

    #[test]
    fn an_entry_means_an_id_a_key_or_both_and_the_versions_it_names() {
        let list = Revocations::unsigned(1, json!([
            { "id": "acme.notes", "versions": ["1.0.0", "1.0.1"], "reason": { "en": "Leaks", "zh": "泄露" } },
            { "publisherKey": "mldsa87:aa", "reason": "Stolen key" },
            { "id": "else.one", "publisherKey": "mldsa87:bb", "reason": "Both" },
            { "reason": "Names nothing, so means nothing" },
        ]));
        let find = |id, version, key| list.find(id, version, key).map(|e| e.reason_for("zh-CN"));
        assert_eq!(find("acme.notes", "1.0.1", None).as_deref(), Some("泄露"));
        assert_eq!(find("acme.notes", "1.0.2", None), None);
        assert_eq!(find("any.thing", "9.0.0", Some("mldsa87:aa")).as_deref(), Some("Stolen key"));
        assert_eq!(find("else.one", "1.0.0", Some("mldsa87:bb")).as_deref(), Some("Both"));
        assert_eq!(find("else.one", "1.0.0", None), None);
    }

    #[test]
    fn a_list_has_to_be_signed_and_newer() {
        let pair = PqdsaKeyPair::generate(&ML_DSA_87_SIGNING).unwrap();
        let verify = |key: &str, digest: &[u8], signature: &str| {
            assert_eq!(key, "test");
            let signature = STANDARD.decode(signature).map_err(|_| "badSignature")?;
            UnparsedPublicKey::new(&ML_DSA_87, pair.public_key().as_ref()).verify(digest, &signature).map_err(|_| "badSignature")
        };
        let signed = |list: &str, over: &str| {
            let mut signature = vec![0; ML_DSA_87_SIGNING.signature_len()];
            pair.sign(&Sha256::digest(over), &mut signature).unwrap();
            json!({ "list": list, "key": "test", "signature": STANDARD.encode(signature) }).to_string()
        };
        let (old, new) = (r#"{"issued":1,"entries":[]}"#, r#"{"issued":2,"entries":[]}"#);
        let read = |raw: &str| Revocations::read_with(raw, verify);
        let first = read(&signed(old, &format!("{DOMAIN}{old}"))).unwrap();
        let second = read(&signed(new, &format!("{DOMAIN}{new}"))).unwrap();
        assert!(first.is_older_than(&second) && !second.is_older_than(&first) && !second.is_older_than(&second));
        assert!(Revocations::default().is_older_than(&first));

        // Signed for something else, for another list, by nobody known.
        assert_eq!(read(&signed(old, old)).unwrap_err(), "badSignature");
        assert_eq!(read(&signed(new, &format!("{DOMAIN}{old}"))).unwrap_err(), "badSignature");
        assert_eq!(Revocations::read(&signed(old, &format!("{DOMAIN}{old}"))).unwrap_err(), "badSignature");
        assert_eq!(read("[]").unwrap_err(), "malformed");
    }
}
