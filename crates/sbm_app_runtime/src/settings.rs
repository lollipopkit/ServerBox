//! Settings a plugin declares (`settings` in `manifest.json`): the host draws
//! the form, checks what is entered and keeps it; the plugin reads it through
//! `sbm:app/settings`. A secret is kept apart from the rest, where the host
//! keeps its own.

use std::collections::BTreeSet;

use serde::{Deserialize, Serialize};
use serde_json::{Value, json};

use crate::package::{localized_text, valid_localized};

const MAX_SETTINGS: usize = 32;
const MAX_KEY_BYTES: usize = 32;
const MAX_OPTIONS: usize = 64;
const MAX_TITLE: usize = 64;
const MAX_DESCRIPTION: usize = 300;
/// The longest text or secret kept, whatever `maxLength` says.
pub const MAX_TEXT_CHARS: u32 = 4096;

/// One setting of a plugin.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct SettingDef {
    pub key: String,
    /// Plain text, or texts by locale.
    pub title: Value,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub description: Option<Value>,
    /// The form is not saved while it is empty.
    #[serde(default, skip_serializing_if = "std::ops::Not::not")]
    pub required: bool,
    #[serde(flatten)]
    pub kind: SettingKind,
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(tag = "type", rename_all = "lowercase", rename_all_fields = "camelCase")]
pub enum SettingKind {
    String {
        #[serde(default, skip_serializing_if = "Option::is_none")]
        default: Option<String>,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        max_length: Option<u32>,
    },
    Number {
        #[serde(default, skip_serializing_if = "Option::is_none")]
        default: Option<f64>,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        min: Option<f64>,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        max: Option<f64>,
        #[serde(default, skip_serializing_if = "std::ops::Not::not")]
        integer: bool,
    },
    Bool {
        #[serde(default)]
        default: bool,
    },
    Select {
        options: Vec<SettingOption>,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        default: Option<String>,
    },
    /// Never sent back to a client, never in a backup.
    Secret {
        #[serde(default, skip_serializing_if = "Option::is_none")]
        max_length: Option<u32>,
    },
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct SettingOption {
    pub value: String,
    pub title: Value,
}

/// What a setting is set to: as JSON, a plain string, number or boolean.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(untagged)]
pub enum SettingValue {
    Flag(bool),
    Number(f64),
    Text(String),
}

/// Why a value was refused.
#[derive(Debug, Clone, Copy, PartialEq, Eq, thiserror::Error, Serialize)]
#[serde(rename_all = "camelCase")]
pub enum SettingError {
    #[error("a value is required")]
    Required,
    #[error("the value is of another type")]
    WrongType,
    #[error("the value is too long")]
    TooLong,
    #[error("the value is out of range")]
    OutOfRange,
    #[error("the value is not a whole number")]
    NotWhole,
    #[error("the value is not one of the options")]
    NotAnOption,
}

impl SettingDef {
    pub fn is_secret(&self) -> bool {
        matches!(self.kind, SettingKind::Secret { .. })
    }

    pub fn title_for(&self, locale: &str) -> String {
        localized_text(&self.title, locale).unwrap_or_else(|| self.key.clone())
    }

    pub fn description_for(&self, locale: &str) -> Option<String> {
        self.description.as_ref().and_then(|d| localized_text(d, locale))
    }

    /// The same with its texts in [locale].
    pub fn localized(mut self, locale: &str) -> Self {
        self.title = self.title_for(locale).into();
        self.description = self.description_for(locale).map(Value::from);
        if let SettingKind::Select { options, .. } = &mut self.kind {
            for option in options {
                option.title = localized_text(&option.title, locale).unwrap_or_else(|| option.value.clone()).into();
            }
        }
        self
    }

    /// [value] as this setting takes it. An empty text and null are none, for the
    /// default to stand: refused when a value is required and there is none.
    pub fn check(&self, value: &Value) -> Result<Option<SettingValue>, SettingError> {
        if value.is_null() || value.as_str() == Some("") {
            let missing = self.required && self.default_value().is_none();
            return if missing { Err(SettingError::Required) } else { Ok(None) };
        }
        let text = |max: Option<u32>| {
            let text = value.as_str().ok_or(SettingError::WrongType)?;
            let max = max.unwrap_or(MAX_TEXT_CHARS).min(MAX_TEXT_CHARS);
            if text.chars().count() > max as usize {
                return Err(SettingError::TooLong);
            }
            Ok(Some(SettingValue::Text(text.to_string())))
        };
        match &self.kind {
            SettingKind::String { max_length, .. } | SettingKind::Secret { max_length } => text(*max_length),
            SettingKind::Bool { .. } => {
                value.as_bool().map(|b| Some(SettingValue::Flag(b))).ok_or(SettingError::WrongType)
            }
            SettingKind::Number { min, max, integer, .. } => {
                let n = value.as_f64().filter(|n| n.is_finite()).ok_or(SettingError::WrongType)?;
                if min.is_some_and(|min| n < min) || max.is_some_and(|max| n > max) {
                    return Err(SettingError::OutOfRange);
                }
                if *integer && n.fract() != 0.0 {
                    return Err(SettingError::NotWhole);
                }
                Ok(Some(SettingValue::Number(n)))
            }
            SettingKind::Select { options, .. } => {
                let picked = value.as_str().ok_or(SettingError::WrongType)?;
                if !options.iter().any(|o| o.value == picked) {
                    return Err(SettingError::NotAnOption);
                }
                Ok(Some(SettingValue::Text(picked.to_string())))
            }
        }
    }

