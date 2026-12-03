#!/bin/bash
# 로컬 빌드 서명용 자체 서명 인증서를 준비한다. build-mac.sh가 불러 쓴다.
#
# ad-hoc 서명은 빌드할 때마다 바뀌어서, macOS가 매번 다른 앱으로 보고 화면 기록·손쉬운 사용 권한을 다시 물었다.
# 같은 인증서로 계속 서명하면 "번들 ID + 인증서"로 같은 앱임을 알아보므로 권한이 유지된다.
#
# 인증서는 이 맥의 Itda 전용 키체인에 넣는다. (로그인 키체인은 건드리지 않는다)
# 이 키체인에는 로컬 빌드 서명용 키만 들어 있어서, 비밀번호는 잠금을 풀기 위한 고정값으로 둔다.
# codesign은 사용자 키체인 검색 목록에 있는 키체인에서만 인증서를 찾으므로, 전용 키체인을 목록 맨 뒤에 추가한다.
# 되돌리기: security list-keychains -d user -s ~/Library/Keychains/login.keychain-db
#
# 사용:  source scripts/signing.sh && itda_sign <앱 경로> <번들 ID>

ITDA_SIGN_DIR="$HOME/Library/Application Support/Itda/signing"
ITDA_SIGN_KEYCHAIN="$ITDA_SIGN_DIR/itda-signing.keychain-db"
ITDA_SIGN_PASSWORD="itda-local-signing"
ITDA_SIGN_NAME="Itda Local Signing"

itda_setup_signing() {
  if [ -f "$ITDA_SIGN_KEYCHAIN" ]; then
    security unlock-keychain -p "$ITDA_SIGN_PASSWORD" "$ITDA_SIGN_KEYCHAIN" 2>/dev/null && return 0
    echo "⚠️  서명 키체인을 열지 못해서 새로 만들어요."
    rm -f "$ITDA_SIGN_KEYCHAIN"
  fi

  echo "▶ 로컬 서명 인증서 만들기 (처음 한 번만)"
  mkdir -p "$ITDA_SIGN_DIR"
  local tmp
  tmp="$(mktemp -d)"
  cat > "$tmp/cert.cnf" <<EOF
[req]
distinguished_name = dn
x509_extensions = ext
prompt = no
[dn]
CN = $ITDA_SIGN_NAME
[ext]
basicConstraints = critical, CA:false
keyUsage = critical, digitalSignature
extendedKeyUsage = critical, codeSigning
EOF
  # macOS에 들어 있는 /usr/bin/openssl(LibreSSL)을 쓴다. 그래야 security가 읽을 수 있는 p12가 나온다.
  /usr/bin/openssl req -x509 -newkey rsa:2048 -nodes -days 3650 -config "$tmp/cert.cnf" \
    -keyout "$tmp/key.pem" -out "$tmp/cert.pem" 2>/dev/null &&
  /usr/bin/openssl pkcs12 -export -inkey "$tmp/key.pem" -in "$tmp/cert.pem" \
    -name "$ITDA_SIGN_NAME" -out "$tmp/identity.p12" -passout "pass:$ITDA_SIGN_PASSWORD" &&
  security create-keychain -p "$ITDA_SIGN_PASSWORD" "$ITDA_SIGN_KEYCHAIN" &&
  security set-keychain-settings "$ITDA_SIGN_KEYCHAIN" &&   # 시간이 지나도 자동으로 잠기지 않게
  security unlock-keychain -p "$ITDA_SIGN_PASSWORD" "$ITDA_SIGN_KEYCHAIN" &&
  security import "$tmp/identity.p12" -k "$ITDA_SIGN_KEYCHAIN" -P "$ITDA_SIGN_PASSWORD" -T /usr/bin/codesign >/dev/null &&
  # codesign이 키를 쓸 때 암호 창을 띄우지 않게 한다.
  security set-key-partition-list -S apple-tool:,apple:,codesign: -s -k "$ITDA_SIGN_PASSWORD" "$ITDA_SIGN_KEYCHAIN" >/dev/null
  local status=$?
  rm -rf "$tmp"
  if [ $status -ne 0 ]; then
    rm -f "$ITDA_SIGN_KEYCHAIN"
    return 1
  fi
}

# 기존 검색 목록은 그대로 두고, 전용 키체인이 없으면 맨 뒤에 추가한다.
itda_add_to_search_list() {
  local keychains=() line
  while IFS= read -r line; do
    line="${line#"${line%%[![:space:]]*}"}"   # 앞 공백 제거
    line="${line#\"}"; line="${line%\"}"       # 따옴표 제거
    [ -n "$line" ] && keychains+=("$line")
  done < <(security list-keychains -d user)
  local k
  for k in "${keychains[@]}"; do
    [ "$k" = "$ITDA_SIGN_KEYCHAIN" ] && return 0
  done
  security list-keychains -d user -s "${keychains[@]}" "$ITDA_SIGN_KEYCHAIN"
}

# 인증서로 서명한다. 실패하면 ad-hoc 서명으로 대신한다. (이때는 권한을 다시 허용해야 할 수 있다)
itda_sign() {
  local target="$1" identifier="$2"
  if itda_setup_signing && itda_add_to_search_list &&
     codesign --force --keychain "$ITDA_SIGN_KEYCHAIN" --sign "$ITDA_SIGN_NAME" --identifier "$identifier" "$target" 2>/dev/null; then
    return 0
  fi
  echo "⚠️  로컬 인증서로 서명하지 못해서 ad-hoc 서명을 써요. 다시 빌드하면 권한을 다시 허용해야 할 수 있어요."
  codesign --force --sign - --identifier "$identifier" "$target"
}
