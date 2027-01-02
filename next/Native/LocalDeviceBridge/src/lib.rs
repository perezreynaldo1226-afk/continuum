//! Owner-authorized, local, exact-certificate lockdown trial. No pairing
//! creation, discovery, fallback, key export or app deletion. The modern
//! RPPairing route is deliberately NOT treated as equivalent authentication.
use idevice::{
    Idevice, IdeviceService, IdeviceError,
    pairing_file::PairingFile, provider::{IdeviceProvider, TcpProvider},
    services::{lockdown::LockdownClient, installation_proxy::InstallationProxyClient},
};
use std::{ffi::{CStr, c_char}, ptr, slice, time::Duration};
use tokio::runtime::{Builder, Runtime};
use tokio::time::timeout;

const OK: i32 = 0;
const REFUSED: i32 = 1;
const TIMEOUT: i32 = 2;
const DISABLED: i32 = 3;
const BUFFER: i32 = 4;
const UNCERTAIN: i32 = 5;
const MAX_PAIRING: usize = 256 * 1024;
const QUERY_TIMEOUT: Duration = Duration::from_secs(15);
const ID_PREFIX: &str = "org.continuum.next.sentinel.";

pub struct ContinuumLocalSession {
    runtime: Runtime,
    provider: TcpProvider,
    lockdown: LockdownClient,
    expected: String,
    valid: bool,
    attempted: bool,
}

fn refused() -> IdeviceError {
    IdeviceError::UnexpectedResponse("Continuum local trial refused".into())
}

fn identifier_ok(s: &str) -> bool {
    s.starts_with(ID_PREFIX) && s.len() > ID_PREFIX.len() && s.len() <= 155 &&
        s[ID_PREFIX.len()..].bytes().all(|b| b.is_ascii_alphanumeric())
}

fn udid_ok(s: &str) -> bool {
    (s.len() == 40 && s.bytes().all(|b| b.is_ascii_hexdigit())) ||
        (s.len() == 25 && s.bytes().enumerate().all(|(i,b)|
            if i == 8 { b == b'-' } else { b.is_ascii_hexdigit() }))
}

// All callers are our native wrapper, which supplies valid terminated pointers.
// Never print, serialize or return the pairing material or underlying errors.
unsafe fn input<'a>(p: *const c_char, max: usize) -> Result<&'a str, i32> {
    if p.is_null() { return Err(REFUSED); }
    let s = unsafe { CStr::from_ptr(p) }.to_str().map_err(|_| REFUSED)?;
    if s.is_empty() || s.len() > max { return Err(REFUSED); }
    Ok(s)
}

unsafe fn output(s: &str, p: *mut c_char, cap: usize) -> i32 {
    if p.is_null() || cap <= s.len() { return BUFFER; }
    unsafe {
        ptr::copy_nonoverlapping(s.as_ptr(), p.cast::<u8>(), s.len());
        *p.add(s.len()) = 0;
    }
    OK
}

async fn peer(lockdown: &mut LockdownClient, expected: &str) -> Result<String, IdeviceError> {
    let value = lockdown.get_value(Some("UniqueDeviceID"), None).await?;
    let actual = value.as_string().ok_or_else(refused)?;
    if !udid_ok(actual) || actual != expected { return Err(refused()); }
    Ok(actual.into())
}

// Use only a service explicitly offering SSL; the default upstream helper
// permits non-SSL services. Pin the same pair-record peer on all sockets.
async fn secure_service(lockdown: &mut LockdownClient, provider: &TcpProvider,
                        service: &str) -> Result<Idevice, IdeviceError> {
    let (port, ssl) = lockdown.start_service(service).await?;
    if port == 0 || !ssl { return Err(refused()); }
    let mut connection = provider.connect(port).await?;
    connection.start_session(&provider.pairing_file, false).await?;
    Ok(connection)
}