    pub fn default_value(&self) -> Option<SettingValue> {
        match &self.kind {
            SettingKind::String { default, .. } | SettingKind::Select { default, .. } => {
                default.clone().filter(|d| !d.is_empty()).map(SettingValue::Text)
            }
            SettingKind::Number { default, .. } => default.map(SettingValue::Number),
            SettingKind::Bool { default } => Some(SettingValue::Flag(*default)),
            SettingKind::Secret { .. } => None,
        }
    }

    /// What the plugin is given: what was [stored] while this version of the
    /// plugin still takes it, else the default.
    pub fn effective(&self, stored: Option<&Value>) -> Option<SettingValue> {
        stored.and_then(|v| self.check(v).ok().flatten()).or_else(|| self.default_value())
    }

    /// What it takes, as a JSON schema's property: for an agent, in English.
    pub fn schema(&self) -> Value {
        let json_num = |n: f64, integer: bool| -> Value {
            if integer && n.is_finite() && n.fract() == 0.0 && n.abs() <= 9_007_199_254_740_992.0 {
                json!(n as i64)
            } else {
                json!(n)
            }
        };
        let mut schema = match &self.kind {
            SettingKind::String { max_length, .. } | SettingKind::Secret { max_length } => {
                json!({ "type": "string", "maxLength": max_length.unwrap_or(MAX_TEXT_CHARS) })
            }
            SettingKind::Number { min, max, integer, .. } => {
                let mut schema = json!({ "type": if *integer { "integer" } else { "number" } });
                for (key, bound) in [("minimum", min), ("maximum", max)] {
                    if let Some(bound) = bound {
                        schema[key] = json_num(*bound, *integer);
                    }
                }
                schema
            }
            SettingKind::Bool { .. } => json!({ "type": "boolean" }),
            SettingKind::Select { options, .. } => {
                json!({ "type": "string", "enum": options.iter().map(|o| &o.value).collect::<Vec<_>>() })
            }
        };
        let title = self.title_for("en");
        schema["description"] = json!(match self.description_for("en") {
            Some(description) => format!("{title}. {description}"),
            None => title,
        });
        if let Some(default) = self.default_value() {
            schema["default"] = match (&self.kind, default) {
                (SettingKind::Number { integer: true, .. }, SettingValue::Number(n)) => json_num(n, true),
                (_, other) => json!(other),
            };
        }
        schema
    }

