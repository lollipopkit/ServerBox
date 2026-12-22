use std::fmt;
use std::time::Duration;

use base64::Engine;
use base64::engine::general_purpose::{STANDARD, URL_SAFE};
use crypto_secretbox::aead::Aead;
use crypto_secretbox::{Kdf, KeyInit, XSalsa20Poly1305};
use reqwest::header::HeaderMap;
use serde::Deserialize;
use tokio::time::{Instant, sleep, timeout_at};
use url::Url;
use x25519_dalek::{PublicKey, StaticSecret};
use zeroize::{Zeroize, Zeroizing};

use crate::{App, Client, Error};

const TRANSFER: &str = "https://login.cloudflareaccess.org/";
const FED_TRANSFER: &str = "https://login.fed.cloudflareaccess.org/";
/// The service holds a request open itself. This is for when it answers at once.
const POLL_PAUSE: Duration = Duration::from_secs(1);
const MAX_BACKOFF: Duration = Duration::from_secs(5);
const MAX_RETRY_AFTER: Duration = Duration::from_secs(30);
const MAX_CONSECUTIVE_TRANSIENT_5XX: u32 = 5;
const MAX_TRANSFER_BODY: usize = 256 * 1024;

/// What a login yields: a secret.
#[derive(Clone, Deserialize)]
pub struct Tokens {
    /// For [`crate::Auth::Token`].
    pub app_token: String,
}

impl Drop for Tokens {
    fn drop(&mut self) {
        self.app_token.zeroize();
    }
}

impl fmt::Debug for Tokens {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.write_str("Tokens(..)")
    }
}

/// A login waiting for the person to finish it in a browser.
pub struct Login {
    client: Client,
    url: Url,
    poll: Url,
    key: StaticSecret,
}

impl Client {
    /// Starts a login to `app`, protecting `url`. Show [`Login::url`] to the
    /// person, then [`Login::wait`].
    pub fn login(&self, app: &App, url: &Url) -> Result<Login, Error> {
        self.require_secure(url)?;
        // Fresh for each login: the public half is what fetches the token.
        let mut secret = Zeroizing::new([0u8; 32]);
        getrandom::fill(&mut *secret).map_err(Error::Random)?;
        let key = StaticSecret::from(*secret);
        let public = URL_SAFE.encode(PublicKey::from(&key).as_bytes());

        let mut base = url.clone();
        base.set_query(None);
        base.set_fragment(None);
        base.query_pairs_mut()
            .append_pair("aud", &app.aud)
            .append_pair("token", &public);
        let mut login = base.clone();
        login.set_path("cdn-cgi/access/cli");
        login
            .query_pairs_mut()
            .append_pair("redirect_url", base.as_str())
            .append_pair("edge_token_transfer", "true")
            .append_pair("close_interstitial", "true");

        let store = match &self.endpoints.transfer {
            Some(url) => url.clone(),
            None if app
                .auth_domain
                .to_ascii_lowercase()
                .ends_with(".fed.cloudflareaccess.com") =>
            {
                crate::origin(FED_TRANSFER)?
            }
            None => crate::origin(TRANSFER)?,
        };
        let poll = store
            .join(&format!("transfer/{public}"))
            .map_err(|_| Error::Url("bad transfer URL"))?;
        Ok(Login {
            client: self.clone(),
            url: login,
            poll,
            key,
        })
    }
}

impl Login {
    /// Where the person signs in.
    pub fn url(&self) -> &Url {
        &self.url
    }

    /// Waits for the person to sign in. Drop the future to give up.
    ///
    /// A failed request is tried again until the deadline: a phone drops them
    /// while its owner is in the browser.
    pub async fn wait(&self) -> Result<Tokens, Error> {
        let deadline = Instant::now() + self.client.login_timeout;
        timeout_at(deadline, self.poll())
            .await
            .map_err(|_| Error::LoginTimeout)?
    }

