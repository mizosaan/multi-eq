#!/bin/bash
# 他の Mac に配るための配布物を作る: ユニバーサルビルド → 署名（タイムスタンプ付き）→ 公証 → ステープル。
#
# 成果物:
#   dist/release/MultiEQ-<version>.dmg   ドラッグ＆ドロップでインストールする DMG（推奨）
#   dist/release/MultiEQ-<version>.pkg   インストーラー（Developer ID Installer 証明書がある場合のみ）
#
# 公証（notarization）は Apple のサーバーでマルウェア検査を受け、その結果（チケット）を配布物に
# 埋め込む（ステープル）手続き。これを通していないアプリは、受け取った人の Mac で Gatekeeper に
# ブロックされる（「開発元を検証できません」）。
#
# 事前準備（1 回だけ）: App Store Connect API キーを notarytool のキーチェーンプロファイルに登録する。
#   xcrun notarytool store-credentials multieq-notary \
#       --key ~/.appstoreconnect/private_keys/AuthKey_<KEY_ID>.p8 --key-id <KEY_ID> --issuer <ISSUER_ID>
# プロファイル名は環境変数 NOTARY_PROFILE で変えられる（既定: multieq-notary）。
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT"

NOTARY_PROFILE="${NOTARY_PROFILE:-multieq-notary}"
OUT_DIR="dist/release"

die() { echo "エラー: $*" >&2; exit 1; }

# --- 前提の確認 ---
xcrun notarytool history --keychain-profile "$NOTARY_PROFILE" > /dev/null 2>&1 || die "notarytool のプロファイル \"$NOTARY_PROFILE\" がありません。
  次のコマンドで登録してください（Issuer ID は App Store Connect →「ユーザとアクセス」→「統合」→ App Store Connect API に表示されます）:
  xcrun notarytool store-credentials $NOTARY_PROFILE --key ~/.appstoreconnect/private_keys/AuthKey_<KEY_ID>.p8 --key-id <KEY_ID> --issuer <ISSUER_ID>"

