//! Package signature verification (`SIGNATURE` in `.fsba` packages).
//!
//! `SIGNATURE` is `{ "key": "<id>", "signature": "<base64>" }`, a FIPS 204
//! ML-DSA-87 signature over the SHA-256 of the sorted `<sha256>  <path>\n`
//! listing of every other file in the package.

use std::collections::BTreeMap;

use aws_lc_rs::signature::{ML_DSA_87, UnparsedPublicKey};
use base64::Engine as _;
use serde::Deserialize;
use sha2::{Digest, Sha256};

pub const SIGNATURE_FILE: &str = "SIGNATURE";

/// Upper bound on raw `SIGNATURE` JSON bytes (~6.2 KiB for ML-DSA-87).
const MAX_SIGNATURE_FILE_BYTES: usize = 16 * 1024;

/// Active first-party ML-DSA-87 (FIPS 204) public keys trusted for
/// `serverbox.*` packages (base64-encoded 2,592-byte raw public keys).
pub const FIRST_PARTY_KEYS: &[(&str, &str)] = &[(
    "serverbox-plugin-mldsa87-2026",
    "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",
)];

// TODO(remove-after-v0.7): retired Ed25519 key ID kept solely so existing
// installs from monitor-v0.5.1 auto-rotate one-way onto ML-DSA-87 packages.
// Packages signed by retired keys are no longer verified as first-party.
pub const RETIRED_FIRST_PARTY_KEYS: &[&str] = &["serverbox-2026"];

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct Signature {
    key: String,
    signature: String,
}

/// Whether [key_id] is an active first-party signing key.
pub fn is_first_party_key(key_id: &str) -> bool {
    FIRST_PARTY_KEYS.iter().any(|(id, _)| *id == key_id)
}

/// Whether [key_id] is a retired first-party key eligible for one-way rotation.
pub fn is_retired_first_party_key(key_id: &str) -> bool {
    RETIRED_FIRST_PARTY_KEYS.contains(&key_id)
}

/// Whether a package signed by [replacement] may replace an installed package
/// originally signed by [installed].
///
/// Permits same-key updates, one-way `unsigned -> signed` upgrades, and
/// one-way rotation from a retired first-party key to an active first-party
/// key.
pub fn replaces(installed: Option<&str>, replacement: Option<&str>) -> bool {
    match installed {
        None => true,
        Some(prev) if is_retired_first_party_key(prev) => {
            replacement.is_some_and(is_first_party_key)
        }
        Some(prev) => replacement == Some(prev),
    }
}

/// Canonical listing covered by a package signature.
pub fn listing(files: &BTreeMap<String, Vec<u8>>) -> String {
    files
        .iter()
        .filter(|(p, _)| p.as_str() != SIGNATURE_FILE)
        .map(|(path, bytes)| format!("{}  {path}\n", hex::encode(Sha256::digest(bytes))))
        .collect()
}

/// Verifies `SIGNATURE` against [files].
///
/// Returns `Ok(Some(key_id))` for a valid first-party signature, `Ok(None)`
/// for unsigned packages or unknown/retired keys, and `Err("badSignature")` for
/// malformed or invalid first-party signatures.
pub fn signer(files: &BTreeMap<String, Vec<u8>>) -> Result<Option<&'static str>, &'static str> {
    let Some(raw) = files.get(SIGNATURE_FILE) else { return Ok(None) };
    if raw.len() > MAX_SIGNATURE_FILE_BYTES {
        return Err("badSignature");
    }
    let sig: Signature = serde_json::from_slice(raw).map_err(|_| "badSignature")?;
    let Some((id, key)) = FIRST_PARTY_KEYS.iter().find(|(id, _)| *id == sig.key) else { return Ok(None) };
    let engine = base64::engine::general_purpose::STANDARD;
    let key = engine.decode(key).map_err(|_| "badSignature")?;
    let signature = engine.decode(sig.signature.trim()).map_err(|_| "badSignature")?;
    let digest = Sha256::digest(listing(files).as_bytes());
    UnparsedPublicKey::new(&ML_DSA_87, key).verify(&digest, &signature).map_err(|_| "badSignature")?;
    Ok(Some(id))
}

#[cfg(test)]
mod tests {
    use super::*;

