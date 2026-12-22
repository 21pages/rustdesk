use hbb_common::{get_uuid, log, machine_uid, try_cache_machine_uid, uuid};
use std::{
    error::Error,
    fs::OpenOptions,
    io::{self, Write},
    process::Command,
    thread,
    time::{Duration, Instant},
};
use winreg::{
    enums::{HKEY_CURRENT_USER, HKEY_LOCAL_MACHINE, REG_CREATED_NEW_KEY},
    RegKey,
};

// From winapi 0.3.9. The standalone probe has no dependency on RustDesk UI features.
#[link(name = "user32")]
extern "system" {
    fn GetSystemMetrics(index: i32) -> i32;
}
const SM_SHUTTINGDOWN: i32 = 0x2000;
const ERROR_WRITE_PROTECT: u32 = 19;
extern "C" {
    fn is_local_system() -> i32;
}
const TRUE: i32 = 1;
include!("startup.rs");

type Result<T> = std::result::Result<T, Box<dyn Error>>;

#[link(name = "advapi32")]
extern "system" {
    fn RegOverridePredefKey(key: isize, replacement: isize) -> i32;
}

// Windows maps HKLM for this process only. All test writes use the private HKCU handle.
fn map_local_machine(root: Option<&RegKey>) -> io::Result<()> {
    let handle = root.map_or(0, |k| k.raw_handle() as isize);
    let status = unsafe { RegOverridePredefKey(HKEY_LOCAL_MACHINE as isize, handle) };
    if status != 0 {
        return Err(io::Error::from_raw_os_error(status));
    }
    Ok(())
}

struct Warnings(std::sync::Mutex<Vec<String>>);
static WARNINGS: Warnings = Warnings(std::sync::Mutex::new(Vec::new()));

impl log::Log for Warnings {
    fn enabled(&self, _: &log::Metadata) -> bool {
        true
    }
    fn log(&self, record: &log::Record) {
        if record.level() == log::Level::Warn {
            self.0.lock().unwrap().push(record.args().to_string());
        }
    }
    fn flush(&self) {}
}

fn cache_tests(mode: &str) -> Result<()> {
    let original = machine_uid::get()?;
    assert!(!original.is_empty());
    let user = RegKey::predef(HKEY_CURRENT_USER);
    let path = format!(r"Software\HbbUidTest-{}", std::process::id());
    let (root, created) = user.create_subkey(&path)?;
    assert_eq!(created, REG_CREATED_NEW_KEY);

    let run = std::panic::catch_unwind(|| -> Result<()> {
        match mode {
            "validate" => {
                assert!(!hbb_common::cache_machine_uid(String::new()));
                assert!(!hbb_common::cache_machine_uid("invalid".into()));
                assert!(hbb_common::cache_machine_uid(original.clone()));
                assert!(hbb_common::cache_machine_uid(
                    uuid::Uuid::new_v4().to_string()
                ));
                assert!(get_uuid() == original.as_bytes());
                println!("PASS malformed and empty values ignored, initialized cache retained");
            }
            "inheritance" => {
                assert!(!is_root());
                prepare_service_machine_uid();
                assert!(std::env::var(SERVICE_MACHINE_UID_ENV)? == original);
                map_local_machine(Some(&root))?;
                prepare_service_machine_uid();
                assert!(std::env::var_os(SERVICE_MACHINE_UID_ENV).is_none());
                std::env::set_var(SERVICE_MACHINE_UID_ENV, &original);
                assert!(prepare_server_start());
                assert!(std::env::var_os(SERVICE_MACHINE_UID_ENV).is_none());
                assert_eq!(try_cache_machine_uid().unwrap_err().raw_os_error(), Some(2));
                map_local_machine(None)?;
                std::env::set_var(SERVICE_MACHINE_UID_ENV, uuid::Uuid::new_v4().to_string());
                assert!(prepare_server_start());
                assert!(std::env::var_os(SERVICE_MACHINE_UID_ENV).is_none());
                assert!(get_uuid() == original.as_bytes());
                println!("PASS failed service read clears stale value, non-SYSTEM ignores inherited UID, local wins");
            }
            "startup" => {
                map_local_machine(Some(&root))?;
                assert_eq!(try_cache_machine_uid().unwrap_err().raw_os_error(), Some(2));
                assert!(prepare_server_start());
                map_local_machine(None)?;
                assert!(prepare_server_start());
                assert!(get_uuid() == original.as_bytes());
                println!("PASS client startup on Windows error 2, followed by a normal read");
            }
            "empty-existing" => {
                let (key, _) = root.create_subkey(r"SOFTWARE\Microsoft\Cryptography")?;
                key.set_value("MachineGuid", &"")?;
                map_local_machine(Some(&root))?;
                assert!(machine_uid::get()?.is_empty());
                assert!(get_uuid().is_empty());
                map_local_machine(None)?;
                assert!(machine_uid::get()? == original);
                assert!(!try_cache_machine_uid()?);
                assert!(get_uuid().is_empty());
                println!(
                    "PASS preexisting empty get_uuid cache stays empty after registry recovery"
                );
                return Ok(());
            }
            "recover" => {
                log::set_logger(&WARNINGS).unwrap();
                log::set_max_level(log::LevelFilter::Warn);
                map_local_machine(Some(&root))?;
                let err = try_cache_machine_uid().unwrap_err();
                assert_eq!(err.kind(), io::ErrorKind::NotFound);
                assert_eq!(err.raw_os_error(), Some(2));
                println!("PASS missing registry key -> original Windows error 2");
                let (key, _) = root.create_subkey(r"SOFTWARE\Microsoft\Cryptography")?;
                assert_eq!(try_cache_machine_uid().unwrap_err().raw_os_error(), Some(2));
                assert_eq!(WARNINGS.0.lock().unwrap().len(), 1);
                thread::sleep(Duration::from_millis(5100));
                assert_eq!(try_cache_machine_uid().unwrap_err().raw_os_error(), Some(2));
                {
                    let logs = WARNINGS.0.lock().unwrap();
                    assert_eq!(logs.len(), 2);
                    assert!(
                        logs[0].contains("Failed to get machine uid")
                            && logs[0].contains("os error 2")
                    );
                    assert!(logs[1].ends_with("(x2)"));
                }
                println!("PASS missing registry value -> Windows error 2 and 5 s warning throttle");
                for value in ["", "  \t "] {
                    key.set_value("MachineGuid", &value)?;
                    assert!(machine_uid::get()?.is_empty());
                    assert!(!try_cache_machine_uid()?);
                }
                println!("PASS empty and whitespace -> Ok(false)");
                map_local_machine(None)?;
                assert!(try_cache_machine_uid()?);
                assert!(get_uuid() == original.as_bytes());
                println!(
                    "PASS same process recovered real MachineGuid after error and empty values"
                );
            }
            "warm" => assert!(try_cache_machine_uid()?),
            "reverse" => assert!(get_uuid() == original.as_bytes()),
            "parallel" => {
                let barrier = std::sync::Barrier::new(8);
                thread::scope(|scope| {
                    for _ in 0..8 {
                        scope.spawn(|| {
                            barrier.wait();
                            assert!(try_cache_machine_uid().unwrap());
                            assert!(get_uuid() == original.as_bytes());
                        });
                    }
                });
                println!("PASS eight concurrent callers");
            }
            _ => return Err("unknown mode".into()),
        }
        map_local_machine(Some(&root))?;
        assert!(machine_uid::get().map_or(true, |v| v.is_empty()));
        assert!(try_cache_machine_uid()?);
        assert!(get_uuid() == original.as_bytes());
        map_local_machine(None)?;
        assert!(machine_uid::get()? == original);
        println!("PASS {mode} cached value survives unavailable registry");
        Ok(())
    });
    map_local_machine(None)?;
    drop(root);
    user.delete_subkey_all(&path)?;
    run.map_err(|_| "cache test failed")?
}