SIGN_IDENTITY="${SIGN_IDENTITY:-$(security find-identity -v -p codesigning | sed -n 's/.*"\(Developer ID Application:[^"]*\)".*/\1/p' | head -1)}"
[[ -n "$SIGN_IDENTITY" ]] || die "Developer ID Application 証明書がありません（公証には必須です）"
INSTALLER_IDENTITY="${INSTALLER_IDENTITY:-$(security find-identity -v | sed -n 's/.*"\(Developer ID Installer:[^"]*\)".*/\1/p' | head -1)}"
export SIGN_IDENTITY INSTALLER_IDENTITY
# 公証にはタイムスタンプ付き署名が必要（build-app.sh / build-driver.sh がこの値を使う）
export SIGN_TIMESTAMP=--timestamp

# notarytool で提出し、結果を待つ。不合格ならログを表示して止める
notarize() {
    local file="$1"
    echo "==> 公証に提出: $(basename "$file")（数分かかります）"
    local result id status
    result="$(xcrun notarytool submit "$file" --keychain-profile "$NOTARY_PROFILE" --wait --output-format json)"
    id="$(echo "$result" | /usr/bin/python3 -c 'import json,sys; print(json.load(sys.stdin)["id"])')"
    status="$(echo "$result" | /usr/bin/python3 -c 'import json,sys; print(json.load(sys.stdin)["status"])')"
    if [[ "$status" != "Accepted" ]]; then
        echo "公証に失敗しました（status: ${status}, id: ${id}）。Apple のログ:" >&2
        xcrun notarytool log "$id" --keychain-profile "$NOTARY_PROFILE" >&2 || true
        exit 1
    fi
    echo "    合格（id: ${id}）"
}

# --- 1. アプリ（arm64 + x86_64）をビルドして署名 ---
scripts/build-app.sh --universal
APP="dist/MultiEQ.app"
VERSION="$(/usr/libexec/PlistBuddy -c 'Print CFBundleShortVersionString' "$APP/Contents/Info.plist")"
lipo -info "$APP/Contents/MacOS/MultiEQ"

WORK="$(mktemp -d -t multieq-release)"
trap 'rm -rf "$WORK"' EXIT
mkdir -p "$OUT_DIR"

# --- 2. アプリ単体を公証してステープルする ---
# DMG だけを公証してもアプリは開けるが、アプリ自体にもチケットを埋め込んでおくと、
# オフラインの Mac や、DMG からコピーした後でも確実に検証が通る
ditto -c -k --keepParent "$APP" "$WORK/MultiEQ.zip"
notarize "$WORK/MultiEQ.zip"
xcrun stapler staple "$APP"

# --- 3. DMG を作り、署名・公証・ステープル ---
STAGE="$WORK/dmg"
mkdir -p "$STAGE"
ditto "$APP" "$STAGE/MultiEQ.app"
ln -s /Applications "$STAGE/Applications"
cat > "$STAGE/はじめにお読みください.txt" <<'EOF'
MultiEQ — 再生中の音を複数のスピーカーへ、それぞれ別の EQ で同時に出力するアプリ

■ インストール
1. MultiEQ.app を「Applications」フォルダにドラッグします。
2. アプリケーションフォルダから MultiEQ を開きます。メニューバーにアイコンが現れ、
   初回は設定ウィンドウが開きます。
3. 再生を開始すると「画面収録とシステムオーディオ録音」の許可を求められます。
   許可しないと音を取り込めません（システム設定 → プライバシーとセキュリティ で後から変更できます）。

■ 使い方
- 設定ウィンドウの左下「出力を追加」で、音を出したいスピーカーを追加します。
- 出力ごとに EQ・エフェクト・音量・遅延を設定できます。
- メニューバーのアイコンが見えないとき（ノッチや他のアイコンに隠れているとき）は、
  アプリケーションフォルダから MultiEQ をもう一度開くと設定ウィンドウが表示されます。

■ 仮想オーディオデバイス（任意）
アプリごとに音を分けて取り込みたい場合は、設定ウィンドウの「仮想デバイス」から
「MultiEQ Virtual 1…N」をインストールできます（個数は 1〜16、管理者パスワードが必要）。
Spotify などの出力先を MultiEQ Virtual 1 にし、MultiEQ の入力にも同じデバイスを選びます。
システム全体の音を取り込むだけなら不要です。

■ 動作環境
macOS 15 Sequoia 以降（Apple シリコン / Intel）

■ 問題が起きたとき
エラーは自動で ~/Library/Logs/MultiEQ/MultiEQ.log に記録されます。
設定ウィンドウの「全般 → 問題を報告…」（またはメニューバーのパネルの「問題を報告…」）を押すと、
ログ・設定・環境情報をまとめた MultiEQ-report-日時.zip がデスクトップに保存されます。
このファイルを、MultiEQ をくれた人に送ってください。自動で送信されることはありません。

■ アンインストール
1. 設定ウィンドウ →「仮想デバイス」→「アンインストール」（入れた場合のみ）
2. アプリケーションフォルダの MultiEQ をゴミ箱へ
3. 設定も消す場合は ~/.config/multieq を削除
EOF
DMG="$OUT_DIR/MultiEQ-$VERSION.dmg"
rm -f "$DMG"
hdiutil create -quiet -volname "MultiEQ $VERSION" -srcfolder "$STAGE" -ov -format UDZO "$DMG"
codesign --force --timestamp --sign "$SIGN_IDENTITY" "$DMG"
notarize "$DMG"
xcrun stapler staple "$DMG"

# --- 4. インストーラー（Developer ID Installer 証明書がある場合のみ） ---
PKG=""
if [[ -n "$INSTALLER_IDENTITY" ]]; then
    scripts/build-pkg.sh --use-existing-app
    PKG="$OUT_DIR/MultiEQ-$VERSION.pkg"
    mv "dist/MultiEQ-$VERSION.pkg" "$PKG"
    notarize "$PKG"
    xcrun stapler staple "$PKG"
else
    echo "注意: Developer ID Installer 証明書がないため、.pkg は作りません（DMG だけで配布できます）"
fi

# --- 5. 受け取る側と同じ条件で Gatekeeper の判定を確認する ---
echo "==> Gatekeeper の判定"
spctl --assess --type execute --verbose=2 "$APP"
spctl --assess --type open --context context:primary-signature --verbose=2 "$DMG"
[[ -n "$PKG" ]] && spctl --assess --type install --verbose=2 "$PKG"

echo
echo "==> 完成"
ls -lh "$OUT_DIR"
shasum -a 256 "$OUT_DIR"/*
