//! One list of hook events: the WIT every plugin is built against, the kinds
//! both hosts know them by, and the tables their authors read.

use std::path::PathBuf;

use sbm_app_runtime::guards::GuardKind;
use sbm_app_runtime::hooks::{EVENTS_PERMISSION, HookKind};
use wit_parser::{Resolve, TypeDefKind, TypeId};

fn repo(path: &str) -> String {
    std::fs::read_to_string(PathBuf::from(env!("CARGO_MANIFEST_DIR")).join("../..").join(path)).unwrap()
}

fn known() -> Vec<&'static str> {
    HookKind::ALL.iter().map(|k| k.wit_name()).collect()
}

#[test]
fn the_contract_names_the_kinds_the_hosts_know() {
    let mut resolve = Resolve::default();
    let package = resolve.push_str("app.wit", &repo("crates/sbm_app_runtime/wit/app.wit")).unwrap();
    let hooks = resolve.packages[package].interfaces["hooks"];
    let named = |name: &str| -> TypeId { resolve.interfaces[hooks].types[name] };

    let TypeDefKind::Enum(kinds) = &resolve.types[named("hook-kind")].kind else { panic!("hook-kind is an enum") };
    assert_eq!(kinds.cases.iter().map(|c| c.name.as_str()).collect::<Vec<_>>(), known());

    // The same names, so one stands for the other.
    let TypeDefKind::Variant(events) = &resolve.types[named("hook-event")].kind else { panic!("hook-event is a variant") };
    assert_eq!(events.cases.iter().map(|c| c.name.as_str()).collect::<Vec<_>>(), known());
}

#[test]
fn the_contract_names_the_actions_the_hosts_ask_about() {
    let mut resolve = Resolve::default();
    let package = resolve.push_str("app.wit", &repo("crates/sbm_app_runtime/wit/app.wit")).unwrap();
    let guards = resolve.packages[package].interfaces["guards"];
    let TypeDefKind::Variant(actions) = &resolve.types[resolve.interfaces[guards].types["guarded-action"]].kind else {
        panic!("guarded-action is a variant")
    };
    for doc in ["docs/src/content/docs/development/plugins.md", "docs/src/content/docs/zh/development/plugins.md"] {
        let text = repo(doc);
        for action in &actions.cases {
            assert!(serde_json::from_value::<GuardKind>(action.name.clone().into()).is_ok(), "{}", action.name);
            assert!(text.contains(&format!("\n| `{}` | ", action.name)), "{doc}: no row for {}", action.name);
        }
    }
}

#[test]
fn every_kind_is_documented_with_the_permission_it_needs() {
    for doc in ["docs/src/content/docs/development/plugins.md", "docs/src/content/docs/zh/development/plugins.md"] {
        let text = repo(doc);
        for kind in HookKind::ALL {
            let name = format!("`{}`", kind.wit_name());
            let row = text.lines().find_map(|line| {
                let event = line.strip_prefix("| ")?.split(" | ").next()?;
                event.contains(&name).then_some(event)
            });
            let row = row.unwrap_or_else(|| panic!("{doc}: no row for {name}"));
            assert_eq!(row.ends_with('*'), kind.permission() == Some(EVENTS_PERMISSION), "{doc}: {row}");
        }
    }
}
