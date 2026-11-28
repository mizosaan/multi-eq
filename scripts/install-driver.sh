#!/bin/bash
#
# install-driver.sh — MultiEQ 仮想ループバックドライバを HAL にインストール／削除する。
#
# 使い方（root 権限が必要）:
#   sudo scripts/install-driver.sh [--count N] [--driver PATH]
#   sudo scripts/install-driver.sh --uninstall
#
# オプション:
#   --count N      作成する仮想デバイスの台数（1〜16、既定 2）
#   --driver PATH  インストールする MultiEQDriver.driver
#                  （既定: このスクリプトの ../dist/MultiEQDriver.driver）
#   --uninstall    インストール済みのドライバを削除する
#
# 台数の設定方法:
#   台数はバンドルの Contents/Info.plist のキー MultiEQDeviceCount で決まる。
#   Info.plist はコード署名で封印されているため、値を書き換えると署名が壊れる。
#   そこで、元のバンドルを一時ディレクトリへ複製して値を書き換え、再署名してから
#   /Library/Audio/Plug-Ins/HAL へ配置する（元のバンドルは変更しない）。
#
# 再署名に使う ID:
#   環境変数 SIGN_IDENTITY があればそれを使い、無ければアドホック署名（-）にする。
#   sudo 下では root のキーチェーンが使われるため、ユーザーのキーチェーンにある
#   Developer ID は通常見つからない。Developer ID で署名したい場合は、
#   SIGN_IDENTITY に加えて SIGN_KEYCHAIN（例: ~/Library/Keychains/login.keychain-db）
#   を指定する。例:
#     sudo SIGN_IDENTITY="Developer ID Application: ..." \
#          SIGN_KEYCHAIN="$HOME/Library/Keychains/login.keychain-db" \
#          scripts/install-driver.sh --count 4
#   ローカルで使うだけならアドホック署名で coreaudiod は読み込む。
#
set -euo pipefail

HAL_DIR="/Library/Audio/Plug-Ins/HAL"
DEST="$HAL_DIR/MultiEQDriver.driver"
PLISTBUDDY=/usr/libexec/PlistBuddy
SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"

COUNT=2
DRIVER="$SCRIPT_DIR/../dist/MultiEQDriver.driver"
UNINSTALL=0

die() {
    echo "エラー: $*" >&2
    exit 1
}

usage() {
    sed -n '3,15p' "$0" | sed 's/^# \{0,1\}//'
}

while [ $# -gt 0 ]; do
    case "$1" in
        --count)
            [ $# -ge 2 ] || die "--count には 1〜16 の整数を指定してください。"
            COUNT="$2"; shift 2 ;;
        --count=*)
            COUNT="${1#--count=}"; shift ;;
        --driver)
            [ $# -ge 2 ] || die "--driver にはドライバのパスを指定してください。"
            DRIVER="$2"; shift 2 ;;
        --driver=*)
            DRIVER="${1#--driver=}"; shift ;;
        --uninstall)
            UNINSTALL=1; shift ;;
        -h|--help)
            usage; exit 0 ;;
        *)
            usage >&2; die "不明なオプションです: $1" ;;
    esac
done

if [ "$(id -u)" -ne 0 ]; then
    die "このスクリプトは root 権限で実行する必要があります。sudo を付けて実行してください（例: sudo $0 --count ${COUNT}）。"
fi

# coreaudiod を再起動し、HAL プラグインを読み込み直させる。
# 新しい macOS では killall が SIP で拒否されることがあるため、launchctl を優先する。
restart_coreaudiod() {
    echo "coreaudiod を再起動しています..."
    if launchctl kickstart -k system/com.apple.audio.coreaudiod 2>/dev/null; then
        echo "coreaudiod を再起動しました。"
    elif killall coreaudiod 2>/dev/null; then
        echo "coreaudiod を終了しました（launchd が自動的に再起動します）。"
    else
        die "coreaudiod を再起動できませんでした。macOS を再起動すると変更が反映されます。"
    fi
}

if [ "$UNINSTALL" -eq 1 ]; then
    if [ -e "$DEST" ]; then
        rm -rf "$DEST" || die "$DEST を削除できませんでした。"
        echo "$DEST を削除しました。"
        restart_coreaudiod
    else
        echo "ドライバはインストールされていません（$DEST が見つかりません）。"
    fi
    exit 0
