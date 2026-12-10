#!/bin/bash
# One-time: create the self-signed "MediaStack Local Code Signing" identity in the login Keychain.
# A stable signing identity keeps MediaStack's privacy (TCC) grants across rebuilds.
set -euo pipefail
NAME="MediaStack Local Code Signing"
KEYCHAIN="$HOME/Library/Keychains/login.keychain-db"

if security find-certificate -c "$NAME" "$KEYCHAIN" >/dev/null 2>&1; then
  echo "identity already present: $NAME"
  exit 0
fi

T=$(mktemp -d)
trap 'rm -rf "$T"' EXIT
cat > "$T/req.cnf" <<EOF
[req]
distinguished_name = dn
prompt = no
x509_extensions = ext
[dn]
CN = $NAME
[ext]
basicConstraints = critical, CA:false
keyUsage = critical, digitalSignature
extendedKeyUsage = critical, codeSigning
subjectKeyIdentifier = hash
EOF

# /usr/bin/openssl (LibreSSL) writes PKCS#12 that `security import` accepts.
/usr/bin/openssl req -x509 -newkey rsa:2048 -nodes -days 3650 -config "$T/req.cnf" \
  -keyout "$T/key.pem" -out "$T/cert.pem" 2>/dev/null
PASS=$(/usr/bin/openssl rand -hex 16)
/usr/bin/openssl pkcs12 -export -inkey "$T/key.pem" -in "$T/cert.pem" -name "$NAME" \
  -out "$T/identity.p12" -passout "pass:$PASS"
security import "$T/identity.p12" -k "$KEYCHAIN" -P "$PASS" -T /usr/bin/codesign >/dev/null
echo "created: $NAME"
security find-certificate -c "$NAME" -Z "$KEYCHAIN" | grep SHA-256
