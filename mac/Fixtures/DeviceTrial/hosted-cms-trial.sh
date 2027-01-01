#!/bin/bash
set -euo pipefail
# This specific qualification temporarily trusts a synthetic CA for code
# signing in the hosted, disposable CI user's trust settings. Never run it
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
cleanup() {
    status=$?
    trap - EXIT
    if [ "$trusted" -eq 1 ]; then
        bounded_security remove-trusted-cert "$root" >/dev/null || status=1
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
# Scoped to code-signing trust on the throwaway CI user's domain, never system
# trust. Record attempt before command, so cleanup also covers a partial error.
trusted=1
bounded_security add-trusted-cert -r trustRoot -p codeSign -k "$keychain" "$root"
rm -f -- "$folder/root.key" "$folder/leaf.key" "$folder/fixture.p12"
bash "$here/build.sh" "$folder"
cd "$mac"
CONTINUUM_CI_CMS_KEYCHAIN="$keychain" CONTINUUM_CI_CMS_CERT="$folder/leaf.der" \
CONTINUUM_CI_CMS_SOURCE_APP="$folder/DeviceTrial.app" \
    swift test --jobs 2 --filter StagedCodeCheckTests/testRealHostedCMSFixture