fi

if ! [[ "$COUNT" =~ ^[0-9]+$ ]] || [ "$COUNT" -lt 1 ] || [ "$COUNT" -gt 16 ]; then
    die "--count は 1〜16 の整数で指定してください（指定値: ${COUNT}）。"
fi
[ -d "$DRIVER" ] || die "ドライバが見つかりません: ${DRIVER}（先に scripts/build-driver.sh を実行してください）。"
[ -f "$DRIVER/Contents/Info.plist" ] || die "$DRIVER は正しいドライババンドルではありません（Contents/Info.plist がありません）。"
[ -f "$DRIVER/Contents/MacOS/MultiEQDriver" ] || die "$DRIVER に実行ファイル Contents/MacOS/MultiEQDriver がありません。"

WORK="$(mktemp -d -t multieq-driver)" || die "一時ディレクトリを作成できませんでした。"
trap 'rm -rf "$WORK"' EXIT
STAGED="$WORK/MultiEQDriver.driver"

echo "ドライバを準備しています（台数: ${COUNT}）..."
ditto "$DRIVER" "$STAGED" || die "ドライバを一時ディレクトリへ複製できませんでした。"

# 渡されたバンドルが既に指定の台数で、署名も有効なら、そのまま使う（再署名しない）。
# アプリには台数ごとに Developer ID で署名・公証済みのドライバを同梱しているので、
# この経路を通れば配布時の署名（と公証）を保ったままインストールできる。
CURRENT_COUNT="$("$PLISTBUDDY" -c 'Print :MultiEQDeviceCount' "$STAGED/Contents/Info.plist" 2>/dev/null || echo "")"
if [ "$CURRENT_COUNT" = "$COUNT" ] && codesign --verify --strict "$STAGED" 2>/dev/null; then
    echo "署名済みのドライバをそのまま使います（台数: ${COUNT}）。"
else
    # キーが無い古いバンドルにも対応するため、Set が失敗したら Add する。
    if ! "$PLISTBUDDY" -c "Set :MultiEQDeviceCount $COUNT" "$STAGED/Contents/Info.plist" 2>/dev/null; then
        "$PLISTBUDDY" -c "Add :MultiEQDeviceCount integer $COUNT" "$STAGED/Contents/Info.plist" \
            || die "Info.plist に台数を書き込めませんでした。"
    fi
    plutil -lint -s "$STAGED/Contents/Info.plist" || die "書き換えた Info.plist が不正です。"

    # Info.plist を書き換えたので再署名する（しないと署名検証に失敗する）。
    IDENTITY="${SIGN_IDENTITY:--}"
    SIGN_ARGS=(--force --options runtime --timestamp=none --sign "$IDENTITY")
    if [ -n "${SIGN_KEYCHAIN:-}" ]; then
        SIGN_ARGS+=(--keychain "$SIGN_KEYCHAIN")
    fi
    echo "再署名しています（identity: ${IDENTITY}）..."
    codesign "${SIGN_ARGS[@]}" "$STAGED" || die "再署名に失敗しました。SIGN_IDENTITY / SIGN_KEYCHAIN を確認するか、未指定（アドホック署名）で再実行してください。"
    codesign --verify --strict "$STAGED" || die "署名の検証に失敗しました。"
fi

mkdir -p "$HAL_DIR" || die "$HAL_DIR を作成できませんでした。"
if [ -e "$DEST" ]; then
    echo "既存のドライバを削除しています..."
    rm -rf "$DEST" || die "既存のドライバ $DEST を削除できませんでした。"
fi
ditto "$STAGED" "$DEST" || die "$DEST へのコピーに失敗しました。"
chown -R root:wheel "$DEST" || die "$DEST の所有者を root:wheel に変更できませんでした。"
chmod -R go-w "$DEST" || die "$DEST の権限を設定できませんでした。"
echo "$DEST にインストールしました。"

restart_coreaudiod

echo
echo "完了しました。「MultiEQ Virtual 1」〜「MultiEQ Virtual ${COUNT}」がサウンド設定と"
echo "「Audio MIDI 設定」に表示されます（反映まで数秒かかることがあります）。"
echo "確認: system_profiler SPAudioDataType | grep 'MultiEQ Virtual'"
