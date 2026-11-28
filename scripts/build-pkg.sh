#!/bin/bash
# MultiEQ のインストーラー（dist/MultiEQ-<version>.pkg）を作る。
#
# インストーラーの内容:
#   - MultiEQ.app を /Applications へ（必須）
#   - 仮想オーディオデバイス（MultiEQ Virtual 1…N）を /Library/Audio/Plug-Ins/HAL へ（任意）
#     個数は 1 / 2 / 4 / 8 / 16 から 1 つ選ぶ（既定 2、すべて外せば入れない）。
#     それ以外の個数は、インストール後にアプリの「仮想デバイス」画面から 1〜16 で変更できる。
#
# 個数はドライバの Info.plist（MultiEQDeviceCount）で決まり、書き換えると署名が壊れる。
# インストール時（root）に再署名すると Developer ID の鍵を使えずアドホック署名になってしまうため、
# アプリに同梱した台数別の署名済みドライバ（build-app.sh が作る）を、そのままパッケージに入れる。
#
# 使い方: scripts/build-pkg.sh [--universal] [--use-existing-app]
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT"

COUNTS=(1 2 4 8 16)
DEFAULT_COUNT=2

# --- アプリとドライバのビルド（署名の証明書選びも build-app.sh と共通） ---
# --use-existing-app: dist/MultiEQ.app をビルドし直さずに使う（release.sh が公証・ステープル済みのアプリを渡すため）
USE_EXISTING=0
BUILD_ARGS=()
for arg in "$@"; do
    if [[ "$arg" == "--use-existing-app" ]]; then USE_EXISTING=1; else BUILD_ARGS+=("$arg"); fi
done
[[ $USE_EXISTING == 1 ]] || scripts/build-app.sh ${BUILD_ARGS[@]+"${BUILD_ARGS[@]}"}
APP="dist/MultiEQ.app"
DRIVERS="$APP/Contents/Resources/Drivers"
[[ -d "$DRIVERS" ]] || { echo "エラー: $DRIVERS がありません（ドライバの同梱に失敗しています）" >&2; exit 1; }

