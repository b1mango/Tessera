#!/usr/bin/env bash
set -euo pipefail

if security find-identity -v -p codesigning | grep -F '"Tessera Dev"' >/dev/null; then
    echo '已存在 Tessera Dev 代码签名证书。'
    exit 0
fi

TEMP_DIR="$(mktemp -d "${TMPDIR:-/tmp}/tessera-cert.XXXXXXXX")"
trap 'rm -rf "$TEMP_DIR"' EXIT
OPENSSL='/usr/bin/openssl'
PASSWORD="$("$OPENSSL" rand -hex 32)"
KEYCHAIN="$HOME/Library/Keychains/login.keychain-db"

cat > "$TEMP_DIR/openssl.cnf" <<'CONFIG'
[req]
distinguished_name = dn
x509_extensions = extensions
prompt = no
[dn]
CN = Tessera Dev
[extensions]
basicConstraints = critical, CA:false
keyUsage = critical, digitalSignature
extendedKeyUsage = critical, codeSigning
CONFIG
"$OPENSSL" req -x509 -newkey rsa:2048 -sha256 -nodes -days 3650 \
    -config "$TEMP_DIR/openssl.cnf" \
    -keyout "$TEMP_DIR/key.pem" -out "$TEMP_DIR/cert.pem"
"$OPENSSL" pkcs12 -export -inkey "$TEMP_DIR/key.pem" -in "$TEMP_DIR/cert.pem" \
    -name 'Tessera Dev' -out "$TEMP_DIR/cert.p12" -passout "pass:$PASSWORD"
security import "$TEMP_DIR/cert.p12" -k "$KEYCHAIN" -P "$PASSWORD" -T /usr/bin/codesign

echo '证书已导入登录钥匙串。请在「钥匙串访问」中找到 Tessera Dev，打开证书信息，将「代码签名」设为始终信任；系统可能要求确认。'
echo '信任后可运行 security find-identity -v -p codesigning 检查证书。'