    fn validate(&self) -> Result<(), String> {
        let key = self.key.as_bytes();
        let valid_key = key.first().is_some_and(u8::is_ascii_lowercase)
            && key.len() <= MAX_KEY_BYTES
            && key.iter().all(|b| b.is_ascii_alphanumeric() || *b == b'_');
        if !valid_key {
            return Err(format!("invalid key `{}`", self.key));
        }
        let at = |what: &str| Err(format!("`{}`: {what}", self.key));
        if !valid_localized(&self.title, MAX_TITLE) {
            return at("invalid title");
        }
        if self.description.as_ref().is_some_and(|d| !valid_localized(d, MAX_DESCRIPTION)) {
            return at("invalid description");
        }
        match &self.kind {
            SettingKind::String { max_length, .. } | SettingKind::Secret { max_length } => {
                if max_length.is_some_and(|n| n == 0 || n > MAX_TEXT_CHARS) {
                    return at("invalid maxLength");
                }
            }
            SettingKind::Number { min, max, .. } => {
                if [min, max].into_iter().flatten().any(|n| !n.is_finite())
                    || min.zip(*max).is_some_and(|(min, max)| min > max)
                {
                    return at("invalid range");
                }
            }
            SettingKind::Select { options, .. } => {
                let mut seen = BTreeSet::new();
                let valid = (1..=MAX_OPTIONS).contains(&options.len())
                    && options.iter().all(|o| {
                        (1..=64).contains(&o.value.len())
                            && !o.value.chars().any(char::is_control)
                            && valid_localized(&o.title, MAX_TITLE)
                            && seen.insert(o.value.as_str())
                    });
                if !valid {
                    return at("invalid options");
                }
            }
            SettingKind::Bool { .. } => {}
        }
        let default = self.default_value().map(|d| serde_json::to_value(d).unwrap_or(Value::Null));
        if default.is_some_and(|d| self.check(&d).is_err()) {
            return at("invalid default");
        }
        Ok(())
    }
}

/// Validates a manifest's `settings`.
pub fn validate_settings(settings: &[SettingDef]) -> Result<(), String> {
    if settings.len() > MAX_SETTINGS {
        return Err("too many settings".into());
    }
    let mut seen = BTreeSet::new();
    for def in settings {
        def.validate().map_err(|e| format!("settings: {e}"))?;
        if !seen.insert(def.key.as_str()) {
            return Err(format!("settings: duplicate key `{}`", def.key));
        }
    }
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;

    fn def(v: Value) -> SettingDef {
        let mut v = v;
        v["title"] = json!("T");
        v["key"] = json!("k");
        serde_json::from_value(v).unwrap()
    }

    #[test]
    fn a_value_is_taken_as_its_setting_says() {
        use SettingError::*;
        let text = |t: &str| Ok(Some(SettingValue::Text(t.into())));
        let cases = [
            (json!({"type": "string"}), json!("a"), text("a")),
            (json!({"type": "string"}), json!(""), Ok(None)),
            (json!({"type": "string", "required": true}), json!(""), Err(Required)),
            (json!({"type": "string", "required": true, "default": "a"}), json!(""), Ok(None)),
            (json!({"type": "secret", "required": true}), json!(null), Err(Required)),
            (json!({"type": "number"}), json!(null), Ok(None)),
            (json!({"type": "number", "required": true}), json!(null), Err(Required)),
            (json!({"type": "string"}), json!(1), Err(WrongType)),
            (json!({"type": "string", "maxLength": 2}), json!("äöü"), Err(TooLong)),
            (json!({"type": "string", "maxLength": 3}), json!("äöü"), text("äöü")),
            (json!({"type": "secret"}), json!("s"), text("s")),
            (json!({"type": "bool"}), json!(true), Ok(Some(SettingValue::Flag(true)))),
            (json!({"type": "bool"}), json!("true"), Err(WrongType)),
            (json!({"type": "number", "min": 1, "max": 5}), json!(5), Ok(Some(SettingValue::Number(5.0)))),
            (json!({"type": "number", "min": 1, "max": 5}), json!(5.5), Err(OutOfRange)),
            (json!({"type": "number", "integer": true}), json!(1.5), Err(NotWhole)),
            (json!({"type": "number"}), json!("1"), Err(WrongType)),
            (json!({"type": "select", "options": [{"value": "a", "title": "A"}]}), json!("a"), text("a")),
            (json!({"type": "select", "options": [{"value": "a", "title": "A"}]}), json!("b"), Err(NotAnOption)),
        ];
        for (setting, value, expected) in cases {
            assert_eq!(def(setting.clone()).check(&value), expected, "{setting} {value}");
        }
    }

    #[test]
    fn what_an_update_no_longer_takes_is_its_default_again() {
        let interval = def(json!({"type": "number", "default": 10, "max": 60}));
        assert_eq!(interval.effective(None), Some(SettingValue::Number(10.0)));
        assert_eq!(interval.effective(Some(&json!(30))), Some(SettingValue::Number(30.0)));
        assert_eq!(interval.effective(Some(&json!(90))), Some(SettingValue::Number(10.0)));
        assert_eq!(def(json!({"type": "secret"})).effective(None), None);
        assert_eq!(def(json!({"type": "bool"})).effective(None), Some(SettingValue::Flag(false)));
    }

    #[test]
    fn a_declaration_that_makes_no_sense_is_refused() {
        let one = |v: Value| validate_settings(&[def(v)]);
        assert_eq!(one(json!({"type": "string", "default": "x"})), Ok(()));
        for bad in [
            json!({"type": "string", "maxLength": 0}),
            json!({"type": "string", "maxLength": 1, "default": "xx"}),
            json!({"type": "number", "min": 5, "max": 1}),
            json!({"type": "number", "integer": true, "default": 1.5}),
            json!({"type": "select", "options": []}),
            json!({"type": "select", "options": [{"value": "a", "title": "A"}], "default": "b"}),
            json!({"type": "select", "options": [{"value": "a", "title": "A"}, {"value": "a", "title": "B"}]}),
        ] {
            assert!(one(bad.clone()).is_err(), "{bad}");
        }
        let mut twice = vec![def(json!({"type": "bool"})), def(json!({"type": "bool"}))];
        assert!(validate_settings(&twice).is_err());
        twice[1].key = "K".into();
        assert!(validate_settings(&twice).is_err());
        twice[1].key = "other".into();
        assert_eq!(validate_settings(&twice), Ok(()));
    }

    #[test]
    fn a_declaration_reads_back_as_it_was_written() {
        let raw = json!([
            {"key": "a", "title": {"en": "A"}, "type": "string", "maxLength": 5},
            {"key": "b", "title": "B", "type": "secret", "required": true},
        ]);
        let defs: Vec<SettingDef> = serde_json::from_value(raw.clone()).unwrap();
        assert_eq!(serde_json::to_value(&defs).unwrap(), raw);
    }
}
