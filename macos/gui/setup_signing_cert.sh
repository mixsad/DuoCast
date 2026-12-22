#!/bin/bash
# setup_signing_cert.sh — 一次性生成并信任本机固定代码签名证书「DuoCast Local Signer」
#
# 作用：build_app.sh 用这张固定证书签名后，DuoCast.app 的 designated requirement 变成
#   identifier "com.duocast.control" and certificate leaf = H"<证书指纹>"
# 与 cdhash 无关 —— 之后无论重新构建多少次，macOS 已授予的「屏幕录制 / 辅助功能」权限都持续有效，
# 不会再出现“系统设置里开关是开的，App 却提示未授权”的情况。
set -e
IDENTITY="DuoCast Local Signer"
KEYCHAIN="$HOME/Library/Keychains/login.keychain-db"

if security find-identity -v -p codesigning 2>/dev/null | grep -q "$IDENTITY"; then
  echo "已存在可用证书「$IDENTITY」，无需重复创建："
  security find-identity -v -p codesigning | grep "$IDENTITY"
  exit 0
fi

TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT

cat > "$TMP/cert.cnf" <<'EOF'
[req]
distinguished_name=dn
x509_extensions=ext
prompt=no
[dn]
CN=DuoCast Local Signer
O=DuoCast
[ext]
keyUsage=critical,digitalSignature
extendedKeyUsage=critical,codeSigning
basicConstraints=critical,CA:FALSE
EOF

echo "[1/3] 生成自签名代码签名证书 ..."
/usr/bin/openssl req -x509 -newkey rsa:2048 -nodes -keyout "$TMP/key.pem" -out "$TMP/cert.pem" \
  -days 3650 -config "$TMP/cert.cnf" 2>/dev/null
/usr/bin/openssl pkcs12 -export -out "$TMP/cert.p12" -inkey "$TMP/key.pem" -in "$TMP/cert.pem" \
  -passout pass:duocast -name "$IDENTITY" 2>/dev/null

echo "[2/3] 导入登录钥匙串 ..."
security import "$TMP/cert.p12" -k "$KEYCHAIN" -P duocast -A >/dev/null

echo "[3/3] 信任为代码签名证书（用户级信任设置）..."
security add-trusted-cert -r trustRoot -p codeSign -k "$KEYCHAIN" "$TMP/cert.pem"

security find-identity -v -p codesigning | grep "$IDENTITY"
echo "完成。现在重新运行 ./build_app.sh 即可用固定证书签名。"