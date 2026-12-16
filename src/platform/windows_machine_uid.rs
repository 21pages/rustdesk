#[cfg(windows)]
pub(crate) fn prepare_server_start() -> bool {
    use winapi::um::winuser::{GetSystemMetrics, SM_SHUTTINGDOWN};

    let start = can_start_server(hbb_common::try_cache_machine_uid, || unsafe {
        GetSystemMetrics(SM_SHUTTINGDOWN) != 0
    });
    if !start {
        hbb_common::log::warn!(
            "[MachineGuid] skipping server startup during session shutdown after failed reads"
        );
    }
    start
}

fn can_start_server(
    mut cache_uid: impl FnMut() -> bool,
    session_ending: impl FnOnce() -> bool,
) -> bool {
    for attempt in 0..3 {
        if attempt > 0 {
            std::thread::sleep(std::time::Duration::from_millis(50));
        }
        if cache_uid() {
            return true;
        }
    }
    // The fallback key can make Config::load treat a valid encrypted ID as unreadable.
    !session_ending()
}

#[cfg(test)]
mod tests {
    use super::can_start_server;

    #[test]
    fn shutdown_without_machine_uid_stops_before_loading_the_id() {
        assert!(!can_start_server(|| false, || true));
    }

    #[test]
    fn transient_read_failure_can_recover_during_shutdown() {
        let mut reads = [false, true].into_iter();
        assert!(can_start_server(|| reads.next().unwrap(), || true));
    }

    #[test]
    fn missing_machine_uid_still_allows_normal_startup() {
        assert!(can_start_server(|| false, || false));
    }
}
