//! Experimental developer-bundle upload/upgrade. Built only with the
//! sentinel-upgrade feature, after read-only route qualification.
use super::{lookup, peer, refused, secure_service};
use idevice::{
    IdeviceError, IdeviceService, provider::TcpProvider,
    services::{afc::{AfcClient, errors::AfcError, opcode::AfcFopenMode},
        installation_proxy::InstallationProxyClient, lockdown::LockdownClient},
};
use std::{fs, io::Read, os::unix::fs::MetadataExt, path::{Path, PathBuf}};

const MAX_BYTES: u64 = 64 * 1024 * 1024;
const MAX_ENTRIES: usize = 1024;

pub(super) fn nonce_ok(s: &str) -> bool {
    s.len() == 36 && s.bytes().enumerate().all(|(i,b)|
        if matches!(i, 8 | 13 | 18 | 23) { b == b'-' } else { b.is_ascii_hexdigit() })
}

fn name_ok(name: &str) -> bool {
    !name.is_empty() && name != "." && name != ".." && name.len() <= 255 &&
        !name.chars().any(|c| matches!(c, '/' | '\\' | '\0'))
}

fn read_regular(path: &Path, limit: u64) -> Result<Vec<u8>, IdeviceError> {
    let before = fs::symlink_metadata(path)?;
    if !before.is_file() || before.nlink() != 1 || before.len() > limit { return Err(refused()); }
    let file = fs::File::open(path)?;
    let opened = file.metadata()?;
    if !opened.is_file() || opened.nlink() != 1 || opened.ino() != before.ino() ||
        opened.dev() != before.dev() || opened.len() != before.len() { return Err(refused()); }
    let mut data = Vec::new();
    file.take(limit + 1).read_to_end(&mut data)?;
    if data.len() as u64 != before.len() { return Err(refused()); }
    Ok(data)
}

fn validate_bundle(app: &Path, identifier: &str) -> Result<(), IdeviceError> {
    if !app.is_absolute() || app.extension().and_then(|s| s.to_str()) != Some("app") ||
        !fs::symlink_metadata(app)?.is_dir() { return Err(refused()); }
    let info = read_regular(&app.join("Info.plist"), 64 * 1024)?;
    let plist = plist::Value::from_reader(std::io::Cursor::new(info))?;
    let dict = plist.as_dictionary().ok_or_else(refused)?;
    if dict.get("CFBundleIdentifier").and_then(|v| v.as_string()) != Some(identifier) ||
       dict.get("CFBundleShortVersionString").and_then(|v| v.as_string()) != Some("1.3") ||
       dict.get("CFBundleVersion").and_then(|v| v.as_string()) != Some("4") { return Err(refused()); }
    Ok(())
}

// Own a fresh remote subtree exclusively. Never reuse, overwrite or delete
// another tool's staging. A failed/uncertain attempt leaves that tree intact.
async fn upload(afc: &mut AfcClient, app: &Path, remote: &str) -> Result<(), IdeviceError> {
    let base = afc.get_file_info("PublicStaging").await?;
    if base.st_ifmt != "S_IFDIR" { return Err(refused()); }
    match afc.get_file_info(remote).await {
        Err(IdeviceError::Afc(AfcError::ObjectNotFound)) => (),
        _ => return Err(refused()),
    }
    afc.mk_dir(remote).await?;
    let mut pending: Vec<(PathBuf, String)> = vec![(app.to_owned(), remote.into())];
    let mut total = 0u64;
    let mut entries = 0usize;
    while let Some((directory, dest)) = pending.pop() {
        for entry in fs::read_dir(directory)? {
            let entry = entry?;
            entries += 1;
            if entries > MAX_ENTRIES { return Err(refused()); }
            let name = entry.file_name().into_string().map_err(|_| refused())?;
            if !name_ok(&name) { return Err(refused()); }
            let local = entry.path();
            let remote_child = format!("{dest}/{name}");
            if remote_child.len() > 1024 { return Err(refused()); }
            let metadata = fs::symlink_metadata(&local)?;
            if metadata.is_dir() {
                afc.mk_dir(remote_child.clone()).await?;
                pending.push((local, remote_child));
            } else if metadata.is_file() {
                let data = read_regular(&local, MAX_BYTES - total)?;
                total += data.len() as u64;
                let mut descriptor = afc.open(remote_child, AfcFopenMode::WrOnly).await?;
                for chunk in data.chunks(64 * 1024) { descriptor.write_entire(chunk).await?; }
                descriptor.close().await?;
            } else {
                return Err(refused());
            }
        }
    }
    if entries == 0 || total == 0 { return Err(refused()); }
    Ok(())
}

pub(super) async fn replace(lockdown: &mut LockdownClient, provider: &TcpProvider, expected: &str,
    app: &Path, identifier: &str, nonce: &str) -> Result<(), IdeviceError> {
    validate_bundle(app, identifier)?;
    if lookup(lockdown, provider, expected, identifier).await? != ("1.2".into(), "3".into()) {
        return Err(refused());
    }
    let remote = format!("PublicStaging/continuum-{nonce}.app");
    let socket = secure_service(lockdown, provider, "com.apple.afc").await?;
    let mut afc = AfcClient::new(socket);
    upload(&mut afc, app, &remote).await?;
    afc.shutdown().await?;
    if lookup(lockdown, provider, expected, identifier).await? != ("1.2".into(), "3".into()) {
        return Err(refused());
    }
    peer(lockdown, expected).await?;
    let socket = secure_service(lockdown, provider, "com.apple.mobile.installation_proxy").await?;
    let mut service = InstallationProxyClient::new(socket);
    let mut options = plist::Dictionary::new();
    options.insert("PackageType".into(), plist::Value::String("Developer".into()));
    // Exactly one Upgrade command; no uninstall, Install fallback or retries.
    service.upgrade(remote, Some(plist::Value::Dictionary(options))).await?;
    service.shutdown().await?;
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn staging_names_cannot_escape() {
        assert!(nonce_ok("01234567-89ab-cdef-0123-456789abcdef"));
        assert!(!nonce_ok("../01234567-89ab-cdef-0123-456789abcdef"));
        assert!(name_ok("Info.plist"));
        assert!(!name_ok("../Info.plist"));
        assert!(!name_ok(".."));
    }
}
