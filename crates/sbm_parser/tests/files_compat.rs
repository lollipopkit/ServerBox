//! The file browser's shell commands, ported with the app's Dart fixtures
//! (`test/unit/file/shell_file_ops_test.dart`) before the Dart copy went, and
//! run for real against a local `sh` where the Dart suite only read the text.

use sbm_parser::files::*;

fn record(name: &str, perm: &str, kind: &str, size: &str, at: &str) -> String {
    format!("{name}\0{perm}\0{kind}\0{size}\0{at}\0")
}

#[test]
fn reads_back_what_find_printed() {
    let entries = parse_records(&(record("id_rsa", "600", "f", "2602", "1700000000")
        + &record("sshd_config.d", "755", "d", "4096", "1700000001")))
    .unwrap();
    assert_eq!(entries.len(), 2);
    assert_eq!(entries[0].name, "id_rsa");
    assert_eq!(entries[0].kind, FileKind::File);
    assert_eq!(entries[0].size, Some(2602));
    assert_eq!(entries[0].mode, Some(0o600));
    assert_eq!(entries[0].mtime, Some(1_700_000_000));
    assert_eq!(entries[1].kind, FileKind::Dir);
    // Only files carry a size: a directory's is not the size of what is in it.
    assert_eq!(entries[1].size, None);
}

#[test]
fn a_name_with_a_newline_survives() {
    assert_eq!(parse_records(&record("two\nlines", "644", "f", "1", "0")).unwrap()[0].name, "two\nlines");
}

#[test]
fn a_link_is_a_link() {
    assert_eq!(parse_records(&record("cert.pem", "644", "l", "0", "0")).unwrap()[0].kind, FileKind::Link);
}

#[test]
fn an_empty_field_does_not_shift_the_entries_after_it() {
    let entries = parse_records(&(record("vanished", "", "f", "0", "0")
        + &record("after.txt", "644", "f", "99", "1700000000")))
    .unwrap();
    assert_eq!(entries.len(), 2);
    assert_eq!(entries[1].name, "after.txt");
    assert_eq!(entries[1].size, Some(99));
    assert_eq!(entries[1].mode, Some(0o644));
    assert_eq!(entries[0].mode, None);
}

#[test]
fn a_half_written_record_fails() {
    let output = record("whole", "644", "f", "1", "0") + "partial\x00644\x00";
    assert!(parse_records(&output).is_err());
}

#[test]
fn output_that_is_not_the_commands_is_refused() {
    for forged in [
        record("x", "644", "banner", "1", "0"),
        record("x", "rwx", "f", "1", "0"),
        record("x", "644", "f", "huge", "0"),
        record("x", "644", "f", "1", "never"),
        STAT_ABSENT_MARK.to_owned(),
        STAT_DENIED_MARK.to_owned(),
    ] {
        assert!(parse_records(&forged).is_err(), "{forged:?}");
    }
}

#[test]
fn none_of_the_above_is_an_entry_and_nothing_is_empty() {
    assert_eq!(
        parse_records(&record("docker.sock", "660", "u", "0", "1700000000")).unwrap()[0].kind,
        FileKind::Other
    );
    assert!(parse_records("").unwrap().is_empty());
}