    async fn poll(&self) -> Result<Tokens, Error> {
        let mut backoff = POLL_PAUSE;
        let mut transient_5xx: u32 = 0;

        loop {
            let request = self
                .client
                .http
                .get(self.poll.clone())
                .timeout(Duration::from_secs(60));
            match request.send().await {
                Ok(mut response) => {
                    let status = response.status();
                    let code = status.as_u16();
                    match code {
                        200 => {
                            transient_5xx = 0;
                            backoff = POLL_PAUSE;
                            let sender = response
                                .headers()
                                .get("service-public-key")
                                .and_then(|v| v.to_str().ok())
                                .map(str::to_owned);
                            match read_bounded_body(&mut response).await {
                                Ok(Some(body)) if !body.is_empty() => {
                                    return self.open(&body, sender.as_deref());
                                }
                                Ok(Some(_)) => {}
                                Ok(None) => {
                                    return Err(Error::LoginResponse("response too large"));
                                }
                                Err(_) => {
                                    // A body cut short is read again on the next round.
                                }
                            }
                            sleep(POLL_PAUSE).await;
                        }
                        404 => {
                            transient_5xx = 0;
                            backoff = POLL_PAUSE;
                            sleep(POLL_PAUSE).await;
                        }
                        429 => {
                            transient_5xx = 0;
                            let delay = retry_after_delay(response.headers()).unwrap_or(backoff);
                            backoff = next_backoff(backoff);
                            sleep(delay).await;
                        }
                        502..=504 => {
                            transient_5xx += 1;
                            if transient_5xx >= MAX_CONSECUTIVE_TRANSIENT_5XX {
                                return Err(Error::Transfer(code));
                            }
                            let delay = backoff;
                            backoff = next_backoff(backoff);
                            sleep(delay).await;
                        }
                        _ if status.is_server_error() || status.is_client_error() => {
                            return Err(Error::Transfer(code));
                        }
                        _ => {
                            transient_5xx = 0;
                            sleep(POLL_PAUSE).await;
                        }
                    }
                }
                Err(_) => {
                    // Breaks a run of 5xx answers: only consecutive ones end the wait.
                    transient_5xx = 0;
                    let delay = backoff;
                    backoff = next_backoff(backoff);
                    sleep(delay).await;
                }
            }
        }
    }

    /// Opens the NaCl box the transfer service sealed to our key.
    fn open(&self, body: &[u8], sender: Option<&str>) -> Result<Tokens, Error> {
        let sender = sender.ok_or(Error::LoginResponse("no service key"))?;
        let sender: [u8; 32] = URL_SAFE
            .decode(sender)
            .ok()
            .and_then(|k| k.try_into().ok())
            .ok_or(Error::LoginResponse("bad service key"))?;
        let sealed = STANDARD
            .decode(body.trim_ascii())
            .map_err(|_| Error::LoginResponse("not base64"))?;
        let (nonce, cipher) = sealed
            .split_first_chunk::<24>()
            .ok_or(Error::LoginResponse("too short"))?;
        let box_key = derive_nacl_box_key(sender, &self.key)
            .ok_or(Error::LoginResponse("bad service key"))?;
        let plain = Zeroizing::new(
            XSalsa20Poly1305::new(&box_key)
                .decrypt(nonce.into(), cipher)
                .map_err(|_| Error::LoginResponse("cannot decrypt"))?,
        );
        let tokens: Tokens = serde_json::from_slice(&plain)
            .map_err(|_| Error::LoginResponse("unexpected content"))?;
        if tokens.app_token.is_empty() {
            return Err(Error::LoginResponse("no token"));
        }
        Ok(tokens)
    }
}

async fn read_bounded_body(response: &mut reqwest::Response) -> Result<Option<Vec<u8>>, reqwest::Error> {
    let mut body = Vec::new();
    while let Some(chunk) = response.chunk().await? {
        if body.len().saturating_add(chunk.len()) > MAX_TRANSFER_BODY {
            return Ok(None);
        }
        body.extend_from_slice(&chunk);
    }
    Ok(Some(body))
}

fn next_backoff(current: Duration) -> Duration {
    current.saturating_mul(2).min(MAX_BACKOFF)
}

fn derive_nacl_box_key(
    peer_public: [u8; 32],
    secret: &StaticSecret,
) -> Option<Zeroizing<crypto_secretbox::Key>> {
    let shared = secret.diffie_hellman(&PublicKey::from(peer_public));
    if !shared.was_contributory() {
        return None;
    }
    Some(Zeroizing::new(XSalsa20Poly1305::kdf(
        shared.as_bytes().into(),
        &Default::default(),
    )))
}

