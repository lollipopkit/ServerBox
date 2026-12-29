//! Compile-time TOML localization proc-macros for `sbm_plugin_sdk`.

extern crate proc_macro;

mod l10n;

use proc_macro::{Delimiter, TokenStream, TokenTree};
use std::path::PathBuf;

/// Generates a typed `L10n` struct from a manifest-relative `l10n.toml` catalog.
///
/// Defaults to `"l10n.toml"` when called with no arguments:
/// ```ignore
/// sbm_plugin_sdk::define_l10n!("l10n.toml");
/// ```
#[proc_macro]
pub fn define_l10n(input: TokenStream) -> TokenStream {
    expand(input, false)
}

/// Internal SDK macro that generates `CommonL10n` from `crates/sbm_plugin_sdk/l10n.toml`.
#[proc_macro]
pub fn define_common_l10n(input: TokenStream) -> TokenStream {
    expand(input, true)
}

fn expand(input: TokenStream, is_sdk_common: bool) -> TokenStream {
    match expand_inner(input, is_sdk_common) {
        Ok(code) => code.parse().unwrap_or_else(|e| {
            compile_err(&format!("sbm_plugin_sdk_macros internal token error: {e}"))
        }),
        Err(msg) => compile_err(&msg),
    }
}

fn expand_inner(input: TokenStream, is_sdk_common: bool) -> Result<String, String> {
    let raw_path = parse_optional_string_arg(input)?;
    let rel_path = l10n::normalize_rel_path(&raw_path)?;
    let manifest_dir = std::env::var("CARGO_MANIFEST_DIR")
        .map_err(|_| "CARGO_MANIFEST_DIR is not set during proc-macro expansion".to_owned())?;
    let mut full_path = PathBuf::from(manifest_dir);
    for seg in rel_path.split('/') {
        full_path.push(seg);
    }
    let src = std::fs::read_to_string(&full_path)
        .map_err(|e| format!("failed to read l10n catalog {}: {e}", full_path.display()))?;
    let entries = l10n::parse_catalog(&src, &rel_path)?;
    Ok(l10n::render_items(&rel_path, &entries, is_sdk_common))
}

fn parse_optional_string_arg(input: TokenStream) -> Result<String, String> {
    let mut iter = input.into_iter();
    let Some(mut first) = iter.next() else {
        return Ok("l10n.toml".to_owned());
    };
    if iter.next().is_some() {
        return Err(
            "expected at most one string literal path, e.g. define_l10n!(\"l10n.toml\")".into(),
        );
    }
    // Unwrap invisible `Delimiter::None` groups injected by `macro_rules!` `$expr` forwarding.
    while let TokenTree::Group(g) = first {
        if g.delimiter() != Delimiter::None {
            return Err("expected a string literal path, e.g. define_l10n!(\"l10n.toml\")".into());
        }
        let mut inner = g.stream().into_iter();
        let Some(single) = inner.next() else {
            return Err("expected a string literal path, e.g. define_l10n!(\"l10n.toml\")".into());
        };
        if inner.next().is_some() {
            return Err("expected a string literal path, e.g. define_l10n!(\"l10n.toml\")".into());
        }
        first = single;
    }
    let TokenTree::Literal(lit) = first else {
        return Err("expected a string literal path, e.g. define_l10n!(\"l10n.toml\")".into());
    };
    l10n::parse_rust_str_lit(&lit.to_string())
        .ok_or_else(|| "expected a string literal path, e.g. define_l10n!(\"l10n.toml\")".into())
}

fn compile_err(msg: &str) -> TokenStream {
    format!("::core::compile_error!({});", l10n::rust_string_literal(msg))
        .parse()
        .expect("valid compile_error! tokens")
}
