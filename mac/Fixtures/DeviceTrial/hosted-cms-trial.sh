#!/bin/bash
set -euo pipefail
# This specific qualification temporarily trusts a synthetic CA for code
# signing in the hosted, disposable CI VM's admin trust domain. Never run it
# on the owner's Mac, a self-hosted runner or a persistent machine.
test "${GITHUB_ACTIONS:-}" = true
test "${RUNNER_ENVIRONMENT:-}" = github-hosted
test -n "${RUNNER_TEMP:-}"
test -d "$RUNNER_TEMP"
here="$(cd -- "$(dirname -- "$0")" && pwd -P)"
mac="$(cd -- "$here/../.." && pwd -P)"
folder="$(mktemp -d "$RUNNER_TEMP/continuum-cms.XXXXXX")"
chmod 700 "$folder"
keychain="$folder/fixture.keychain-db"
root="$folder/root.pem"
trusted=0
created=0
root_hash=""
system_keychain="/Library/Keychains/System.keychain"
# A headless trust or keychain prompt must not hang the workflow.
bounded_security() {
    printf 'security operation: %s\n' "$1"
    python3 -c 'import subprocess, sys
try:
    sys.exit(subprocess.run(["/usr/bin/security", *sys.argv[1:]], timeout=20).returncode)
except subprocess.TimeoutExpired:
    print("security operation timed out", file=sys.stderr)
    sys.exit(124)' "$@"
}
# The user-domain add-trusted-cert asks for GUI consent on headless CI.
# Only the disposable hosted VM may perform these exact noninteractive admin
# operations; this does not grant trust on Rey's Mac. Never allow arbitrary
# command input or change trust for any preexisting root.
bounded_admin_security() {
    printf 'hosted admin security operation: %s\n' "$1"
    python3 -c 'import subprocess, sys
try:
    sys.exit(subprocess.run(["/usr/bin/sudo", "-n", "/usr/bin/security", *sys.argv[1:]], timeout=20).returncode)
except subprocess.TimeoutExpired:
    print("hosted admin security operation timed out", file=sys.stderr)
    sys.exit(124)' "$@"
}
cleanup() {
    status=$?
    trap - EXIT
    if [ "$trusted" -eq 1 ]; then
        bounded_admin_security remove-trusted-cert -d "$root" >/dev/null || status=1
        bounded_admin_security delete-certificate -Z "$root_hash" "$system_keychain" >/dev/null || status=1
    fi
    if [ "$created" -eq 1 ]; then
        bounded_security delete-keychain "$keychain" >/dev/null || status=1
    fi
    rm -rf -- "$folder"
    exit "$status"
}
trap cleanup EXIT
umask 077
password="$(/usr/bin/openssl rand -hex 24)"
nonce="$(/usr/bin/openssl rand -hex 8)"
cat > "$folder/root.conf" <<'EOF'
[req]
distinguished_name = dn
[dn]
[extensions]
basicConstraints = critical,CA:TRUE,pathlen:0
keyUsage = critical,keyCertSign,cRLSign
subjectKeyIdentifier = hash
EOF
cat > "$folder/leaf.conf" <<'EOF'
basicConstraints = critical,CA:FALSE
keyUsage = critical,digitalSignature
extendedKeyUsage = codeSigning
subjectKeyIdentifier = hash
authorityKeyIdentifier = keyid
EOF
/usr/bin/openssl genrsa -out "$folder/root.key" 2048 >/dev/null 2>&1
/usr/bin/openssl req -new -x509 -key "$folder/root.key" -out "$root" -days 2 -sha256 \
    -subj "/CN=Continuum Disposable Root $nonce" -config "$folder/root.conf" -extensions extensions
/usr/bin/openssl genrsa -out "$folder/leaf.key" 2048 >/dev/null 2>&1
/usr/bin/openssl req -new -key "$folder/leaf.key" -out "$folder/leaf.csr" \
    -subj "/CN=Continuum Disposable Code Signing $nonce/OU=FIXTURE"
/usr/bin/openssl x509 -req -in "$folder/leaf.csr" -CA "$root" -CAkey "$folder/root.key" -CAcreateserial \
    -out "$folder/leaf.pem" -days 2 -sha256 -extfile "$folder/leaf.conf"
/usr/bin/openssl x509 -in "$folder/leaf.pem" -outform der -out "$folder/leaf.der"
/usr/bin/openssl pkcs12 -export -inkey "$folder/leaf.key" -in "$folder/leaf.pem" -certfile "$root" \
    -out "$folder/fixture.p12" -passout "pass:$password"
bounded_security create-keychain -p "$password" "$keychain"
created=1
bounded_security unlock-keychain -p "$password" "$keychain"
bounded_security set-keychain-settings -lut 300 "$keychain"
bounded_security import "$folder/fixture.p12" -k "$keychain" -P "$password" -T /usr/bin/codesign
bounded_security set-key-partition-list -S apple-tool:,apple:,codesign: -s -k "$password" "$keychain" >/dev/null
# Destroy the generated raw keys before temporarily trusting the new root.
rm -f -- "$folder/root.key" "$folder/leaf.key" "$folder/fixture.p12"
# SHA-1 is used solely to select this unique generated certificate for cleanup.
root_hash="$(/usr/bin/openssl x509 -in "$root" -noout -fingerprint -sha1 | cut -d= -f2 | tr -d ':')"
[[ "$root_hash" =~ ^[0-9A-Fa-f]{40}$ ]]
# Only this disposable CA; code-signing policy only, no broad SSL trust.
# Record before the command so even a partial setup is subject to cleanup.
trusted=1
bounded_admin_security add-trusted-cert -d -r trustRoot -p codeSign -k "$system_keychain" "$root"
bash "$here/build.sh" "$folder"
cd "$mac"
CONTINUUM_CI_CMS_KEYCHAIN="$keychain" CONTINUUM_CI_CMS_CERT="$folder/leaf.der" \
CONTINUUM_CI_CMS_SOURCE_APP="$folder/DeviceTrial.app" \
    swift test --jobs 2 --filter StagedCodeCheckTests/testRealHostedCMSFixture