fn retry_after_delay(headers: &HeaderMap) -> Option<Duration> {
    let secs: u64 = headers.get("retry-after")?.to_str().ok()?.trim().parse().ok()?;
    Some(Duration::from_secs(secs).clamp(POLL_PAUSE, MAX_RETRY_AFTER))
}

#[cfg(test)]
mod tests {
    use super::*;

    /// NaCl `crypto_box` known-answer vector (XSalsa20Poly1305 + X25519 + HSalsa20).
    #[test]
    fn nacl_box_matches_standard_vector() {
        const ALICE_SECRET: [u8; 32] = [
            0x68, 0xf2, 0x08, 0x41, 0x2d, 0x8d, 0xd5, 0xdb, 0x9d, 0x0c, 0x6d, 0x18, 0x51, 0x2e,
            0x86, 0xf0, 0xec, 0x75, 0x66, 0x5a, 0xb8, 0x41, 0x37, 0x2d, 0x57, 0xb0, 0x42, 0xb2,
            0x7e, 0xf8, 0x9d, 0x4c,
        ];
        const ALICE_PUBLIC: [u8; 32] = [
            0xac, 0x3a, 0x70, 0xba, 0x35, 0xdf, 0x3c, 0x3f, 0xae, 0x42, 0x7a, 0x7c, 0x72, 0x02,
            0x1d, 0x68, 0xf2, 0xc1, 0xe0, 0x44, 0x04, 0x0b, 0x75, 0xf1, 0x73, 0x13, 0xc0, 0xc8,
            0xb5, 0xd4, 0x24, 0x1d,
        ];
        const BOB_SECRET: [u8; 32] = [
            0xb5, 0x81, 0xfb, 0x5a, 0xe1, 0x82, 0xa1, 0x6f, 0x60, 0x3f, 0x39, 0x27, 0x0d, 0x4e,
            0x3b, 0x95, 0xbc, 0x00, 0x83, 0x10, 0xb7, 0x27, 0xa1, 0x1d, 0xd4, 0xe7, 0x84, 0xa0,
            0x04, 0x4d, 0x46, 0x1b,
        ];
        const BOB_PUBLIC: [u8; 32] = [
            0xe8, 0x98, 0x0c, 0x86, 0xe0, 0x32, 0xf1, 0xeb, 0x29, 0x75, 0x05, 0x2e, 0x8d, 0x65,
            0xbd, 0xdd, 0x15, 0xc3, 0xb5, 0x96, 0x41, 0x17, 0x4e, 0xc9, 0x67, 0x8a, 0x53, 0x78,
            0x9d, 0x92, 0xc7, 0x54,
        ];
        const NONCE: [u8; 24] = [
            0x69, 0x69, 0x6e, 0xe9, 0x55, 0xb6, 0x2b, 0x73, 0xcd, 0x62, 0xbd, 0xa8, 0x75, 0xfc,
            0x73, 0xd6, 0x82, 0x19, 0xe0, 0x03, 0x6b, 0x7a, 0x0b, 0x37,
        ];
        const PLAINTEXT: &[u8] = &[
            0xbe, 0x07, 0x5f, 0xc5, 0x3c, 0x81, 0xf2, 0xd5, 0xcf, 0x14, 0x13, 0x16, 0xeb, 0xeb,
            0x0c, 0x7b, 0x52, 0x28, 0xc5, 0x2a, 0x4c, 0x62, 0xcb, 0xd4, 0x4b, 0x66, 0x84, 0x9b,
            0x64, 0x24, 0x4f, 0xfc, 0xe5, 0xec, 0xba, 0xaf, 0x33, 0xbd, 0x75, 0x1a, 0x1a, 0xc7,
            0x28, 0xd4, 0x5e, 0x6c, 0x61, 0x29, 0x6c, 0xdc, 0x3c, 0x01, 0x23, 0x35, 0x61, 0xf4,
            0x1d, 0xb6, 0x6c, 0xce, 0x31, 0x4a, 0xdb, 0x31, 0x0e, 0x3b, 0xe8, 0x25, 0x0c, 0x46,
            0xf0, 0x6d, 0xce, 0xea, 0x3a, 0x7f, 0xa1, 0x34, 0x80, 0x57, 0xe2, 0xf6, 0x55, 0x6a,
            0xd6, 0xb1, 0x31, 0x8a, 0x02, 0x4a, 0x83, 0x8f, 0x21, 0xaf, 0x1f, 0xde, 0x04, 0x89,
            0x77, 0xeb, 0x48, 0xf5, 0x9f, 0xfd, 0x49, 0x24, 0xca, 0x1c, 0x60, 0x90, 0x2e, 0x52,
            0xf0, 0xa0, 0x89, 0xbc, 0x76, 0x89, 0x70, 0x40, 0xe0, 0x82, 0xf9, 0x37, 0x76, 0x38,
            0x48, 0x64, 0x5e, 0x07, 0x05,
        ];
        const CIPHERTEXT: &[u8] = &[
            0xc0, 0x3f, 0x27, 0xd1, 0x88, 0xef, 0x65, 0x0c, 0xd1, 0x29, 0x36, 0x91, 0x31, 0x37,
            0xbb, 0x17, 0xed, 0x4c, 0x98, 0xc2, 0x64, 0x89, 0x39, 0xe2, 0xe1, 0xd2, 0xe8, 0x55,
            0x47, 0x0a, 0x7b, 0x8c, 0x63, 0x2c, 0xab, 0xfd, 0x5a, 0xb3, 0xb3, 0xc2, 0xd3, 0x13,
            0xdc, 0x8c, 0x9e, 0xcf, 0x5d, 0xa1, 0x73, 0xe1, 0xf9, 0xc3, 0x18, 0xcd, 0xef, 0x1d,
            0xce, 0xd6, 0xd2, 0x51, 0x9e, 0x69, 0x50, 0x85, 0xe6, 0xb5, 0xc4, 0x01, 0xa2, 0xbd,
            0x53, 0x31, 0x44, 0x29, 0x86, 0xc7, 0x07, 0x6d, 0x41, 0x26, 0x25, 0x49, 0x7c, 0x4c,
            0xb2, 0xfd, 0x94, 0xc6, 0xf1, 0x03, 0x96, 0x10, 0x33, 0xb2, 0xc9, 0x30, 0xd7, 0xe8,
            0x2e, 0x03, 0x41, 0xf2, 0x9d, 0x38, 0x79, 0xbd, 0x6a, 0xb9, 0xd8, 0x81, 0xea, 0x3a,
            0x1f, 0x36, 0x5d, 0x63, 0x4e, 0x65, 0x3c, 0x6e, 0x17, 0x1a, 0xac, 0x7f, 0xc1, 0xe7,
            0x69, 0x34, 0xd2, 0x3b, 0xe6, 0xf0, 0x4a, 0x54, 0x01, 0x08, 0x08, 0xdb, 0xf0, 0xf9,
            0xbd, 0x30, 0xf6, 0x3b, 0x68, 0xd0, 0x26,
        ];

        let alice = StaticSecret::from(ALICE_SECRET);
        let bob = StaticSecret::from(BOB_SECRET);
        assert_eq!(PublicKey::from(&alice).as_bytes(), &ALICE_PUBLIC);
        assert_eq!(PublicKey::from(&bob).as_bytes(), &BOB_PUBLIC);

        let enc_key = derive_nacl_box_key(BOB_PUBLIC, &alice).expect("contributory shared secret");
        let sealed = XSalsa20Poly1305::new(&enc_key)
            .encrypt(&NONCE.into(), PLAINTEXT)
            .unwrap();
        assert_eq!(sealed, CIPHERTEXT);

        let dec_key = derive_nacl_box_key(ALICE_PUBLIC, &bob).expect("contributory shared secret");
        let opened = XSalsa20Poly1305::new(&dec_key)
            .decrypt(&NONCE.into(), CIPHERTEXT)
            .unwrap();
        assert_eq!(opened, PLAINTEXT);
    }

    #[test]
    fn nacl_box_rejects_low_order_peer_keys() {
        let secret = StaticSecret::from([7u8; 32]);
        let mut order_one = [0u8; 32];
        order_one[0] = 1;
        for low_order in [[0u8; 32], order_one] {
            assert!(derive_nacl_box_key(low_order, &secret).is_none());
        }
    }
}