if [[ -z "${SIGN_IDENTITY:-}" ]]; then
    SIGN_IDENTITY="$(security find-identity -v -p codesigning | sed -n 's/.*"\(Developer ID Application:[^"]*\)".*/\1/p' | head -1)"
    [[ -z "$SIGN_IDENTITY" ]] && SIGN_IDENTITY="-"
fi
# インストーラー自体の署名には "Developer ID Installer" 証明書が要る（アプリ用とは別物）。なければ未署名のまま
INSTALLER_IDENTITY="${INSTALLER_IDENTITY:-$(security find-identity -v | sed -n 's/.*"\(Developer ID Installer:[^"]*\)".*/\1/p' | head -1)}"

VERSION="$(/usr/libexec/PlistBuddy -c 'Print CFBundleShortVersionString' "$APP/Contents/Info.plist")"
WORK="$(mktemp -d -t multieq-pkg)"
trap 'rm -rf "$WORK"' EXIT
mkdir -p "$WORK/packages" "$WORK/resources"

# --- アプリのコンポーネント ---
echo "==> アプリのパッケージ"
mkdir -p "$WORK/app-root" "$WORK/app-scripts"
ditto "$APP" "$WORK/app-root/MultiEQ.app"
# 既定ではインストーラーが「同じ bundle ID のアプリが別の場所にある」と、そちらを上書きしに行く
# （BundleIsRelocatable）。dist/ のビルド成果物などを上書きされないよう、再配置を無効にする
pkgbuild --analyze --root "$WORK/app-root" "$WORK/app-component.plist" > /dev/null
/usr/libexec/PlistBuddy -c "Set :0:BundleIsRelocatable false" "$WORK/app-component.plist"
cat > "$WORK/app-scripts/preinstall" <<'EOF'
#!/bin/bash
# 起動中の MultiEQ を終了してから置き換える（実行中のバイナリを差し替えないため）
pkill -x MultiEQ 2>/dev/null || true
exit 0
EOF
cat > "$WORK/app-scripts/postinstall" <<'EOF'
#!/bin/bash
# インストールしたユーザーの環境で MultiEQ を起動する（メニューバーに常駐する）。
# インストーラーは root で動くので、コンソールにログインしているユーザーとして起動する
USER_NAME="$(stat -f %Su /dev/console)"
if [[ -n "$USER_NAME" && "$USER_NAME" != "root" ]]; then
    sudo -u "$USER_NAME" open -a /Applications/MultiEQ.app 2>/dev/null || true
fi
exit 0
EOF
chmod +x "$WORK/app-scripts/"*
pkgbuild --root "$WORK/app-root" --component-plist "$WORK/app-component.plist" \
    --install-location /Applications --scripts "$WORK/app-scripts" \
    --identifier ws.kazu.multieq.app --version "$VERSION" \
    "$WORK/packages/app.pkg" > /dev/null

# --- 個数ごとのドライバのコンポーネント ---
mkdir -p "$WORK/driver-scripts"
cat > "$WORK/driver-scripts/postinstall" <<'EOF'
#!/bin/bash
# coreaudiod を再起動して、新しいドライバ（と個数の変更）を読み込ませる。再生中の音は一瞬途切れる
launchctl kickstart -k system/com.apple.audio.coreaudiod 2>/dev/null || killall coreaudiod 2>/dev/null || true
exit 0
EOF
chmod +x "$WORK/driver-scripts/postinstall"

for n in "${COUNTS[@]}"; do
    echo "==> 仮想デバイス ${n} 個のパッケージ"
    root="$WORK/driver-root-$n"
    dest="$root/Library/Audio/Plug-Ins/HAL/MultiEQDriver.driver"
    mkdir -p "$(dirname "$dest")"
    # アプリに同梱した台数別ドライバ（署名・公証済み）をそのまま使う。再署名しない
    ditto "$DRIVERS/MultiEQDriver-$n.driver" "$dest"
    codesign --verify --strict "$dest"
    pkgbuild --root "$root" --install-location / --scripts "$WORK/driver-scripts" \
        --identifier "ws.kazu.multieq.driver.count$n" --version "$VERSION" \
        "$WORK/packages/driver$n.pkg" > /dev/null
done

# --- インストーラーの画面（ようこそ・説明） ---
cat > "$WORK/resources/welcome.html" <<'EOF'
<html><body style="font-family: -apple-system; font-size: 13px;">
<h2>MultiEQ</h2>
<p>Mac で再生している音（Spotify など）を取り込み、複数のオーディオデバイスへ同時に出力します。
出力ごとに EQ・エフェクト・遅延を設定できます。</p>
<p>このインストーラーは次のものを入れます。</p>
<ul>
<li><b>MultiEQ.app</b>（/Applications）: メニューバーに常駐するアプリです。</li>
<li><b>仮想オーディオデバイス</b>（任意）: 「MultiEQ Virtual 1…N」という入出力デバイスです。
アプリごとに出力先を分けて取り込みたい場合に使います。システム全体の音を取り込むだけなら不要です。</li>
</ul>
<p>仮想デバイスの個数は、次の「インストールの種類」の画面で「カスタマイズ」を押すと選べます（既定は 2 個）。</p>
</body></html>
EOF
cat > "$WORK/resources/conclusion.html" <<'EOF'
<html><body style="font-family: -apple-system; font-size: 13px;">
<h2>インストールが完了しました</h2>
<p>MultiEQ はメニューバーに常駐します。アイコンが見えないとき（ノッチや他のアイコンに隠れているとき）は、
アプリケーションフォルダから MultiEQ をもう一度開くと設定ウィンドウが表示されます。</p>
<p>初回の再生開始時に「画面収録とシステムオーディオ録音」の許可を求められます。許可しないと音が取り込まれません。</p>
<p>仮想デバイスの個数は、アプリの「詳細設定 → 仮想デバイス」から 1〜16 個の範囲で変更できます。</p>
</body></html>
EOF

# --- distribution.xml（選択肢の定義） ---
# 仮想デバイスの選択肢は排他にしたい。インストーラーの JavaScript でラジオボタン風に自動で切り替える方法は
# 評価順に依存して不安定なので、「他の個数が選ばれている間は選べない（enabled=false）」という確実な方式にする
XML_AND='&amp;&amp;'
driver_lines=""
choice_lines=""
for n in "${COUNTS[@]}"; do
    others=""
    for m in "${COUNTS[@]}"; do
        [[ $m == "$n" ]] && continue
        # XML 属性の中なので && は &amp;&amp; と書く（変数に入れてからつなぐと bash のエスケープ問題を避けられる）
        others+="${others:+ $XML_AND }!choices.driver$m.selected"
    done
    selected=$([[ $n == "$DEFAULT_COUNT" ]] && echo true || echo false)
    names=$([[ $n == 1 ]] && echo "MultiEQ Virtual 1" || echo "MultiEQ Virtual 1〜${n}")
    driver_lines+="            <line choice=\"driver$n\"/>"$'\n'
    choice_lines+="    <choice id=\"driver$n\" title=\"仮想デバイス ${n} 個\" start_selected=\"$selected\" enabled=\"$others\"
            description=\"${names} を追加します。別の個数にするときは、先に今のチェックを外してください。\">
        <pkg-ref id=\"ws.kazu.multieq.driver.count$n\"/>
    </choice>"$'\n'
done

pkg_refs=""
for n in "${COUNTS[@]}"; do
    pkg_refs+="    <pkg-ref id=\"ws.kazu.multieq.driver.count$n\" version=\"$VERSION\" onConclusion=\"none\">driver$n.pkg</pkg-ref>"$'\n'
done

cat > "$WORK/distribution.xml" <<EOF
<?xml version="1.0" encoding="utf-8"?>
<installer-gui-script minSpecVersion="2">
    <title>MultiEQ</title>
    <welcome file="welcome.html" mime-type="text/html"/>
    <conclusion file="conclusion.html" mime-type="text/html"/>
    <options customize="allow" require-scripts="false" hostArchitectures="arm64,x86_64" rootVolumeOnly="true"/>
    <domains enable_localSystem="true"/>
    <volume-check>
        <allowed-os-versions><os-version min="15.0"/></allowed-os-versions>
    </volume-check>
    <choices-outline>
        <line choice="app"/>
        <line choice="drivers">
$driver_lines        </line>
    </choices-outline>
    <choice id="app" title="MultiEQ アプリ" enabled="false" start_selected="true"
            description="メニューバーに常駐するアプリ本体です（必須）。">
        <pkg-ref id="ws.kazu.multieq.app"/>
    </choice>
    <choice id="drivers" title="仮想オーディオデバイス（1 つだけ選択）"
            description="アプリごとに出力先を分けて取り込むための仮想デバイスです。すべて外すと入れません。"/>
$choice_lines    <pkg-ref id="ws.kazu.multieq.app" version="$VERSION" onConclusion="none">app.pkg</pkg-ref>
$pkg_refs</installer-gui-script>
EOF

# --- 組み立て ---
OUT="dist/MultiEQ-$VERSION.pkg"
rm -f "$OUT"
SIGN_ARGS=()
if [[ -n "$INSTALLER_IDENTITY" ]]; then
    SIGN_ARGS=(--sign "$INSTALLER_IDENTITY")
    echo "==> インストーラーの署名: $INSTALLER_IDENTITY"
else
    echo "注意: Developer ID Installer 証明書がないため、インストーラーは未署名です"
    echo "      （このMacで作ったものは問題なく開けます。他の Mac に配る場合は右クリック →「開く」が必要です）"
fi
productbuild --distribution "$WORK/distribution.xml" --resources "$WORK/resources" \
    --package-path "$WORK/packages" ${SIGN_ARGS[@]+"${SIGN_ARGS[@]}"} "$OUT"
echo "==> 完成: $ROOT/$OUT"
