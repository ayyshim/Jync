#!/usr/bin/env bash
set -euo pipefail

# Creates a persistent 10-year local self-signed Code Signing certificate ("Jync Local Dev")
# in your macOS login Keychain so macOS TCC keeps Accessibility and Screen Recording
# permissions granted across every Jync rebuild/update.

CERT_NAME="${JYNC_SIGN_IDENTITY:-Jync Local Dev}"
KEYCHAIN="$HOME/Library/Keychains/login.keychain-db"
SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
APP_DIR="$SCRIPT_DIR/dist/Jync.app"

if security find-identity -v -p codesigning 2>/dev/null | grep -Fq "\"$CERT_NAME\""; then
    echo "Certificate \"$CERT_NAME\" is already installed and trusted for code signing."
else
    TMP_DIR="$(mktemp -d)"
    trap 'rm -rf "$TMP_DIR"' EXIT

    cat > "$TMP_DIR/cert.cfg" << EOF
[ req ]
default_bits       = 2048
distinguished_name = req_dn
x509_extensions    = v3_codesign
prompt             = no

[ req_dn ]
CN = $CERT_NAME

[ v3_codesign ]
keyUsage         = critical, digitalSignature
extendedKeyUsage = critical, codeSigning
basicConstraints = critical, CA:false
EOF

    echo "Generating self-signed Code Signing certificate \"$CERT_NAME\"..."
    openssl req -x509 -newkey rsa:2048 -nodes \
        -keyout "$TMP_DIR/key.pem" \
        -out "$TMP_DIR/cert.pem" \
        -days 3650 \
        -config "$TMP_DIR/cert.cfg" 2>/dev/null

    openssl pkcs12 -export \
        -inkey "$TMP_DIR/key.pem" \
        -in "$TMP_DIR/cert.pem" \
        -out "$TMP_DIR/cert.p12" \
        -passout pass:jync-local-dev \
        -legacy 2>/dev/null || \
    openssl pkcs12 -export \
        -inkey "$TMP_DIR/key.pem" \
        -in "$TMP_DIR/cert.pem" \
        -out "$TMP_DIR/cert.p12" \
        -passout pass:jync-local-dev

    echo "Importing \"$CERT_NAME\" into login Keychain..."
    security import "$TMP_DIR/cert.p12" \
        -k "$KEYCHAIN" \
        -P "jync-local-dev" \
        -T /usr/bin/codesign

    echo "Trusting \"$CERT_NAME\" for Code Signing (macOS will ask for Touch ID / password once)..."
    security add-trusted-cert -r trustRoot -p codeSign -k "$KEYCHAIN" "$TMP_DIR/cert.pem"
fi

if [ -d "$APP_DIR" ]; then
    echo "Signing $APP_DIR with \"$CERT_NAME\"..."
    codesign --force --deep --sign "$CERT_NAME" \
        --requirements "=designated => identifier \"dev.jync.macos.app\" and certificate leaf[subject.CN] = \"$CERT_NAME\"" \
        "$APP_DIR"
    echo "Done! Grant Accessibility & Screen Recording one final time after restarting Jync.app — future updates will keep them automatically."
fi
