use hbb_common::{
    anyhow::{anyhow, ensure, Context},
    ResultType,
};
use serde_json::{json, Value};
use std::{collections::HashMap, net::Ipv6Addr, num::NonZeroU16};

#[cfg(all(windows, feature = "flutter"))]
pub(crate) fn action() -> Option<crate::core_main::CoreMainAction> {
    use crate::core_main::CoreMainAction;
    let mut args = std::env::args().skip(1);
    if args.next()?.as_str() != "--port-forward" {
        return None;
    }
    match parse(&args.collect::<Vec<_>>()) {
        Ok(None) => None,
        Ok(Some(params)) => {
            let action = if params["rule"].get("remotePort").is_some() {
                "--port-forward-rule"
            } else {
                "--remove-port-forward-rule"
            };
            Some(CoreMainAction::StartUi(vec![
                action.into(),
                params.to_string(),
            ]))
        }
        Err(err) => Some(CoreMainAction::ExitFailure(err)),
    }
}

fn port(arg: &str) -> ResultType<u16> {
    Ok(arg
        .parse::<NonZeroU16>()
        .context("Expected port 1-65535")?
        .get())
}

fn parse(args: &[String]) -> ResultType<Option<Value>> {
    let Some((id, options)) = args.split_first() else {
        return Ok(None);
    };
    ensure!(
        !matches!(id.as_str(), "--local-port" | "--remote" | "--remove"),
        "Missing peer ID"
    );
    let mut values = HashMap::new();
    let (mut relay, mut approval, mut invalid) = (false, false, false);
    let mut options = options.iter().map(String::as_str);
    while let Some(key) = options.next() {
        match key {
            "--relay" => relay = true,
            "--request-approval" => approval = true,
            "--no-server" | "--elevate" | "--run-as-system" | "--quick_support" => {}
            "--remote" | "--local-port" | "--password" | "--remove" => {
                let value = options.next();
                invalid |= value.is_none() || values.contains_key(key);
                values.insert(key, value.unwrap_or_default());
            }
            _ => invalid = true,
        }
    }
    if !values.keys().any(|key| *key != "--password") {
        return Ok(None);
    }
    ensure!(
        !invalid && !id.is_empty() && !id.starts_with("--"),
        "Invalid port forwarding arguments"
    );
    let rule = match (
        values.get("--remove"),
        values.get("--local-port"),
        values.get("--remote"),
    ) {
        (Some(local), None, None) => json!({"localPort": port(local)?}),
        (None, Some(local), Some(remote)) => {
            let (host, service) = remote
                .rsplit_once(':')
                .context("Expected --remote host:port")?;
            if let Some(ip) = host.strip_prefix('[').and_then(|h| h.strip_suffix(']')) {
                ip.parse::<Ipv6Addr>().context("Invalid IPv6 address")?;
            } else {
                ensure!(
                    !host.is_empty()
                        && !host
                            .chars()
                            .any(|c| c.is_whitespace() || ":/?#@[]".contains(c)),
                    "Invalid remote host"
                );
            }
            json!({"localPort": port(local)?, "remoteHost": host, "remotePort": port(service)?})
        }
        _ => {
            return Err(anyhow!(
                "Use --local-port PORT --remote HOST:PORT or --remove PORT"
            ))
        }
    };
    let suffix = format!(".{}", crate::get_app_name().to_lowercase());
    let id = id.strip_suffix(&suffix).unwrap_or(id);
    ensure!(!id.is_empty(), "Missing peer ID");
    Ok(Some(json!({
        "id": id, "forceRelay": relay, "password": if approval { None } else { values.get("--password") },
        "loginMethod": if approval { "request-approval" } else { "" }, "rule": rule
    })))
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn rule_arguments_preserve_destinations_and_connection_options() {
        let args = |opts: &[&str]| {
            let mut v = vec![String::from("123456789")];
            v.extend(opts.iter().map(|arg| arg.to_string()));
            parse(&v)
        };
        let cmd = args(&[
            "--remote",
            "[::1]:3389",
            "--password",
            "a&b",
            "--local-port",
            "50001",
            "--relay",
        ])
        .unwrap()
        .unwrap();
        assert_eq!(
            cmd["rule"],
            json!({"localPort": 50001, "remoteHost": "[::1]", "remotePort": 3389})
        );
        assert_eq!(cmd["password"], "a&b");
        assert_eq!(cmd["forceRelay"], true);
        assert_eq!(
            args(&["--remove", "50001"]).unwrap().unwrap()["rule"],
            json!({"localPort": 50001})
        );
        assert!(args(&["--password", "--remove"]).unwrap().is_none());
        assert!(args(&["--local-port", "0", "--remote", "server:22"]).is_err());
        assert!(args(&["--local-port", "50001", "--remote", "server:65536"]).is_err());
        assert!(args(&["--remove", "50001", "--remote", "server:22"]).is_err());
    }
}