async fn lookup(lockdown: &mut LockdownClient, provider: &TcpProvider, expected: &str,
                identifier: &str) -> Result<(String, String), IdeviceError> {
    peer(lockdown, expected).await?;
    let socket = secure_service(lockdown, provider, "com.apple.mobile.installation_proxy").await?;
    let mut service = InstallationProxyClient::new(socket);
    let apps = service.get_apps(Some("User"), Some(vec![identifier.into()])).await?;
    if apps.len() != 1 { return Err(refused()); }
    let app = apps.get(identifier).and_then(|v| v.as_dictionary()).ok_or_else(refused)?;
    if app.get("CFBundleIdentifier").and_then(|v| v.as_string()) != Some(identifier) {
        return Err(refused());
    }
    let version = app.get("CFBundleShortVersionString").and_then(|v| v.as_string()).ok_or_else(refused)?;
    let build = app.get("CFBundleVersion").and_then(|v| v.as_string()).ok_or_else(refused)?;
    if !matches!((version, build), ("1.2", "3") | ("1.3", "4")) { return Err(refused()); }
    let result = (version.to_owned(), build.to_owned());
    service.shutdown().await?;
    peer(lockdown, expected).await?;
    Ok(result)
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn clb_open(pairing: *const u8, length: usize, expected: *const c_char,
                                    out: *mut *mut ContinuumLocalSession) -> i32 {
    if out.is_null() { return REFUSED; }
    unsafe { *out = ptr::null_mut(); }
    if pairing.is_null() || length == 0 || length > MAX_PAIRING { return REFUSED; }
    let expected = match unsafe { input(expected, 40) } {
        Ok(s) if udid_ok(s) => s.to_owned(), _ => return REFUSED,
    };
    let bytes = unsafe { slice::from_raw_parts(pairing, length) };
    let pair = match PairingFile::from_bytes(bytes) {
        Ok(p) if p.udid.as_deref().is_none_or(|v| v == expected.as_str()) => p,
        _ => return REFUSED,
    };
    // Deliberately one fixed, owner-configured trial endpoint. No arbitrary
    // host/port, scan, DNS, network fallback, or automatic pairing.
    let provider = TcpProvider {
        addr: std::net::IpAddr::V4(std::net::Ipv4Addr::new(10, 7, 0, 1)),
        scope_id: None, pairing_file: pair, label: "ContinuumLocalTrial".into(),
    };
    let runtime = match Builder::new_current_thread().enable_all().build() {
        Ok(r) => r, Err(_) => return REFUSED,
    };
    let established = runtime.block_on(async {
        timeout(QUERY_TIMEOUT, async {
            let mut lockdown = LockdownClient::connect(&provider).await?;
            // The pinned version requires EnableSessionSSL and validates exact
            // pair-record certificate + TLS handshake signature.
            if lockdown.start_session(&provider.pairing_file).await? { return Err(refused()); }
            peer(&mut lockdown, &expected).await?;
            Ok::<_, IdeviceError>(lockdown)
        }).await
    });
    match established {
        Ok(Ok(lockdown)) => {
            let result = ContinuumLocalSession { runtime, provider, lockdown, expected, valid: true, attempted: false };
            unsafe { *out = Box::into_raw(Box::new(result)); }
            OK
        }
        Ok(Err(_)) => REFUSED,
        Err(_) => TIMEOUT,
    }
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn clb_peer(session: *mut ContinuumLocalSession,
                                    buffer: *mut c_char, cap: usize) -> i32 {
    let Some(s) = (unsafe { session.as_mut() }) else { return REFUSED; };
    if !s.valid { return REFUSED; }
    match s.runtime.block_on(async { timeout(QUERY_TIMEOUT, peer(&mut s.lockdown, &s.expected)).await }) {
        Ok(Ok(actual)) => unsafe { output(&actual, buffer, cap) },
        Ok(Err(_)) => { s.valid = false; REFUSED }
        Err(_) => { s.valid = false; TIMEOUT }
    }
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn clb_lookup(session: *mut ContinuumLocalSession, identifier: *const c_char,
    version: *mut c_char, vcap: usize, build: *mut c_char, bcap: usize) -> i32 {
    let Some(s) = (unsafe { session.as_mut() }) else { return REFUSED; };
    if !s.valid { return REFUSED; }
    let id = match unsafe { input(identifier, 155) } {
        Ok(id) if identifier_ok(id) => id, _ => return REFUSED,
    };
    let result = s.runtime.block_on(async {
        timeout(QUERY_TIMEOUT, lookup(&mut s.lockdown, &s.provider, &s.expected, id)).await
    });
    match result {
        Ok(Ok((v,b))) => {
            let result = unsafe { output(&v, version, vcap) };
            if result != OK { return result; }
            unsafe { output(&b, build, bcap) }
        }
        Ok(Err(_)) => { s.valid = false; REFUSED }
        Err(_) => { s.valid = false; TIMEOUT }
    }
}

#[cfg(feature = "sentinel-upgrade")]
mod upgrade;

#[unsafe(no_mangle)]
pub unsafe extern "C" fn clb_upgrade(session: *mut ContinuumLocalSession, app: *const c_char,
                                    identifier: *const c_char, staging_uuid: *const c_char) -> i32 {
    let Some(s) = (unsafe { session.as_mut() }) else { return REFUSED; };
    if !s.valid || s.attempted { return REFUSED; }
    s.attempted = true;
    #[cfg(not(feature = "sentinel-upgrade"))]
    {
        let _ = (app, identifier, staging_uuid);
        DISABLED
    }
    #[cfg(feature = "sentinel-upgrade")]
    {
        let id = match unsafe { input(identifier, 155) } {
            Ok(id) if identifier_ok(id) => id, _ => return REFUSED,
        };
        let path = match unsafe { input(app, 4096) } { Ok(x) => x, Err(_) => return REFUSED };
        let nonce = match unsafe { input(staging_uuid, 36) } {
            Ok(x) if upgrade::nonce_ok(x) => x, _ => return REFUSED,
        };
        let result = s.runtime.block_on(async {
            timeout(Duration::from_secs(120), upgrade::replace(
                &mut s.lockdown, &s.provider, &s.expected, std::path::Path::new(path), id, nonce)).await
        });
        // Regardless of response, don't send again. The Swift journal and
        // post-relaunch readback are the only completion policy.
        s.valid = false;
        match result { Ok(Ok(())) => OK, _ => UNCERTAIN }
    }
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn clb_close(session: *mut ContinuumLocalSession) {
    if !session.is_null() {
        // Dropping the runtime and sockets closes connections. No unpair request.
        drop(unsafe { Box::from_raw(session) });
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn bounded_identifiers_and_udids() {
        assert!(identifier_ok("org.continuum.next.sentinel.ABCDE12345"));
        assert!(!identifier_ok("org.continuum.next.sentinel."));
        assert!(!identifier_ok("org.continuum.next.sentinel.A/../B"));
        assert!(udid_ok("00008030-001C195A2222802E"));
        assert!(!udid_ok("not-an-udid"));
    }
    #[test]
    fn null_arguments_refused_without_io() {
        unsafe {
            assert_eq!(clb_open(ptr::null(), 0, ptr::null(), ptr::null_mut()), REFUSED);
            assert_eq!(clb_lookup(ptr::null_mut(), ptr::null(), ptr::null_mut(), 0, ptr::null_mut(), 0), REFUSED);
        }
    }
}
