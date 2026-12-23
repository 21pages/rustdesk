use serde_json::json;

// Login flags belong to the command opening the window. In particular a password
// that happens to look like a rule flag must never be forwarded as a command.
pub(crate) fn command(args: &[String]) -> Option<String> {
    let [cmd, peer, flags @ ..] = args else {
        return None;
    };
    if cmd != "--port-forward" {
        return None;
    }
    let mut flags = flags.iter().map(String::as_str);
    let mut rule = Vec::new();
    while let Some(flag) = flags.next() {
        match flag {
            "--password" => {
                flags.next();
            }
            "--relay" | "--request-approval" => {}
            _ => rule.push(flag),
        }
    }
    rule.iter()
        .any(|f| matches!(*f, "--local-port" | "--remote" | "--remove"))
        .then(|| json!((peer, rule)).to_string())
}

fn parse_rule<'a>(flags: &[&'a str]) -> Option<(u16, Option<(&'a str, u16)>)> {
    fn port(s: &str) -> Option<u16> {
        s.parse::<std::num::NonZeroU16>().ok().map(|n| n.get())
    }
    match flags {
        ["--remove", local] => Some((port(local)?, None)),
        ["--local-port", local, "--remote", remote]
        | ["--remote", remote, "--local-port", local] => {
            let (host, target) = remote.rsplit_once(':')?;
            if host.is_empty() || host.chars().any(char::is_whitespace) {
                return None;
            }
            if host.contains([':', '[', ']']) {
                host.strip_prefix('[')?
                    .strip_suffix(']')?
                    .parse::<std::net::Ipv6Addr>()
                    .ok()?;
            }
            Some((port(local)?, Some((host, port(target)?))))
        }
        _ => None,
    }
}

#[cfg(all(any(windows, test), feature = "flutter"))]
#[cfg_attr(windows, no_mangle)]
pub unsafe extern "C" fn rustdesk_apply_port_forward_rule(data: *const u8, len: usize) -> bool {
    use crate::flutter::{push_global_event, sessions::get_session_by_peer_id};
    use hbb_common::rendezvous_proto::ConnType;

    let Ok((peer, flags)) =
        serde_json::from_slice::<(String, Vec<String>)>(std::slice::from_raw_parts(data, len))
    else {
        return false;
    };
    let flags: Vec<_> = flags.iter().map(String::as_str).collect();
    let Some((port, target)) = parse_rule(&flags) else {
        return false;
    };
    let Some(session) = get_session_by_peer_id(peer.clone(), ConnType::PORT_FORWARD) else {
        return false;
    };
    if session
        .sender
        .read()
        .unwrap()
        .as_ref()
        .map_or(true, |s| s.is_closed())
    {
        return false;
    }
    let port = i32::from(port);
    match target {
        Some((host, remote)) => session.add_port_forward(port, host.to_owned(), remote.into()),
        None => session.remove_port_forward(port),
    }
    let event = json!({"name": "port_forward_changed", "id": peer});
    push_global_event("port forward", event.to_string());
    let config = session.load_config();
    let saved = config.port_forwards.iter().find(|p| p.0 == port);
    match (saved, target) {
        (Some((_, host, remote)), Some((h, r))) => host == h && *remote == i32::from(r),
        (None, None) => true,
        _ => false,
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[cfg(feature = "flutter")]
    #[test]
    fn edit_requires_an_open_session() {
        let rule = br#"["missing-peer",["--remove","50001"]]"#;
        assert!(!unsafe { rustdesk_apply_port_forward_rule(rule.as_ptr(), rule.len()) });
    }

    #[test]
    fn open_with_password_remains_an_ordinary_open() {
        let args = ["--port-forward", "123", "--password", "--remove"].map(String::from);
        assert!(command(&args).is_none());
    }

    #[test]
    fn edit_one_mapping() {
        assert_eq!(
            parse_rule(&["--local-port", "50001", "--remote", "[::1]:3389"]),
            Some((50001, Some(("[::1]", 3389))))
        );
        assert_eq!(parse_rule(&["--remove", "50001"]), Some((50001, None)));
        assert_eq!(parse_rule(&["--remove", "0"]), None);
    }
}