fn service(dir: &str) -> Result<()> {
    assert!(is_root());
    prepare_service_machine_uid();
    assert!(std::env::var(SERVICE_MACHINE_UID_ENV)? == machine_uid::get()?);
    for mode in ["cold", "warm"] {
        Command::new(std::env::current_exe()?)
            .arg(format!("watch-{mode}"))
            .arg(std::path::Path::new(dir).join(format!("{mode}.txt")))
            .spawn()?;
    }
    Ok(())
}

fn watch(mode: &str, path: &str) -> Result<()> {
    assert!(is_root());
    let mut file = OpenOptions::new().create_new(true).write(true).open(path)?;
    let expected = machine_uid::get()?;
    assert!(!expected.is_empty());
    assert!(std::env::var(SERVICE_MACHINE_UID_ENV)? == expected);
    log::set_logger(&WARNINGS).unwrap();
    log::set_max_level(log::LevelFilter::Warn);
    let warm = mode == "watch-warm";
    if warm {
        // A valid but different fallback must never outrank a successful local read.
        std::env::set_var(SERVICE_MACHINE_UID_ENV, uuid::Uuid::new_v4().to_string());
        assert!(prepare_server_start());
        assert!(std::env::var_os(SERVICE_MACHINE_UID_ENV).is_none());
        assert!(get_uuid() == expected.as_bytes());
        assert!(Command::new(std::env::current_exe()?)
            .arg("clean-child")
            .status()?
            .success());
    }
    writeln!(file, "ready pid={} warm={warm}", std::process::id())?;
    file.sync_data()?;
    let start = Instant::now();
    while start.elapsed() < Duration::from_secs(180) {
        if let Err(err) = machine_uid::get() {
            let raw = err
                .downcast_ref::<io::Error>()
                .and_then(io::Error::raw_os_error);
            let since = Instant::now();
            let allowed = warm || prepare_server_start();
            let cleared = std::env::var_os(SERVICE_MACHINE_UID_ENV).is_none();
            let same = allowed
                && matches!(try_cache_machine_uid(), Ok(true))
                && get_uuid() == expected.as_bytes();
            let service = WARNINGS
                .0
                .lock()
                .unwrap()
                .iter()
                .any(|s| s.contains("using service cache"));
            let passed = raw == Some(19) && cleared && same && service != warm;
            writeln!(file, "raw={} service={service} cleared={cleared} same={same} passed={passed} elapsedMs={}",
                raw.unwrap_or(0), since.elapsed().as_millis())?;
            file.sync_data()?;
            return Ok(());
        }
        thread::sleep(Duration::from_millis(20));
    }
    Err("timeout awaiting a real Windows registry failure".into())
}

fn main() -> Result<()> {
    let mut args = std::env::args().skip(1);
    let mode = args.next().ok_or("missing test mode")?;
    match mode.as_str() {
        "parent" => service(&args.next().ok_or("missing directory")?),
        "watch-warm" | "watch-cold" => watch(&mode, &args.next().ok_or("missing output path")?),
        "clean-child" => {
            assert!(std::env::var_os(SERVICE_MACHINE_UID_ENV).is_none());
            Ok(())
        }
        _ => cache_tests(&mode),
    }
}
