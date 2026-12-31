#!/bin/zsh
# Creates a self-signed code-signing identity ("Dict Local Signing") in the login keychain.
# Signing every build with the same certificate keeps the Accessibility (TCC) grant across rebuilds;
# ad-hoc signatures change on every build and invalidate it.
set -euo pipefail
NAME="Dict Local Signing"

if security find-certificate -c "$NAME" >/dev/null 2>&1; then
  echo "· '$NAME' already exists"
  exit 0
fi

TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT
cat > "$TMP/cert.cnf" <<CNF
[req]
distinguished_name = dn
x509_extensions = ext
prompt = no
[dn]
CN = $NAME
[ext]
basicConstraints = critical,CA:false
keyUsage = critical,digitalSignature
extendedKeyUsage = critical,codeSigning
CNF

# /usr/bin/openssl (LibreSSL) writes a PKCS#12 that `security import` accepts.
/usr/bin/openssl req -x509 -newkey rsa:2048 -nodes -days 3650 \
  -config "$TMP/cert.cnf" -keyout "$TMP/key.pem" -out "$TMP/cert.pem" 2>/dev/null
/usr/bin/openssl pkcs12 -export -inkey "$TMP/key.pem" -in "$TMP/cert.pem" \
  -name "$NAME" -out "$TMP/id.p12" -passout pass:dict
security import "$TMP/id.p12" -k ~/Library/Keychains/login.keychain-db -P dict -T /usr/bin/codesign
echo "✓ created '$NAME' in the login keychain"
