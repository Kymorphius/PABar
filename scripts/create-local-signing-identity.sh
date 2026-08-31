#!/bin/zsh

set -euo pipefail
umask 077

identity_name="PABar Local Development"
login_keychain="$(security default-keychain | sed -E 's/^ *"(.*)"$/\1/')"

if security find-identity -v -p codesigning "$login_keychain" 2>/dev/null | grep -Fq "\"$identity_name\""; then
  echo "A valid $identity_name identity already exists in the login keychain."
  exit 0
fi

temporary_directory="$(mktemp -d -t pabar-local-signing)"
chmod 700 "$temporary_directory"
temporary_passphrase="$(openssl rand -hex 32)"

cleanup() {
  if [[ -d "$temporary_directory" ]]; then
    find "$temporary_directory" -type f -exec rm -P {} + 2>/dev/null || true
    rmdir "$temporary_directory" 2>/dev/null || true
  fi
}
trap cleanup EXIT

openssl genpkey \
  -algorithm EC \
  -pkeyopt ec_paramgen_curve:P-256 \
  -aes-256-cbc \
  -pass pass:"$temporary_passphrase" \
  -out "$temporary_directory/key.pem" >/dev/null 2>&1

openssl req -new -x509 -sha256 -days 3650 \
  -key "$temporary_directory/key.pem" \
  -passin pass:"$temporary_passphrase" \
  -subj "/CN=$identity_name" \
  -addext "basicConstraints=critical,CA:TRUE" \
  -addext "keyUsage=critical,digitalSignature,keyCertSign" \
  -addext "extendedKeyUsage=critical,codeSigning" \
  -out "$temporary_directory/cert.pem" >/dev/null 2>&1

openssl pkcs12 -export -legacy \
  -out "$temporary_directory/$identity_name.p12" \
  -inkey "$temporary_directory/key.pem" \
  -passin pass:"$temporary_passphrase" \
  -in "$temporary_directory/cert.pem" \
  -passout pass:"$temporary_passphrase" \
  -name "$identity_name" >/dev/null 2>&1

security import "$temporary_directory/$identity_name.p12" \
  -k "$login_keychain" \
  -f pkcs12 \
  -P "$temporary_passphrase" \
  -x \
  -T /usr/bin/codesign

security add-trusted-cert \
  -r trustRoot \
  -p codeSign \
  -k "$login_keychain" \
  "$temporary_directory/cert.pem"

security find-identity -v -p codesigning "$login_keychain"