    const TEST_KEY_ID: &str = "serverbox-plugin-mldsa87-2026";
    const TEST_VALID_SIG_B64: &str = "RTtgXc7Npt0iMOi+tv4HewukVTaYtEcS5bh5oCy936O5/JkvEahMXgqu9xsiIxJ20ulV0XwPhoyKZhpy3f6oTFosG9hBvicn5kAWUurTDIaxHym1Fg0Gtej7i2b5CQEvzOTwzt+9B3Gx0ekXEuN2Qea8y2y1qDJdXAdE4wszc3+XA2crQBEr8qkp/MnpIbHOCLIkxEOpnJpM26Hyll9c48algv9fJUFushOPL/q1J2S1eITfnecZddh9ruc654NWzL9bxFp8zkrh6V1xe/bkQHeaBXVskH7pnYeXrHGQsnjsOpdu/cHae9DuDC57EzDBpGQhAhGHOvD9fmC8QIY3IEpHC9xBvh2YLo/9eP8kDld0Y2OeBNzfNllxSNMbP/UV+sFgVnX9rOAbXvzqXzPWh0Mcv699wO8Mo8FFuZPTAn5CJrsl5Iq5j3samj0ZMtFdOc7WKnCDsBfPVZLw7JVoOt4PaGw6dnZorJfvY3IlO62nCyEq/HseIkaKJZ+bysjatRacnjN/duexqXHv7RqC09aD5IrdBpmwCwOaQ6x1qhQHKnosjaFxoDHldhpw/Fu+UgESoM3OFdGLgjs14jW+xIyWIblU8s2YMXOkZtXCbiPSirfbiHxv35SkLXnn3hEu+kV1ClMHr20E0Tm2/+IWGPcXdsEPmmRlAbrfT+US7fV3r+bO6wAcGEuQh9vSOqIfyZPzRO9QIA/s7WTcJ0WD1oV0tZI+yXM99PWN2IPAYV0x/nxyeBvit+JRoJmi1VPn3qRpp8BRXF+a4B0JWXXV0gCg0nG2lHC8Ebo+xtXd4ZI7KzLq5SMdcoY33fwV9DmDFx8xttrLu2FxbAFYAV4XL164Sm4bF00WlgdEz0abbNVzaRhpnNSa2SwJxUQU0nTpcbvXeRAjFoDeY9ETUSY7KCS9mN2aMKKy7x2Tgyl/Pkj/EUIg6iDVSc7WchRfUQ2nyazmdntdn+MXIlE4x2RiGp22gWYxRUdX0Q4SmNjGV+RQjWS6HpU02tz3XFHfLG0bfSh4wy8sILRAJSxsjbnRVUNKMmzxEnHV7333hIB9KWpoUkwuBoy3t/t6GBGhr8hAJRPeppB043SFBHb6xuo5Rf7ltHxZyxbaNJQIBV3Rrf3kaCpXOtfWydbvBIPzgpr/ZFq2HMX1PqcgzkRjJWeZVl922Q+7Hd6rO2mfJuiJNRyzcYrywOM7l5sGgRdQ6JZnqNuSMjWxIkey/NBZseezbKXAg46ERrMV9Ewj/bEqahNIhLqL6K5ctLewO2A9IVBOSt9b/cX536bGiWHSxk7AfKyYgS/sKBGUO/ttH6+/CnSdkj6/B45tqzWQDWT5NPRsIlyp19nClj7YBN+eXaTTTOp8LQGUYU3SPr6HNO5BH6PsRVvq3Va3Wq7VNtMwekVmW4i1ly71akB7ZeuYt60BReYAtEjhIXv/xn+EWmlJ/sHsY5bmlFW8U5OIMLHZvY8Ap2DT3CRc5h6m46I+l5XeLkD2h1YgWNdylilz/HDoCXBCpzorrelGZ8krUsKuiM/biR7otfX+Ef5IgmyP9QyPcZku6Guwx5fsRVPasgagHuTVbmYVKyWi3TUOSBfwKXpjlcWuw/+6g7J3DsE6aWhLta6gi6AleYmxtxVG7TwsEBGhit5u/I8w3ChGU+iyQBAs+N4cu79hi46N5qGqypOu1/ByOe3bULytnCUs6ygZhyWudgl/8qq7AUb4R7a574k9xOByM9xRRKGk7EaDyoIvBky3tSn8HvAqtRqAd+ZtLjIjf8XTSJa/po5iIInDnl1KYeITvaQGaFNWfg18CIJhtab/WDVSLnT7ljAIp8/PGMq+i3fLJ6lWsqGDQ526Xv4V+G9gehXM604BT1+kPy6IRkgc6Rv5dsHyJeG/xuuclbv/+HvIBk4o6VBgWjfVURbO0g69mCB2dFQgLtLmikX/PxwJtV4YMp89y/vTTqvc/zZBGg6MIanGnuYwczeK7G2kZ/JbUMyUGqjG1/j2hO/bc6QU4/oxS+t6qQT11ynVG/DNz2Z1jx0dwVMJlhvqa/bkCdBOCTAIX/ijMKwTo8un3QdLLrrOvp8b20UwogjnCa+OQtGzq9sMSHbtm+hEtM9hSrjQPw7JFi+3bMTXT5gz3ltRJeALU54ZQNX2Z3/sDoX94ts49NGaFk8Teb3IbGQSsKXbK8YjXD8wAU4tSM3SOwRlXPRpQTCqrOEHVtN7/sYahMEu7SPSpxHAe48Ku3v92iYx3DlFGk28HLY9Z1kkUFezG12oOkZdxowvekTcMrOrFYWI6tNeDJd7Y87FZQhDIesId587INSPsZNMfSkuYD2UG17TSujq94uI2oTlnReeu3KTFjguRqbkIftfOuE9PbYv8AVW6Hc2tgPid2fW213nsqx+sDb0YlFgdjPBiReC6Qec1y0MP6NGR7jxfFZ9fZlBvOCkCo5Zf7LHO/DZ+GlB4nPv6YhwIGD6WsaNX+K9yGodyPv7CfNYIPPeDR699mV+2NBpZruHf4JtVoDGIRm4j7jxk7Z9jx0881uKeS2EdJMnaEZe3sXfGSglrjU1d7zjMLoctvX4R3Jn0GWurrolJQ1eolqO2P/wkz0JAonewAEcGnpHofDgbi2RkpVXchVZrQILPWHbAWSC/bFqyk0rDriJj8QfaTjUPCMqnRSSGqaJVAzaoBI7N3A7oTK68w5VCJn6ilssy+Qo21BeHd2P7e8xUsCs66iL1N5aHKrNCE21y9BK4c8DB0U/zmazCewhL2UsGNz6f7dc3beJbtLE4XKrBYMm6SvbM0Pkp5FgeKS6uwkZF5XA8kL10HrqDvKD8Mm6AZBMXFt0JJX490JHC4O51pNFVNIZCBjLZPmrn/esvKiUhhYv37XgB33P/gn5Ry/OlVOEv+LRXur2r8J/slBTQe2dqD2WWD8cUM13cWb5Pylj6BtGGdgF+LGzE/I0COVs4TUafSWkHLhL1T0VdZ1JSndnE2EXepuWdbExxujyXi6ovEuGIBj/r//n0xVxCbm+nnVkjy48hxxcos3Y/gluan2LZ+w/NsXn2917kI+mOHbChLtzGZUeAVko6Sc4HDocfdghQr3cN4ypzZFI7prg3vBKuBEdFwYoA7UKkTwn5UvrJvh5KyTWOuFTZTcoHeEvbkzMfK99cBFZQAsS7JLwL+L/devNCztRhGdBZwRMV1dZFIbC1jc+qc55QNkaoe6skTTzL02EWbU+j4BYTxGFq2W95k00gSjTLcCKNhcDq2vfIMBOIH6CxCmAixrYifJB+GuOKTAIH15HFOsepgAr580Sxv718fHAMohjE3z3pBwYQriUuOnOUpJhiCmYQXukbyIWlT6dBcLbGcjzoFMAj8sHIMlzLcrNqqbR8Mkrg98L6SwR2XsC4hLhXJbub5RY5oec27gRU7VxIK5m1jEFBmllPRK9Q0l+zsKz+yWICXYFiezy5vSpcfpZVJ29HYZxUxEUHGVdYigkhbNu5sovVoFi744mztExLHR7jujV25H1D2uRukEIlPw3zQK3TsiVQ5tWtoFLjbdtyRLy0sFARckJm8HGp7xYj3g5bOdYRnbW1b5guse0JYLdYUAz+cVSBt16301ZIOj3AYwALYDl9t1dHV7y+EdQouSWDvY9ZQ80lLlESNgsT8RdnacV9B96d4IY+vhmdb0Bgro7vxNL5YrAZwQ+ZUA4OrHemLHxcj7wkUMgi2dOdbAWzG6tRDz1SSDhImCwDKP+g/bnialNKQRsgl7WG6WwTzo4GQAkkVbqEDdnWyOIqsLZnkbEA5rldnf2X/uuhl2aZ4eKiiaQS30/Yyp8Ou52qhOukVpJRy8OvE+MRzli+CTY+GCazs1Q8CYMkLRt2QT83tgkaB2lSj2qYgYrGODLXtepD5pLECPsy41FUpGaESyIZH0I6GnLBTL+69IgmASDARIItv/rohb5EhwH8s2qCNSjDoxLlKcNRT1eSQOmPJJ6txSe4nVxD7+lD57Wm4dwwPALx98wfHqeZdygKQMPizGZgrujZT6fvxfYNBomSZBmah1DEVLs/TiGEc27sNgkaxiDllwB59xblEAlCBGHV1IoYO4z5JTQRfLJ3LZwdQ9e4dC29yz1vJFYadH6yxj29WTnNcOrVRmuK3JD9izX/g99yfuCc2fskx5ZpXho53Zwoxza4I0m31wUAJCJvThhgg8EZJJbIhQvOGlZBIPi+vVAbjthQYPtHJkCFXIxZP3IIPVqy4x0Tzfgh2Qa1tpFVlc9BJHzw2/fqeMkNudUdWgbFx4ADWZ1JbQtSkDgtH8lKIL5vfjPkcj9ACBXh19bqkzWrk6RrB39tgooCsVBSxY/wK+Ru666+0hjhXQrBljZzqwkA7VpovH1HSptJkxIwwhOK544Uq5HMs+X8T4vjPNxdqMbrKAvqqtagYmvbZsmwKECekUl3jCJEWocyjHSBImmZdqdbGD276usswoG/LcVEmj7gaeY3FB5zkD38IKDDU/Hv5waW3YdGlTL051ZxXgoCQdWH8b2KGdL1rh50HbobxNRWyyI49mQOZsN7SuzVlZpNoi1wJ6PQpDEZ7d5tye6VQB0u3XTKdxUYMuVCoWunbLw4jChq6mv8IvFknal6u0AJKjhdbKdO9SXiuxuaRB8o9mpi1GkYkq3yv9HDUTRgbBbTg8LfEywJgAQAcIHTGgiZfa3cwQps1usM0yT1PyvypGnOtrA3KbCr2NulyHm57G7pVseLYG4ZjpMY8OvfER0nRtNYOBNoB1MaKxlM0MvoocXv83C9DKYd/1VWRHWEe1PnxtWOmHVMHOqc+LstSaigXKlqeq0CkWZ/M2bACnTO7HrToZQvZurls50UiTLEnmDnCi3/VKW28oVtQlxQxa85D213pYHc+MeIKdFA5qE/lfV1/dQtIm4mI/+WT9+rFxFyybye86Vc3o7YoXxqOaycEQoHMznTNLITPcj3j6P5fWD/eJNHutNi1pjmOupqH5uOwMIx8BKBwiftulxaU9pQfTG++RsKsAGMYtgSYZQa4lJALaROWNnFM40DdYUf6DXvIISp+uFbzAuFWTDO+xsB77tCHtNSuSZJ8YGaiCWisHniTutjXeQuX2sGecD7DQriD5Ue522MGlEHwX+dcbDciiabrbRb5h6EE6CpKOfHbvecRu0EzQ13v1H0V1HR7maz5GCap0crUGtExHos9IX7QMPVWQxzykQLpYEQFldF3q/l/SKkURBmd7qsq/06nZKWNorAw18ourvlqRdI9BoNH/+QswqPT9Ffvk0iH7urJrcBgd7FFsyaCZsZgymOCofjZnIkGjiasKvqPMeLDwlcehLQDXBKE/lJmT53ID+9UEGe5k0nIq/r67xhaubtLESHAoadSHnZmhjJzO6Mv9BzndN30hH61P/2tGQLfxi5PI1kgkQCZMkQUIi14eeXLAxQr0xqjx/LNS5VS0y6kwH9oJ7HBW/K2r8ntFK7RmdChbXKfeEUVwBfA5URUo3Yaz+Y4JJnBH9p9v42xToZS08eYcA3EB8OmUrFFwiO4k2IEP1WQNl4J/u4XqrqfoULfPGn4dULTIdf3llXnu2O/I1tkZ7+GwlrbBO9ThLICZHPWv+UzHQsSHDRPJ3jlwm/66dsjyQGhBtuQary9mO6K/7acG/yP2AYY8uwdplC8Qs+lKQUnqMHeD73nBrZ9TuPMOcAiRbcaXsJZjBhg4oRjo9acnO9gPimjjbooit31OtK7yRgj7ge0w4Blo9WM77jopJnAE+Ky+8mxOFcPTpR/JaM7i4ALssFBWj6DHqqfj+FF18VVU7mYR7/1m9mqiULDIdtueBTUlpRMD8mD3mz6l2NxXBLpyQJ+dX33oV7qPMotW9aAZbtPic/hD52G5+WRiovBsZMG5HpB/tnTKdmMh5J3Lfj0BSxdTMJMqZrqkBDdcVPSfbmoL/OSPEersneA1QfexOBe6gQ4gsI19NmMAj0wjj8tZgd07Te0aXzSA5z5I5d4b1ySJG+vx8nymruuDWl8OJs3Jnc+vwNmx+71exnfgBFKCcDHh+QoCCehTUs1ackZpLSmApgNwCyM9Eq7TuY2Z/g5nE19/5JXaFkdfcISI+Rk+Au9QVSF1fcYOFjZi44OXz+AABLGprcI+es8jP6kpck7jRFUVkZXOSlZae0gAAAAAAAAAEDRMbKTU6RA==";