#[test]
fn the_commands_quote_and_carry_their_contract() {
    assert!(list_command("/tmp/it's here").starts_with("find '/tmp/it'\\''s here/' "));
    assert!(list_command("/").starts_with("find '/' "));
    let list = list_command("/etc");
    assert!(list.contains("-mindepth 1 -maxdepth 1"));
    assert!(list.contains(r#"if meta=$(read_meta "$path")"#));
    assert!(list.contains("exit 1"));
    assert!(list.contains("continue"));

    // Handed to `sh`: read the script back out of its quoting.
    let unwrap = |c: String| c.strip_prefix("sh -c '").unwrap().replace("'\\''", "'");
    let stat = unwrap(stat_command("/etc/it's here"));
    assert!(stat.starts_with("path='/etc/it'\\''s here'"), "{stat}");
    assert!(stat.contains("dir=${path%/*}"));
    assert_ne!(STAT_ABSENT_EXIT, STAT_DENIED_EXIT);
    assert!(stat.contains(&format!("exit {STAT_ABSENT_EXIT}")));
    assert!(stat.contains(&format!("exit {STAT_DENIED_EXIT}")));
    assert!(stat.contains(STAT_ABSENT_MARK) && stat.contains(STAT_DENIED_MARK));
}

#[test]
fn a_trailing_slash_does_not_empty_the_name() {
    for (path, quoted) in [("/etc/ssh/", "/etc/ssh"), ("/etc/ssh///", "/etc/ssh"), ("/", "/")] {
        assert!(stat_command(path).starts_with(&format!("sh -c 'path='\\''{quoted}'\\'';")), "{path}");
    }
}

#[test]
fn remove_keeps_the_callers_choice_of_recursion() {
    assert!(remove_command("/a b", None, false, true).starts_with("sh -c 'if [ -d "));
    assert_eq!(remove_command("/a", None, true, true), "rm -rf -- '/a'");
    assert_eq!(remove_command("/a", None, true, false), "rm -r -- '/a'");
    assert_eq!(remove_command("/a", Some(true), false, true), "rmdir -- '/a'");
    assert_eq!(remove_command("/a", Some(false), false, false), "rm -- '/a'");
}

#[test]
fn small_commands() {
    assert_eq!(chmod_command("/a", 0o755), "chmod 755 -- '/a'");
    assert_eq!(mkdir_command("/a", true), "mkdir -p -- '/a'");
    assert_eq!(parse_size(" 42\n"), Some(42));
    assert_eq!(parse_home("lk:x:1000:1000::/home/lk:/bin/fish\n").as_deref(), Some("/home/lk"));
    assert_eq!(parse_home("lk:x:1000:1000::relative:/bin/sh"), None);
    assert_eq!(fallback_home("root"), "/root");
    assert_eq!(extract_command("/x/a.tar.gz").as_deref(), Some("tar zxvf '/x/a.tar.gz'"));
    assert_eq!(extract_command("a.gz").as_deref(), Some("gunzip './a.gz'"));
    assert_eq!(extract_command("attacker.example:a.tar.gz").as_deref(), Some("tar zxvf './attacker.example:a.tar.gz'"));
    assert_eq!(extract_command("@list.7z").as_deref(), Some("7za x './@list.7z'"));
    assert_eq!(extract_command("/home/u/[photos]/a.zip").as_deref(), Some("unzip '/home/u/[photos]/a.zip'"));
    assert_eq!(extract_command("a]1.zip").as_deref(), Some("unzip './a]1.zip'"));
    assert_eq!(extract_command(r"a\b.zip").as_deref(), Some(r"unzip './a\b.zip'"));
    let a_zip = extract_command("a[1]?.zip").unwrap();
    assert!(a_zip.starts_with("sh -c "), "{a_zip}");
    assert!(a_zip.contains("[ -r "), "{a_zip}");
    assert!(a_zip.contains("./a[[]1][?].zip"), "{a_zip}");
    assert!(a_zip.contains("./a[1]?.zip"), "{a_zip}");
    let dir_wild_zip = extract_command(r"/home/u/[photos]/a[1]\b.zip").unwrap();
    assert!(dir_wild_zip.starts_with("sh -c "), "{dir_wild_zip}");
    assert!(dir_wild_zip.contains("[ -r "), "{dir_wild_zip}");
    assert!(dir_wild_zip.contains(r"/home/u/[photos]/a[[]1]\\b.zip"), "{dir_wild_zip}");
    assert!(dir_wild_zip.contains(r"/home/u/[photos]/a[1]\b.zip"), "{dir_wild_zip}");
    let dir_slash_zip = extract_command(r"/home/u/[photos]/a\b.zip").unwrap();
    assert!(dir_slash_zip.starts_with("sh -c "), "{dir_slash_zip}");
    assert!(dir_slash_zip.contains(r"/home/u/[photos]/a\\b.zip"), "{dir_slash_zip}");
    assert!(dir_slash_zip.contains(r"/home/u/[photos]/a\b.zip"), "{dir_slash_zip}");
    // Backslash-escaped `[` in parent dir does not trigger Info-ZIP wildcard mode.
    assert_eq!(
        extract_command(r"/tmp/\[photos]/a\b.zip").as_deref(),
        Some(r"unzip '/tmp/\[photos]/a\b.zip'"),
    );
    // Escaped backslash before `[` leaves `[` unescaped -> wildcard mode active.
    let dir_escaped_bs = extract_command(r"/tmp/\\[photos]/a\b.zip").unwrap();
    assert!(dir_escaped_bs.starts_with("sh -c "), "{dir_escaped_bs}");
    assert!(dir_escaped_bs.contains(r"/tmp/\\[photos]/a\\b.zip"), "{dir_escaped_bs}");
    // Basename escaped `[` stays literal; escaped `\` before `[` enters wildcard mode.
    assert_eq!(extract_command(r"a\[1].zip").as_deref(), Some(r"unzip './a\[1].zip'"));
    let base_escaped_bs = extract_command(r"a\\[1].zip").unwrap();
    assert!(base_escaped_bs.starts_with("sh -c "), "{base_escaped_bs}");
    assert!(base_escaped_bs.contains(r"./a\\\\[[]1].zip"), "{base_escaped_bs}");
    assert_eq!(extract_command("bad\x03.tar.gz"), None);
    assert_eq!(extract_command("a.txt"), None);
    assert_eq!(in_dir_command("-", "ls"), "cd -- './-' && ls");
    assert_eq!(write_base64_command("YQ==", "-a"), "printf '%s' 'YQ==' | base64 -d | tee -- './-a' > /dev/null");
    assert_eq!(write_base64_command("YQ==", "-"), "printf '%s' 'YQ==' | base64 -d | tee -- './-' > /dev/null");
    assert_eq!(scp_sink_command("/a b"), "scp -t '/a b'");
}

#[test]
fn a_capped_read_parses_and_refuses_what_it_did_not_print() {
    assert_eq!(parse_capped_read("5\naGVsbG8=", 128).unwrap(), (5, b"hello".to_vec()));
    // Capped: the size is the whole file, the bytes only what the cap allows.
    assert_eq!(parse_capped_read("11\naGVsbG8=", 5).unwrap(), (11, b"hello".to_vec()));
    // A quartet short still decodes, and is still a reply cut short.
    assert!(parse_capped_read("11\naGVs", 5).is_err());
    assert_eq!(parse_capped_read("0\n", 128).unwrap(), (0, Vec::new()));
    assert!(parse_capped_read("", 128).is_err());
    assert!(parse_capped_read("\naGk=", 128).is_err());
    assert!(parse_capped_read("-1\naGk=", 128).is_err());
    assert!(parse_capped_read("2\n!!", 128).is_err());
}

// --- Against a real shell ---------------------------------------------------

/// `/bin/sh` and Unix modes; the Windows CI runner has neither.
#[cfg(unix)]
mod shell {
    use super::*;
    use std::process::Command;

    fn sh(command: &str) -> (Option<i32>, String) {
        let out = Command::new("/bin/sh").arg("-c").arg(command).output().expect("sh");
        (out.status.code(), String::from_utf8_lossy(&out.stdout).into_owned())
    }

    fn has_stat_c() -> bool {
        Command::new("/bin/sh")
            .args(["-c", "stat -c %a / >/dev/null 2>&1"])
            .status()
            .is_ok_and(|s| s.success())
    }

    #[test]
    fn listing_and_stat_run_and_read_back() {
        let dir = tempfile::tempdir().unwrap();
        std::fs::write(dir.path().join("a file"), b"hello").unwrap();
        std::fs::create_dir(dir.path().join("sub")).unwrap();
        std::fs::write(dir.path().join("sub/inside"), b"").unwrap();
        std::os::unix::fs::symlink("sub", dir.path().join("link")).unwrap();
        let root = dir.path().to_str().unwrap();

        let (code, out) = sh(&list_command(root));
        assert_eq!(code, Some(0));
        let mut entries = parse_records(&out).unwrap();
        entries.sort_by(|a, b| a.name.cmp(&b.name));
        let shape: Vec<_> = entries.iter().map(|e| (e.name.as_str(), e.kind, e.size)).collect();
        assert_eq!(
            shape,
            vec![("a file", FileKind::File, Some(5)), ("link", FileKind::Link, None), ("sub", FileKind::Dir, None)]
        );

        // A link to a directory opens as the directory.
        let (code, out) = sh(&list_command(&format!("{root}/link")));
        assert_eq!((code, parse_records(&out).unwrap()[0].name.as_str()), (Some(0), "inside"));

        let (code, out) = sh(&stat_command(&format!("{root}/sub/")));
        assert_eq!(code, Some(0));
        assert_eq!(parse_records(&out).unwrap()[0].name, "sub");

        let (code, out) = sh(&stat_command("/"));
        assert_eq!(code, Some(0));
        assert_eq!(parse_records(&out).unwrap()[0].name, "/");

        let (code, out) = sh(&stat_command(&format!("{root}/missing")));
        assert_eq!((code, out.as_str()), (Some(STAT_ABSENT_EXIT), STAT_ABSENT_MARK));
    }

    /// macOS and the BSDs: a `stat` that takes `-f` and refuses `-c`.
    #[test]
    fn listing_and_stat_run_where_stat_has_no_c() {
        use std::os::unix::fs::PermissionsExt;
        if !has_stat_c() {
            return; // The real one, by the test above.
        }
        let bin = tempfile::tempdir().unwrap();
        let stat = bin.path().join("stat");
        let script = "#!/bin/sh\n[ \"$1 $2\" = '-f %Mp%Lp %z %m' ] || { echo 'stat: illegal option' >&2; exit 1; }\nPATH=$REAL exec stat -c '0%a %s %Y' \"$3\"\n";
        std::fs::write(&stat, script).unwrap();
        std::fs::set_permissions(&stat, std::fs::Permissions::from_mode(0o755)).unwrap();
        let real = std::env::var("PATH").unwrap();
        let bsd = |command: &str| {
            let out = Command::new("/bin/sh")
                .arg("-c")
                .arg(command)
                .env("PATH", format!("{}:{real}", bin.path().display()))
                .env("REAL", &real)
                .output()
                .unwrap();
            (out.status.code(), String::from_utf8_lossy(&out.stdout).into_owned())
        };

        let dir = tempfile::tempdir().unwrap();
        let file = dir.path().join("a file");
        std::fs::write(&file, b"hello").unwrap();
        std::fs::set_permissions(&file, std::fs::Permissions::from_mode(0o640)).unwrap();
        for command in [list_command(dir.path().to_str().unwrap()), stat_command(file.to_str().unwrap())] {
            let (code, out) = bsd(&command);
            let records = parse_records(&out).unwrap();
            assert_eq!((code, records.len()), (Some(0), 1), "{out}");
            assert_eq!((records[0].name.as_str(), records[0].size, records[0].mode), ("a file", Some(5), Some(0o640)));
        }
    }

    #[test]
    fn resolved_and_sudo_stat_follow_links_and_report_dangling_as_absent() {
        let dir = tempfile::tempdir().unwrap();
        let target = dir.path().join("target.conf");
        std::fs::write(&target, b"hello world").unwrap();
        let file_link = dir.path().join("linked.conf");
        std::os::unix::fs::symlink(&target, &file_link).unwrap();
        let broken_link = dir.path().join("broken.conf");
        std::os::unix::fs::symlink(dir.path().join("gone"), &broken_link).unwrap();

        let (code, out) = sh(&sudo_stat_command(file_link.to_str().unwrap(), true));
        assert_eq!(code, Some(0));
        let resolved = parse_sudo_stat(&format!("sudo lecture\n{out}"))
            .unwrap()
            .expect("present");
        assert_eq!(resolved.name, "linked.conf");
        assert_eq!(resolved.kind, FileKind::File);
        assert_eq!(resolved.size, Some(11));
        assert!(resolved.mtime.is_some());

        let (code, out) = sh(&sudo_stat_command(file_link.to_str().unwrap(), false));
        assert_eq!(code, Some(0));
        let unfollowed = parse_sudo_stat(&out).unwrap().expect("link entry");
        assert_eq!(unfollowed.kind, FileKind::Link);
        assert_eq!(unfollowed.size, None);

        let (code, out) = sh(&sudo_stat_command(broken_link.to_str().unwrap(), true));
        assert_eq!(code, Some(0));
        assert_eq!(parse_sudo_stat(&out).unwrap(), None);

        let (code, out) = sh(&resolved_stat_command(broken_link.to_str().unwrap()));
        assert_eq!((code, out.as_str()), (Some(STAT_ABSENT_EXIT), STAT_ABSENT_MARK));

        let (code, out) = sh(&resolved_stat_command(file_link.to_str().unwrap()));
        assert_eq!(code, Some(0));
        let entry = &parse_records(&out).unwrap()[0];
        assert_eq!(entry.kind, FileKind::File);
        assert_eq!(entry.size, Some(11));

        let (_, resolved_out) = sh(&resolve_path_command(file_link.to_str().unwrap()));
        let resolved_target = parse_resolved_path(&resolved_out).unwrap();
        assert_eq!(
            std::fs::canonicalize(resolved_target).unwrap(),
            std::fs::canonicalize(&target).unwrap()
        );

        let bin = dir.path().join("raw.bin");
        let raw_bytes = vec![0xffu8, 0x00, 0xfe, 0x41, 0x0a];
        std::fs::write(&bin, &raw_bytes).unwrap();
        let (code, read_out) = sh(&sudo_read_command(bin.to_str().unwrap(), 64));
        assert_eq!(code, Some(0));
        assert_eq!(
            parse_sudo_read(&format!("banner line\n{read_out}"), 64).unwrap(),
            (5, raw_bytes)
        );
        let (code, over_out) = sh(&sudo_read_command(bin.to_str().unwrap(), 3));
        assert_eq!(code, Some(0));
        assert_eq!(parse_sudo_read(&over_out, 3).unwrap(), (5, Vec::new()));
        // Linux sysfs pseudo-files report PAGE_SIZE (4096) in stat for a short payload.
        assert_eq!(parse_sudo_read("__sb_out__4096\nMQo=\n__sb_ok__", 8192).unwrap(), (2, b"1\n".to_vec()));
        // Interrupted/unframed output (missing OK_MARK when head fails) is refused.
        assert!(parse_sudo_read("__sb_out__10\naGk=\n", 64).is_err());
        // Verify the fd-3/fd-4 pipe guard fails closed when the left side fails.
        let (fail_code, fail_out) = sh(&framed_command(
            "exec 4>&1; ok=$({ { head -c 64 < '/nonexistent_sb_pipe_test' 4>&- && printf ok >&3; } | base64 >&4; } 3>&1); exec 4>&-; [ \"$ok\" = ok ]",
        ));
        assert_ne!(fail_code, Some(0));
        assert!(parse_sudo_read(&fail_out, 64).is_err());
        // A symlink chain of exactly 40 hops landing on a missing leaf resolves
        // without hitting the loop bound, whereas 41 hops exits non-zero.
        let hop_dir = dir.path().join("hops");
        std::fs::create_dir(&hop_dir).unwrap();
        let mut prev = hop_dir.join("missing_leaf");
        for i in (1..=41).rev() {
            let cur = hop_dir.join(format!("l{i}"));
            std::os::unix::fs::symlink(&prev, &cur).unwrap();
            prev = cur;
        }
        let exact_40 = hop_dir.join("l2");
        let over_40 = hop_dir.join("l1");
        assert_eq!(
            sh(&resolved_stat_command(exact_40.to_str().unwrap())),
            (Some(STAT_ABSENT_EXIT), STAT_ABSENT_MARK.to_owned())
        );
        assert_ne!(sh(&resolved_stat_command(over_40.to_str().unwrap())).0, Some(STAT_ABSENT_EXIT));

        // Symlink target ending in a literal newline keeps that newline.
        let nl_target = dir.path().join("target_nl\n");
        std::fs::write(&nl_target, b"nl").unwrap();
        let nl_link = dir.path().join("link_nl");
        std::os::unix::fs::symlink("target_nl\n", &nl_link).unwrap();
        let (_, nl_out) = sh(&resolve_path_command(nl_link.to_str().unwrap()));
        let nl_resolved = parse_resolved_path(&nl_out).unwrap();
        assert!(nl_resolved.ends_with("target_nl\n"), "lost trailing newline: {nl_resolved:?}");

        // Multi-level unsearchable ancestor, chained leaf symlinks, and
        // symlinked ancestor directories into an unsearchable parent all report
        // STAT_DENIED rather than STAT_ABSENT (skipped when running as root).
        if sh("id -u").1.trim() != "0" {
            use std::os::unix::fs::PermissionsExt;
            let locked = dir.path().join("locked");
            std::fs::create_dir_all(locked.join("sub")).unwrap();
            std::fs::write(locked.join("sub/secret.conf"), b"s").unwrap();
            let ancestor_link = dir.path().join("ancestor_link");
            std::os::unix::fs::symlink(locked.join("sub"), &ancestor_link).unwrap();
            std::fs::set_permissions(&locked, std::fs::Permissions::from_mode(0o000)).unwrap();

            let hop1 = dir.path().join("hop1");
            let hop2 = dir.path().join("hop2");
            std::os::unix::fs::symlink(locked.join("sub/secret.conf"), &hop2).unwrap();
            std::os::unix::fs::symlink(&hop2, &hop1).unwrap();

            let deep = locked.join("sub/secret.conf");
            let via_ancestor_link = ancestor_link.join("secret.conf");
            let s1 = sh(&stat_command(deep.to_str().unwrap()));
            let s2 = sh(&resolved_stat_command(deep.to_str().unwrap()));
            let s3 = sh(&resolved_stat_command(hop1.to_str().unwrap()));
            let s4 = sh(&stat_command(via_ancestor_link.to_str().unwrap()));
            let s5 = sh(&resolved_stat_command(via_ancestor_link.to_str().unwrap()));
            let r_denied = sh(&framed_resolve_path_command(hop1.to_str().unwrap()));
            let r_anc_denied = sh(&framed_resolve_path_command(via_ancestor_link.to_str().unwrap()));
            std::fs::set_permissions(&locked, std::fs::Permissions::from_mode(0o755)).unwrap();

            assert_eq!((s1.0, s1.1.as_str()), (Some(STAT_DENIED_EXIT), STAT_DENIED_MARK));
            assert_eq!((s2.0, s2.1.as_str()), (Some(STAT_DENIED_EXIT), STAT_DENIED_MARK));
            assert_eq!((s3.0, s3.1.as_str()), (Some(STAT_DENIED_EXIT), STAT_DENIED_MARK));
            assert_eq!((s4.0, s4.1.as_str()), (Some(STAT_DENIED_EXIT), STAT_DENIED_MARK));
            assert_eq!((s5.0, s5.1.as_str()), (Some(STAT_DENIED_EXIT), STAT_DENIED_MARK));
            assert_eq!(
                (r_denied.0, after_out_mark(&r_denied.1)),
                (Some(STAT_DENIED_EXIT), STAT_DENIED_MARK)
            );
            assert_eq!(
                (r_anc_denied.0, after_out_mark(&r_anc_denied.1)),
                (Some(STAT_DENIED_EXIT), STAT_DENIED_MARK)
            );
        }

        // Bare relative missing paths without `/` must terminate and answer absent.
        let in_dir = |command: &str| {
            let out = Command::new("/bin/sh")
                .current_dir(dir.path())
                .arg("-c")
                .arg(command)
                .output()
                .unwrap();
            (out.status.code(), String::from_utf8_lossy(&out.stdout).into_owned())
        };
        assert_eq!(in_dir(&stat_command("no_slash_missing")), (Some(STAT_ABSENT_EXIT), STAT_ABSENT_MARK.to_owned()));
        assert_eq!(in_dir(&resolved_stat_command("no_slash_missing")), (Some(STAT_ABSENT_EXIT), STAT_ABSENT_MARK.to_owned()));
        assert_eq!(in_dir(&resolved_stat_command("no_such_sub/deep")), (Some(STAT_ABSENT_EXIT), STAT_ABSENT_MARK.to_owned()));

        assert!(parse_sudo_stat("unframed").is_err());
    }

    #[test]
    fn rename_refuses_a_directory_destination() {
        let dir = tempfile::tempdir().unwrap();
        let from = dir.path().join("f");
        let to = dir.path().join("d");
        std::fs::write(&from, b"x").unwrap();
        std::fs::create_dir(&to).unwrap();
        let (code, _) = sh(&rename_command(from.to_str().unwrap(), to.to_str().unwrap(), true));
        assert_ne!(code, Some(0));
        assert!(from.exists(), "the file was filed away inside the directory");
    }

    #[test]
    fn rename_without_replace_refuses_an_occupied_name() {
        let dir = tempfile::tempdir().unwrap();
        let from = dir.path().join("f");
        let taken = dir.path().join("taken");
        let free = dir.path().join("free");
        std::fs::write(&from, b"new").unwrap();
        std::fs::write(&taken, b"old").unwrap();
        let (code, _) = sh(&rename_command(from.to_str().unwrap(), taken.to_str().unwrap(), false));
        assert_ne!(code, Some(0));
        assert_eq!(std::fs::read(&taken).unwrap(), b"old");
        assert_eq!(std::fs::read(&from).unwrap(), b"new");

        let (code, _) = sh(&rename_command(from.to_str().unwrap(), free.to_str().unwrap(), false));
        assert_eq!(code, Some(0));
        assert_eq!(std::fs::read(&free).unwrap(), b"new");
        assert!(!from.exists());

        // A link to a device: refused, the link itself unchanged, and the
        // source (`free` now) still there.
        let to_null = dir.path().join("to_null");
        std::os::unix::fs::symlink("/dev/null", &to_null).unwrap();
        let (code, _) = sh(&rename_command(free.to_str().unwrap(), to_null.to_str().unwrap(), false));
        assert_ne!(code, Some(0));
        assert_eq!(std::fs::read_link(&to_null).unwrap(), std::path::Path::new("/dev/null"));
        assert_eq!(std::fs::read(&free).unwrap(), b"new");

        // Nothing is created at the destination before the commit: a refused
        // commit leaves no second name behind.
        let names = |d: &std::path::Path| {
            let mut n: Vec<_> = std::fs::read_dir(d).unwrap().map(|e| e.unwrap().file_name()).collect();
            n.sort();
            n
        };
        let before = names(dir.path());
        let (code, _) = sh(&rename_command(free.to_str().unwrap(), taken.to_str().unwrap(), false));
        assert_ne!(code, Some(0));
        assert_eq!(names(dir.path()), before);

        let src_dir = dir.path().join("sd");
        std::fs::create_dir(&src_dir).unwrap();
        std::fs::write(src_dir.join("x"), b"x").unwrap();
        let (code, _) = sh(&rename_command(src_dir.to_str().unwrap(), taken.to_str().unwrap(), false));
        assert_ne!(code, Some(0));
        assert_eq!(std::fs::read(&taken).unwrap(), b"old");
        let (code, _) = sh(&rename_command(src_dir.to_str().unwrap(), dir.path().join("moved").to_str().unwrap(), false));
        assert_eq!(code, Some(0));
        assert!(dir.path().join("moved/x").exists());
    }

    #[test]
    fn a_link_whose_source_cannot_be_unlinked_is_taken_back() {
        use std::os::unix::fs::PermissionsExt;
        if sh("id -u").1.trim() == "0" {
            eprintln!("skipped: root unlinks anything");
            return;
        }
        let dir = tempfile::tempdir().unwrap();
        let locked = dir.path().join("locked");
        std::fs::create_dir(&locked).unwrap();
        let from = locked.join("f");
        std::fs::write(&from, b"mine").unwrap();
        std::fs::set_permissions(&locked, std::fs::Permissions::from_mode(0o555)).unwrap();
        let to = dir.path().join("to");

        let (code, _) = sh(&rename_command(from.to_str().unwrap(), to.to_str().unwrap(), false));
        std::fs::set_permissions(&locked, std::fs::Permissions::from_mode(0o755)).unwrap();
        assert_ne!(code, Some(0));
        assert!(!to.exists(), "the link made was left behind");
        assert_eq!(std::fs::read(&from).unwrap(), b"mine");
    }

    #[test]
    fn capped_read_and_atomic_write_run() {
        if !has_stat_c() {
            eprintln!("skipped: this host's stat has no -c (BSD)");
            return;
        }
        use std::io::Write;
        use std::os::unix::fs::PermissionsExt;
        let dir = tempfile::tempdir().unwrap();
        let file = dir.path().join("run me.sh");
        std::fs::write(&file, b"old").unwrap();
        std::fs::set_permissions(&file, std::fs::Permissions::from_mode(0o755)).unwrap();
        let path = file.to_str().unwrap();

        let mut child = Command::new("/bin/sh")
            .arg("-c")
            .arg(atomic_write_command(path))
            .stdin(std::process::Stdio::piped())
            .spawn()
            .unwrap();
        child.stdin.take().unwrap().write_all(b"aGVsbG8gd29ybGQ=").unwrap();
        assert!(child.wait().unwrap().success());
        assert_eq!(std::fs::read(&file).unwrap(), b"hello world");
        // The existing file's mode survives the staged copy's umask.
        assert_eq!(std::fs::metadata(&file).unwrap().permissions().mode() & 0o777, 0o755);

        let (code, out) = sh(&capped_read_command(path, 5));
        assert_eq!(code, Some(0));
        assert_eq!(parse_capped_read(&out, 5).unwrap(), (11, b"hello".to_vec()));
        assert_eq!(sh(&capped_read_command(dir.path().to_str().unwrap(), 5)).0, Some(READ_IS_DIR_EXIT));
        assert_eq!(sh(&capped_read_command(&format!("{path}.missing"), 5)).0, Some(READ_MISSING_EXIT));

        // A directory at the path is refused, not written into.
        let mut child = Command::new("/bin/sh")
            .arg("-c")
            .arg(atomic_write_command(dir.path().to_str().unwrap()))
            .stdin(std::process::Stdio::piped())
            .spawn()
            .unwrap();
        drop(child.stdin.take());
        assert!(!child.wait().unwrap().success());
    }

    /// What a link there ends at is written, and the link stays one.
    #[test]
    fn a_write_goes_through_a_link() {
        use std::io::Write;
        use std::os::unix::fs::{PermissionsExt, symlink};
        let dir = tempfile::tempdir().unwrap();
        std::fs::create_dir(dir.path().join("shared")).unwrap();
        let target = dir.path().join("shared/.env");
        std::fs::write(&target, b"old").unwrap();
        std::fs::set_permissions(&target, std::fs::Permissions::from_mode(0o600)).unwrap();
        symlink("shared/.env", dir.path().join("current")).unwrap();
        let link = dir.path().join(".env");
        symlink("current", &link).unwrap();

        let mut child = Command::new("/bin/sh")
            .arg("-c")
            .arg(atomic_write_command(link.to_str().unwrap()))
            .stdin(std::process::Stdio::piped())
            .spawn()
            .unwrap();
        child.stdin.take().unwrap().write_all(b"aGk=").unwrap();
        assert!(child.wait().unwrap().success());
        assert_eq!(std::fs::read(&target).unwrap(), b"hi");
        assert_eq!(std::fs::metadata(&target).unwrap().permissions().mode() & 0o777, 0o600);
        assert_eq!(std::fs::read_link(&link).unwrap(), std::path::Path::new("current"));
    }

    /// Relative names that begin with `-`, run where they are relative to.
    #[test]
    fn dash_led_relative_paths_run() {
        if !has_stat_c() {
            eprintln!("skipped: this host's stat has no -c (BSD)");
            return;
        }
        use std::io::Write;
        let dir = tempfile::tempdir().unwrap();
        std::fs::create_dir(dir.path().join("-d")).unwrap();
        std::fs::write(dir.path().join("-d/x"), b"").unwrap();
        let in_dir = |command: &str| {
            let out = Command::new("/bin/sh").current_dir(dir.path()).arg("-c").arg(command).output().unwrap();
            (out.status.code(), String::from_utf8_lossy(&out.stdout).into_owned())
        };

        let mut child = Command::new("/bin/sh")
            .current_dir(dir.path())
            .arg("-c")
            .arg(atomic_write_command("-n"))
            .stdin(std::process::Stdio::piped())
            .spawn()
            .unwrap();
        child.stdin.take().unwrap().write_all(b"aGk=").unwrap();
        assert!(child.wait().unwrap().success());
        assert_eq!(std::fs::read(dir.path().join("-n")).unwrap(), b"hi");

        let (code, out) = in_dir(&capped_read_command("-n", 5));
        assert_eq!(code, Some(0));
        assert_eq!(parse_capped_read(&out, 5).unwrap(), (2, b"hi".to_vec()));
        let (code, out) = in_dir(&stat_command("-n"));
        assert_eq!(code, Some(0));
        assert_eq!(parse_records(&out).unwrap()[0].name, "-n");
        let (code, out) = in_dir(&list_command("-d"));
        assert_eq!(code, Some(0));
        assert_eq!(parse_records(&out).unwrap()[0].name, "x");
        assert_eq!(in_dir(&read_command("-n")), (Some(0), "hi".to_owned()));
        assert!(!list_command("").starts_with("find '/'"));
    }

    #[test]
    fn upload_staging_dir_is_private_and_only_its_own_shape_is_read() {
        use std::os::unix::fs::PermissionsExt;
        let tmp = tempfile::tempdir().unwrap();
        // One spelling the closing mark after what looks like a staging directory.
        let marked = tmp.path().join(format!("sb-upload.keep{OK_MARK}"));
        std::fs::create_dir(&marked).unwrap();
        for base in [tmp.path(), &marked] {
            let out = Command::new("/bin/sh")
                .env("TMPDIR", base)
                .arg("-c")
                .arg(upload_staging_dir_command())
                .output()
                .unwrap();
            let dir = parse_upload_staging_dir(&String::from_utf8_lossy(&out.stdout)).expect("a directory");
            assert_eq!(std::path::Path::new(&dir).parent(), Some(base));
            assert_eq!(std::fs::metadata(&dir).unwrap().permissions().mode() & 0o777, 0o700);
        }
        for bad in ["/", "/tmp", "/tmp/sb-upload.", "/tmp/sb-upload.a/../..", "sb-upload.abc", "/tmp/\nsb-upload.abc", "/tmp/sb-upload.a b"] {
            assert_eq!(parse_upload_staging_dir(&format!("{OUT_MARK}{bad}{OK_MARK}")), None, "{bad}");
        }
        assert_eq!(parse_upload_staging_dir("banner"), None);
    }

    /// As root's own upload (`SUDO_UID=0`), which needs no other account.
    #[test]
    fn install_staged_replaces_keeps_mode_and_refuses_what_is_taken() {
        use std::os::unix::fs::PermissionsExt;
        let dir = tempfile::tempdir().unwrap();
        let staged = dir.path().join("staged it's");
        let dest = dir.path().join("dest");
        let install = |to: &std::path::Path, replace: bool| {
            std::fs::write(&staged, b"new").unwrap();
            let out = Command::new("/bin/sh")
                .env("SUDO_UID", "0")
                .arg("-c")
                .arg(install_staged_command(staged.to_str().unwrap(), to.to_str().unwrap(), replace))
                .output()
                .unwrap();
            (out.status.success(), String::from_utf8_lossy(&out.stderr).into_owned())
        };

        let (ok, err) = install(&dest, false);
        assert!(ok, "{err}");
        assert_eq!(std::fs::read(&dest).unwrap(), b"new");
        assert!(!staged.exists());

        std::fs::write(&dest, b"old").unwrap();
        let (ok, err) = install(&dest, false);
        assert!(!ok && err.contains("exists"), "{err}");
        assert_eq!(std::fs::read(&dest).unwrap(), b"old");

        std::fs::set_permissions(&dest, std::fs::Permissions::from_mode(0o640)).unwrap();
        let (ok, err) = install(&dest, true);
        assert!(ok, "{err}");
        assert_eq!(std::fs::read(&dest).unwrap(), b"new");
        assert_eq!(std::fs::metadata(&dest).unwrap().permissions().mode() & 0o777, 0o640);

        let taken = dir.path().join("folder");
        std::fs::create_dir(&taken).unwrap();
        for replace in [false, true] {
            let (ok, err) = install(&taken, replace);
            assert!(!ok && err.contains("is a directory"), "{err}");
        }
        assert_eq!(std::fs::read_dir(&taken).unwrap().count(), 0);

        // A link where the upload was staged is refused, not read.
        let secret = dir.path().join("secret");
        std::fs::write(&secret, b"root's").unwrap();
        std::fs::remove_file(&staged).unwrap();
        std::os::unix::fs::symlink(&secret, &staged).unwrap();
        let out = Command::new("/bin/sh")
            .env("SUDO_UID", "0")
            .arg("-c")
            .arg(install_staged_command(staged.to_str().unwrap(), dest.to_str().unwrap(), true))
            .output()
            .unwrap();
        assert!(!out.status.success());
        assert_eq!(std::fs::read(&dest).unwrap(), b"new");
    }

    #[test]
    fn sudo_atomic_write_preserves_symlinks_newlines_and_mode_order() {
        use std::io::Write;
        use std::os::unix::fs::PermissionsExt;

        let dir = tempfile::tempdir().unwrap();
        let fake_bin = dir.path().join("bin");
        std::fs::create_dir(&fake_bin).unwrap();
        let fake_sudo = fake_bin.join("sudo");
        std::fs::write(
            &fake_sudo,
            "#!/bin/sh\nIFS= read -r _pw || true\nwhile [ \"$#\" -gt 0 ]; do\n  case \"$1\" in\n    --) shift; break ;;\n    -p) shift 2 ;;\n    -*) shift ;;\n    *) break ;;\n  esac\ndone\nexec \"$@\"\n",
        )
        .unwrap();
        std::fs::set_permissions(&fake_sudo, std::fs::Permissions::from_mode(0o755)).unwrap();

        let path_env = format!("{}:{}", fake_bin.display(), std::env::var("PATH").unwrap_or_default());
        let run_sudo_script = |script: &str| {
            let mut child = Command::new("/bin/sh")
                .env("PATH", &path_env)
                .env("TMPDIR", dir.path())
                .stdin(std::process::Stdio::piped())
                .stdout(std::process::Stdio::piped())
                .stderr(std::process::Stdio::piped())
                .spawn()
                .unwrap();
            child.stdin.take().unwrap().write_all(script.as_bytes()).unwrap();
            child.wait_with_output().unwrap()
        };

        // 1. Symlink whose target has a missing parent fails closed and leaves
        //    the symlink untouched instead of replacing it with a regular file.
        let broken_link = dir.path().join("broken_link");
        std::os::unix::fs::symlink(dir.path().join("gone_dir/conf"), &broken_link).unwrap();
        let out = run_sudo_script(&sudo_atomic_write_script(
            broken_link.to_str().unwrap(),
            "aGVsbG8=",
            "secret",
        ));
        assert!(!out.status.success(), "expected broken symlink write to fail");
        assert!(broken_link.symlink_metadata().unwrap().file_type().is_symlink());

        // 2. Symlink target ending in `\n` writes to the `\n` target, not a
        //    sibling without the newline, and keeps the symlink intact.
        let sibling = dir.path().join("cfg");
        let nl_target = dir.path().join("cfg\n");
        let nl_link = dir.path().join("cfg_link");
        std::fs::write(&sibling, b"untouched").unwrap();
        std::fs::write(&nl_target, b"old").unwrap();
        std::fs::set_permissions(&nl_target, std::fs::Permissions::from_mode(0o600)).unwrap();
        std::os::unix::fs::symlink("cfg\n", &nl_link).unwrap();
        let out = run_sudo_script(&sudo_atomic_write_script(
            nl_link.to_str().unwrap(),
            "bmV3",
            "secret",
        ));
        assert!(out.status.success(), "stderr: {}", String::from_utf8_lossy(&out.stderr));
        assert_eq!(std::fs::read(&sibling).unwrap(), b"untouched");
        assert_eq!(std::fs::read(&nl_target).unwrap(), b"new");
        assert!(nl_link.symlink_metadata().unwrap().file_type().is_symlink());
        assert_eq!(
            std::fs::metadata(&nl_target).unwrap().permissions().mode() & 0o777,
            0o600
        );
        // Script emits the staged inode's framed metadata measured before `mv`.
        let written_stdout = String::from_utf8_lossy(&out.stdout);
        let written_rec = parse_sudo_stat(&written_stdout).unwrap().expect("written stat");
        assert_eq!(written_rec.name, "cfg\n");
        assert_eq!(written_rec.kind, FileKind::File);
        assert_eq!(written_rec.size, Some(3));
        assert_eq!(written_rec.mode, Some(0o600));
        assert!(written_rec.mtime.is_some());

        // 3. Dangling symlink whose parent directory exists creates the target
        //    file while keeping the symlink intact.
        let creatable_target = dir.path().join("created.conf");
        let creatable_link = dir.path().join("create_link");
        std::os::unix::fs::symlink(&creatable_target, &creatable_link).unwrap();
        let out = run_sudo_script(&sudo_atomic_write_script(
            creatable_link.to_str().unwrap(),
            "aGk=",
            "secret",
        ));
        assert!(out.status.success(), "stderr: {}", String::from_utf8_lossy(&out.stderr));
        assert!(creatable_link.symlink_metadata().unwrap().file_type().is_symlink());
        assert_eq!(std::fs::read(&creatable_target).unwrap(), b"hi");

        // 4. A destination spelling the script's own markers is written as named.
        let marked = dir.path().join("__OUT____OK__.conf");
        let out = run_sudo_script(&sudo_atomic_write_script(marked.to_str().unwrap(), "aGk=", "secret"));
        assert!(out.status.success(), "stderr: {}", String::from_utf8_lossy(&out.stderr));
        assert_eq!(std::fs::read(&marked).unwrap(), b"hi");

        // 4. `chown` runs before `chmod` so set-ID bits are not cleared by Linux chown.
        let script = sudo_atomic_write_script("/etc/app", "YWJj", "pw");
        let chown_pos = script.find("chown -- \"$owner\"").expect("chown");
        let chmod_pos = script.rfind("chmod -- \"$mode\"").expect("chmod");
        assert!(chown_pos < chmod_pos, "chown must precede chmod: {script}");
    }

    #[test]
    fn root_atomic_write_script_runs_directly_over_stdin_without_password() {
        use std::io::Write;
        use std::os::unix::fs::PermissionsExt;

        let dir = tempfile::tempdir().unwrap();
        let run_root_script = |script: &str| {
            let mut child = Command::new("/bin/sh")
                .stdin(std::process::Stdio::piped())
                .stdout(std::process::Stdio::piped())
                .stderr(std::process::Stdio::piped())
                .spawn()
                .unwrap();
            child.stdin.take().unwrap().write_all(script.as_bytes()).unwrap();
            child.wait_with_output().unwrap()
        };

        // Works when wrapped in a closed-stdin subshell like SftpSudoHelper._runPrivileged.
        let dest = dir.path().join("direct.conf");
        std::fs::write(&dest, b"old").unwrap();
        std::fs::set_permissions(&dest, std::fs::Permissions::from_mode(0o640)).unwrap();
        let inner = root_atomic_write_script(dest.to_str().unwrap(), "aGVsbG8=");
        let wrapped = format!("(\n{inner}\n) </dev/null");
        let out = run_root_script(&wrapped);
        assert!(out.status.success(), "stderr: {}", String::from_utf8_lossy(&out.stderr));
        assert_eq!(std::fs::read(&dest).unwrap(), b"hello");
        assert_eq!(std::fs::metadata(&dest).unwrap().permissions().mode() & 0o777, 0o640);
        let rec = parse_sudo_stat(&String::from_utf8_lossy(&out.stdout))
            .unwrap()
            .expect("framed stat");
        assert_eq!(rec.name, "direct.conf");
        assert_eq!(rec.size, Some(5));
        assert_eq!(rec.mode, Some(0o640));

        // Empty payload writes 0 bytes cleanly.
        let empty = dir.path().join("empty.conf");
        let out = run_root_script(&root_atomic_write_script(empty.to_str().unwrap(), ""));
        assert!(out.status.success(), "stderr: {}", String::from_utf8_lossy(&out.stderr));
        assert_eq!(std::fs::read(&empty).unwrap(), b"");

        // Broken symlink fails closed without destroying the symlink.
        let broken = dir.path().join("broken_root_link");
        std::os::unix::fs::symlink(dir.path().join("missing_parent/target"), &broken).unwrap();
        let out = run_root_script(&root_atomic_write_script(broken.to_str().unwrap(), "aGk="));
        assert!(!out.status.success(), "broken symlink must fail closed");
        assert!(broken.symlink_metadata().unwrap().file_type().is_symlink());
    }
}

#[test]
fn a_size_or_mode_the_command_cannot_print_is_refused() {
    assert!(parse_records(&record("x", "644", "f", "-1", "0")).is_err());
    assert!(parse_records(&record("x", "40000000000", "f", "1", "0")).is_err());
    assert!(parse_records(&record("x", "17777", "f", "1", "0")).is_err());
    for forged in [
        record("x", "+644", "f", "1", "0"),
        record("x", "644", "f", "+1", "0"),
        record("x", "644", "f", "1", " 0"),
        record("", "644", "f", "1", "0"),
    ] {
        assert!(parse_records(&forged).is_err(), "{forged:?}");
    }
    assert_eq!(parse_records(&record("old", "644", "f", "1", "-86400")).unwrap()[0].mtime, Some(-86400));
    assert_eq!(parse_records(&record("x", "4755", "f", "1", "0")).unwrap()[0].mode, Some(0o4755));
}

#[test]
fn the_staging_file_is_made_exclusively() {
    let command = atomic_write_command("/a");
    assert!(command.contains("tmp=$(mktemp \"$p.XXXXXX\")"), "{command}");
}

#[test]
fn a_dash_led_relative_path_is_never_an_option() {
    assert!(list_command("-P").starts_with("find './-P/' "));
    assert!(list_command("/-P").starts_with("find '/-P/' "));
    assert!(atomic_write_command("-n").contains("p='./-n'"));
    assert!(capped_read_command("-n", 1).contains("p='./-n'"));
    assert!(stat_command("-n").contains("path='\\''./-n'\\''"), "{}", stat_command("-n"));
    assert_eq!(read_command("-n"), "cat './-n'");
    assert_eq!(scp_source_command("-n"), "scp -f './-n'");
    assert_eq!(scp_sink_command("-n"), "scp -t './-n'");
    assert_eq!(extract_command("-n.zip").as_deref(), Some("unzip './-n.zip'"));
}
