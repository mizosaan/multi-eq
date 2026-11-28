#!/bin/bash
# MultiEQ.app をビルドし、署名して dist/ に置く。必要に応じて /Applications へのインストールと DMG の作成も行う。
#
# 使い方:
#   scripts/build-app.sh                 dist/MultiEQ.app を作る
#   scripts/build-app.sh --install       作ったうえで /Applications/MultiEQ.app に入れ、起動する
#   scripts/build-app.sh --dmg           作ったうえで dist/MultiEQ-<version>.dmg を作る
#   scripts/build-app.sh --universal     arm64 と x86_64 の両方を含める（Intel Mac 向けに配る場合）
#
# 署名に使う証明書は環境変数 SIGN_IDENTITY で指定できる。指定がなければ、キーチェーンにある
# "Developer ID Application" → "Apple Development" の順で探し、どちらもなければアドホック署名にする。
# アドホック署名だと、ビルドし直すたびに macOS の「システムオーディオ録音」の許可を取り直すことになる
# （TCC の許可は署名に結び付いているため）。
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT"

INSTALL=0
DMG=0
UNIVERSAL=0
for arg in "$@"; do
    case "$arg" in
        --install) INSTALL=1 ;;
        --dmg) DMG=1 ;;
        --universal) UNIVERSAL=1 ;;
        *) echo "不明なオプション: $arg" >&2; exit 2 ;;
    esac
done

