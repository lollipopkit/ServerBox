//! [`define_settings!`]: `sbm:app/settings` read as the type a setting has.

/// Defines a module that reads the plugin's settings by type, from its generated
/// `sbm::app::settings` and `sbm::app::types::Error`.
///
/// Each answers what is set, else the manifest's default, else none. A setting of
/// another type is `failed-precondition`, a key the manifest does not declare
/// `not-found`: both a mistake in the plugin.
///
/// ```ignore
/// sbm_plugin_sdk::define_settings!(mod config, super::sbm::app::settings, super::sbm::app::types::Error);
///
/// let endpoint = config::text("endpoint")?;
/// let every = config::number("every")?.unwrap_or(60.0);
/// if config::flag("verbose")? { ... }
/// ```
#[macro_export]
macro_rules! define_settings {
    ($vis:vis mod $mod_name:ident, $wit_settings:path, $wit_error:path) => {
        #[allow(dead_code, unreachable_pub)]
        $vis mod $mod_name {
            use $wit_error as WitError;
            use $wit_settings as wit_settings;

            fn other_type<T>(key: &str) -> Result<T, WitError> {
                Err(WitError::FailedPrecondition(format!("setting `{key}` is of another type")))
            }

            /// A `string`, a `select`'s option or a `secret`.
            pub fn text(key: &str) -> Result<Option<String>, WitError> {
                match wit_settings::get(key)? {
                    Some(wit_settings::Value::Text(text)) => Ok(Some(text)),
                    Some(_) => other_type(key),
                    None => Ok(None),
                }
            }

            pub fn number(key: &str) -> Result<Option<f64>, WitError> {
                match wit_settings::get(key)? {
                    Some(wit_settings::Value::Number(number)) => Ok(Some(number)),
                    Some(_) => other_type(key),
                    None => Ok(None),
                }
            }

            /// A `bool` always has a default: false, unless the manifest says.
            pub fn flag(key: &str) -> Result<bool, WitError> {
                match wit_settings::get(key)? {
                    Some(wit_settings::Value::Flag(flag)) => Ok(flag),
                    Some(_) => other_type(key),
                    None => Ok(false),
                }
            }
        }
    };
}

#[cfg(test)]
mod tests {
    /// What `wit_bindgen` generates, as far as the macro reads it.
    mod wit {
        #[derive(Debug, PartialEq)]
        pub enum Error {
            NotFound(String),
            FailedPrecondition(String),
        }

        pub mod settings {
            pub enum Value {
                Text(String),
                Number(f64),
                Flag(bool),
            }

            pub fn get(key: &str) -> Result<Option<Value>, super::Error> {
                match key {
                    "endpoint" => Ok(Some(Value::Text("http://a".into()))),
                    "every" => Ok(Some(Value::Number(5.0))),
                    "verbose" => Ok(Some(Value::Flag(true))),
                    "token" => Ok(None),
                    _ => Err(super::Error::NotFound(key.into())),
                }
            }
        }
    }

    define_settings!(mod config, super::wit::settings, super::wit::Error);

    #[test]
    fn a_setting_is_read_as_its_type() {
        assert_eq!(config::text("endpoint"), Ok(Some("http://a".into())));
        assert_eq!(config::number("every"), Ok(Some(5.0)));
        assert_eq!(config::flag("verbose"), Ok(true));
        assert_eq!(config::text("token"), Ok(None));
        assert!(matches!(config::text("every"), Err(wit::Error::FailedPrecondition(_))));
        assert_eq!(config::flag("typo"), Err(wit::Error::NotFound("typo".into())));
    }
}