    #[test]
    fn the_listing_covers_every_file_but_the_signature() {
        let mut files = BTreeMap::new();
        files.insert("ui/index.html".to_string(), b"x".to_vec());
        files.insert("manifest.json".to_string(), b"{}".to_vec());
        files.insert(SIGNATURE_FILE.to_string(), b"{}".to_vec());
        assert_eq!(
            listing(&files),
            "44136fa355b3678a1146ad16f7e8649e94fb4fc21fe77e8310c060f61caaff8a  manifest.json\n\
             2d711642b726b04401627ca9fbac32f5c8530fb1903cc4db02258717921a4881  ui/index.html\n"
        );
    }

    #[test]
    fn a_signature_is_checked_against_the_files() {
        let mut files = BTreeMap::new();
        files.insert("manifest.json".to_string(), b"{}".to_vec());
        assert_eq!(signer(&files), Ok(None));
        files.insert(SIGNATURE_FILE.to_string(), br#"{"key":"someone","signature":"AAAA"}"#.to_vec());
        assert_eq!(signer(&files), Ok(None));
        // Retired Ed25519 key is no longer accepted as first-party.
        files.insert(SIGNATURE_FILE.to_string(), br#"{"key":"serverbox-2026","signature":"AAAA"}"#.to_vec());
        assert_eq!(signer(&files), Ok(None));
        files.insert("ui/index.html".to_string(), b"x".to_vec());
        files.insert(
            SIGNATURE_FILE.to_string(),
            format!(r#"{{"key": "{TEST_KEY_ID}", "signature": "{TEST_VALID_SIG_B64}"}}"#).into_bytes(),
        );
        assert_eq!(signer(&files), Ok(Some(TEST_KEY_ID)));
        files.insert("ui/index.html".to_string(), b"y".to_vec());
        assert_eq!(signer(&files), Err("badSignature"));
        files.remove("ui/index.html");
        files.insert(
            SIGNATURE_FILE.to_string(),
            format!(r#"{{"key":"{TEST_KEY_ID}","signature":"{}"}}"#, "A".repeat(6168) + "==").into_bytes(),
        );
        assert_eq!(signer(&files), Err("badSignature"));
        files.insert(SIGNATURE_FILE.to_string(), b"not json".to_vec());
        assert_eq!(signer(&files), Err("badSignature"));
        files.insert(SIGNATURE_FILE.to_string(), vec![b' '; MAX_SIGNATURE_FILE_BYTES + 1]);
        assert_eq!(signer(&files), Err("badSignature"));
    }

    #[test]
    fn replaces_allows_one_way_rotation_from_retired_first_party_key() {
        assert!(replaces(None, None));
        assert!(replaces(None, Some(TEST_KEY_ID)));
        assert!(replaces(Some(TEST_KEY_ID), Some(TEST_KEY_ID)));
        assert!(replaces(Some("serverbox-2026"), Some(TEST_KEY_ID)));
        assert!(!replaces(Some("serverbox-2026"), Some("serverbox-2026")));
        assert!(!replaces(Some(TEST_KEY_ID), Some("serverbox-2026")));
        assert!(!replaces(Some(TEST_KEY_ID), None));
        assert!(!replaces(Some(TEST_KEY_ID), Some("other-key")));
        assert!(!replaces(Some("serverbox-2026"), None));
        assert!(!replaces(Some("serverbox-2026"), Some("other-key")));
    }
}