# --- 署名に使う証明書 ---
if [[ -z "${SIGN_IDENTITY:-}" ]]; then
    SIGN_IDENTITY="$(security find-identity -v -p codesigning | sed -n 's/.*"\(Developer ID Application:[^"]*\)".*/\1/p' | head -1)"
    [[ -z "$SIGN_IDENTITY" ]] && SIGN_IDENTITY="$(security find-identity -v -p codesigning | sed -n 's/.*"\(Apple Development:[^"]*\)".*/\1/p' | head -1)"
    [[ -z "$SIGN_IDENTITY" ]] && SIGN_IDENTITY="-"
fi
echo "==> 署名: $SIGN_IDENTITY"
export SIGN_IDENTITY

# --- アプリ本体のビルド ---
ARCH_FLAGS=()
if [[ $UNIVERSAL == 1 ]]; then ARCH_FLAGS=(--arch arm64 --arch x86_64); fi
echo "==> swift build (release)"
swift build -c release --product MultiEQApp ${ARCH_FLAGS[@]+"${ARCH_FLAGS[@]}"}
swift build -c release --product multieq ${ARCH_FLAGS[@]+"${ARCH_FLAGS[@]}"}
BIN_DIR="$(swift build -c release --product MultiEQApp ${ARCH_FLAGS[@]+"${ARCH_FLAGS[@]}"} --show-bin-path)"

# --- ドライバのビルド（同梱用。インストールはアプリの画面から行う） ---
if [[ -x scripts/build-driver.sh ]]; then
    echo "==> 仮想オーディオドライバのビルド"
    scripts/build-driver.sh
else
    echo "警告: scripts/build-driver.sh がないため、ドライバを同梱しません" >&2
fi

# --- バンドルの組み立て ---
APP="dist/MultiEQ.app"
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp "$BIN_DIR/MultiEQApp" "$APP/Contents/MacOS/MultiEQ"
# CLI も同梱しておく。APFS は既定で大文字小文字を区別しないため、"multieq" という名前にすると
# アプリ本体の "MultiEQ" を上書きしてしまう。別名の multieq-cli にする。
cp "$BIN_DIR/multieq" "$APP/Contents/MacOS/multieq-cli"
cp Resources/App/Info.plist "$APP/Contents/Info.plist"
# 「問題を報告…」の宛先。環境変数 SUPPORT_EMAIL、なければ Resources/App/support-email.txt（1 行）から読む。
# どちらもなければ空にし、アプリは報告用の zip を Finder で示すだけになる
# （ファイルがないときに [[ -f ]] の偽が set -e でスクリプトを止めないよう、if で分岐する）
if [[ -z "${SUPPORT_EMAIL:-}" && -f Resources/App/support-email.txt ]]; then
    SUPPORT_EMAIL="$(head -1 Resources/App/support-email.txt | tr -d '[:space:]')"
fi
SUPPORT_EMAIL="${SUPPORT_EMAIL:-}"
/usr/libexec/PlistBuddy -c "Add :MultiEQSupportEmail string ${SUPPORT_EMAIL}" "$APP/Contents/Info.plist"
echo "==> 報告の宛先: ${SUPPORT_EMAIL:-（未設定）}"

echo "==> アイコンの生成"
ICON_TMP="$(mktemp -d)"
swift scripts/make-icon.swift "$ICON_TMP" > /dev/null
iconutil -c icns "$ICON_TMP/AppIcon.iconset" -o "$APP/Contents/Resources/AppIcon.icns"
rm -rf "$ICON_TMP"

# 仮想デバイスのドライバは台数（1〜16）ごとに Info.plist を変えて個別に署名し、すべて同梱する。
# 台数を変えるたびにインストール時（root）で再署名すると Developer ID の鍵を使えず、
# アドホック署名になって公証の状態も失われるため。1 つ 150 KB 程度なので 16 個でも 2.4 MB に収まる
if [[ -d dist/MultiEQDriver.driver && -f scripts/install-driver.sh ]]; then
    echo "==> 台数別ドライバの同梱"
    mkdir -p "$APP/Contents/Resources/Drivers"
    for n in $(seq 1 16); do
        dest="$APP/Contents/Resources/Drivers/MultiEQDriver-$n.driver"
        ditto dist/MultiEQDriver.driver "$dest"
        /usr/libexec/PlistBuddy -c "Set :MultiEQDeviceCount $n" "$dest/Contents/Info.plist"
    done
    cp scripts/install-driver.sh "$APP/Contents/Resources/install-driver.sh"
    chmod +x "$APP/Contents/Resources/install-driver.sh"
fi

# --- 署名（内側から順に。--deep は非推奨なので使わない） ---
echo "==> 署名"
# 公証（notarization）にはタイムスタンプ付き署名が必要。scripts/release.sh が SIGN_TIMESTAMP=--timestamp を渡す
SIGN_OPTS=(--force --options runtime "${SIGN_TIMESTAMP:---timestamp=none}" --sign "$SIGN_IDENTITY")
for driver in "$APP"/Contents/Resources/Drivers/*.driver; do
    [[ -d "$driver" ]] && codesign "${SIGN_OPTS[@]}" "$driver"
done
codesign "${SIGN_OPTS[@]}" "$APP/Contents/MacOS/multieq-cli"
codesign "${SIGN_OPTS[@]}" --entitlements Resources/App/MultiEQ.entitlements "$APP"
codesign --verify --strict --verbose=1 "$APP"
echo "==> 完成: $ROOT/$APP"

# --- インストール ---
if [[ $INSTALL == 1 ]]; then
    echo "==> /Applications にインストール"
    # 起動中なら終了させてから置き換える（置き換え中のバイナリが動き続けるのを避ける）
    osascript -e 'tell application id "ws.kazu.multieq" to quit' 2>/dev/null || true
    pkill -x MultiEQ 2>/dev/null || true
    sleep 1
    rm -rf /Applications/MultiEQ.app
    ditto "$APP" /Applications/MultiEQ.app
    open /Applications/MultiEQ.app
    echo "==> 起動しました（メニューバーのアイコンから操作します）"
fi

# --- DMG ---
if [[ $DMG == 1 ]]; then
    VERSION="$(/usr/libexec/PlistBuddy -c 'Print CFBundleShortVersionString' "$APP/Contents/Info.plist")"
    DMG_PATH="dist/MultiEQ-$VERSION.dmg"
    STAGE="$(mktemp -d)"
    ditto "$APP" "$STAGE/MultiEQ.app"
    ln -s /Applications "$STAGE/Applications"
    rm -f "$DMG_PATH"
    hdiutil create -quiet -volname "MultiEQ" -srcfolder "$STAGE" -ov -format UDZO "$DMG_PATH"
    rm -rf "$STAGE"
    [[ "$SIGN_IDENTITY" != "-" ]] && codesign --force --timestamp=none --sign "$SIGN_IDENTITY" "$DMG_PATH"
    echo "==> DMG: $ROOT/$DMG_PATH"
fi
