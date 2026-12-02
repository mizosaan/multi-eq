# multi-eq

macOS で再生している音（Spotify など）を 1 か所で取り込み、複数のオーディオデバイスへ同時に出力するツールです。出力先ごとに EQ・エフェクト・遅延・チャンネル処理を個別に設定できます。

```
                       ┌─▶ [EQ] ─▶ [エフェクト] ─▶ 内蔵スピーカー
Spotify など ─▶ 取り込み ─┼─▶ [EQ] ─▶ [リバーブ]   ─▶ USB スピーカー（+15 ms）
（システム音）            └─▶ [EQ] ─▶ [モノラル化] ─▶ Bluetooth スピーカー
```

## インストール

`dist/MultiEQ-<version>.pkg` を開き、画面の指示に従います。

- **MultiEQ.app** が `/Applications` に入り、メニューバーに常駐します。
- **仮想オーディオデバイス**（任意）も入れられます。「インストールの種類」の画面で「カスタマイズ」を押すと、個数を 1／2／4／8／16 から選べます（既定は 2 個、すべて外すと入れません）。別の個数にするときは、先に今のチェックを外してください。その他の個数（1〜16）は、インストール後にアプリの「詳細設定 → 仮想デバイス」で変更できます。

メニューバーのアイコンが見えない場合（ノッチや他のアイコンに隠れている場合）は、アプリケーションフォルダから MultiEQ をもう一度開くと、詳細設定ウィンドウが表示されます。

### インストーラーのビルド

動作要件は macOS 15 以降、Swift 6（Xcode 16 以降）です。

```sh
scripts/build-pkg.sh               # dist/MultiEQ-<version>.pkg（アプリと仮想デバイスのドライバを含む）
scripts/build-app.sh --install     # インストーラーを使わず、アプリだけを /Applications に入れて起動
scripts/build-app.sh --dmg         # ドラッグ＆ドロップ用の DMG
```

署名は、キーチェーンにある Developer ID Application 証明書を自動で使います（環境変数 `SIGN_IDENTITY` で指定することもできます）。インストーラー自体に署名するには Developer ID Installer 証明書が必要で、ない場合は未署名になります。未署名のインストーラーを他の Mac で開くには、右クリックして「開く」を選ぶ必要があります。

### アンインストール

1. アプリの「詳細設定 → 仮想デバイス → アンインストール」で、仮想デバイスを削除します。
2. `/Applications/MultiEQ.app` をゴミ箱に入れます。
3. 設定を残さない場合は、`~/.config/multieq` も削除します。

## GUI

- **メニューバー**：再生のオン／オフ、入力源、入力メーター、出力ごとのオン／オフ・音量・ミュート。
- **詳細設定ウィンドウ**：出力の追加と削除、出力デバイス・遅延・チャンネル処理、EQ（周波数特性カーブの表示、バンドの追加・削除、種類・周波数・ゲイン・Q）、エフェクト、ログイン時の自動起動、仮想デバイスの個数の変更。

設定は `~/.config/multieq/config.json` に保存され、CLI と共用します。USB や Bluetooth の機器を抜き差ししたときは自動で検出し、外れた出力を再接続します。

## ログと不具合報告

- エラー・警告（音の途切れなど）・主な出来事は、`~/Library/Logs/MultiEQ/MultiEQ.log` に自動で記録されます。1 MB ごとに切り替わり、3 世代まで残ります。同じ内容は統合ログにも出るので、`log stream --predicate 'subsystem == "ws.kazu.multieq"'` で実時間に追えます。
- アプリの「問題を報告…」を押すと、次のものを `MultiEQ-report-<日時>.zip` にまとめてデスクトップに保存します。
  - ログ
  - 設定ファイル
  - 環境情報（アプリの版、OS、機種、オーディオデバイス一覧、仮想デバイスと各出力の状態）
  - MultiEQ のクラッシュレポート（直近 30 日）
- アプリが自動で送信することはありません。受け取った人に、この zip を送ってもらいます。
- ビルド時に `SUPPORT_EMAIL`（または `Resources/App/support-email.txt`）を指定すると、その宛先・件名入りのメールの作成画面も開きます。

## CLI

アプリには CLI も同梱しています（`/Applications/MultiEQ.app/Contents/MacOS/multieq-cli`）。

```sh
multieq-cli devices          # デバイス一覧（名前と UID）
multieq-cli init             # ~/.config/multieq/config.json に雛形を作成
multieq-cli check            # 設定の検査（デバイス名の解決を含む）
multieq-cli run              # 起動。Ctrl-C で終了
```

`run` の実行中に設定ファイルを保存すると、すぐに反映されます。

- ゲイン、EQ の値、エフェクトのパラメータ、遅延、ミュート、チャンネル処理の変更は、音を止めずにその場で反映されます。
- EQ のバンド数やエフェクトの種類・並びを変えた場合は、その出力だけを作り直します（一瞬途切れます）。
- 入力源・`channels`・`latencyMs` を変えた場合は、全体を再起動します。

## 入力源

### `systemTap`（既定、ドライバ不要）

macOS 14.2 で追加された Core Audio Process Tap を使い、システムの再生音を直接取り込みます。`muteOriginal: true`（既定）のときは、元の出力先からの音をミュートします。このため、Spotify などの出力先を切り替える必要はありません。

初回は「画面収録とシステムオーディオ録音」の許可を求められます。ターミナルから起動した場合は、ターミナルアプリに対する許可になります。許可していない場合はエラーにならず、無音が届くだけです。`run` の入力メーターが振れるかどうかで確認してください。

```json
"source": { "type": "systemTap" }
"source": { "type": "systemTap", "includeBundleIDs": ["com.spotify.client"] }
"source": { "type": "systemTap", "excludeBundleIDs": ["us.zoom.xos"] }
```

`includeBundleIDs` / `excludeBundleIDs` を使うには macOS 26 以降が必要です。

### `device`（仮想オーディオデバイス）

同梱の仮想デバイス「MultiEQ Virtual 1…N」（または BlackHole など）を入力として使います。Spotify などの出力先を MultiEQ Virtual 1 にしたうえで、次のように設定します。

```json
"source": { "type": "device", "device": "MultiEQ Virtual 1" }
```

仮想デバイスは、出力した音がそのまま同じデバイスの入力に返る「ループバック」デバイスです。出力先に仮想デバイスを指定しないでください。音が入力に戻り、ループします（GUI では出力先の候補から除外しています）。

仮想デバイスのドライバ（`Driver/`、AudioServerPlugIn）は、インストーラーまたはアプリから導入します。コマンドで導入する場合は次のとおりです。

```sh
scripts/build-driver.sh
sudo scripts/install-driver.sh --count 4     # 個数は 1〜16
sudo scripts/install-driver.sh --uninstall
```

## 設定リファレンス

完全な例は [examples/config.example.json](examples/config.example.json) にあります。

| キー | 既定値 | 説明 |
|---|---|---|
| `channels` | 2 | 1 または 2 |
| `latencyMs` | 40 | 入力から出力までの基本遅延です。小さくすると遅延は減りますが、途切れやすくなります |
| `outputs[].device` | — | 出力デバイスの UID または名前。名前は部分一致でも指定できます |
| `outputs[].enabled` | true | |
| `outputs[].mute` | false | |
| `outputs[].gainDB` | 0 | -96〜24 |
| `outputs[].delayMs` | 0 | 0〜2000。スピーカーごとの到達時間を揃えるときに使います |
| `outputs[].channelMode` | stereo | `stereo` / `mono` / `swap` / `left` / `right` |
| `outputs[].lowCut` | なし | ローカット（指定周波数より下を急峻に落とす）。`{"frequency": 80, "slope": 48}`。`slope` は 12／24／36／48 dB/oct |
| `outputs[].highCut` | なし | ハイカット（指定周波数より上を急峻に落とす）。書式は `lowCut` と同じ |
| `outputs[].eq[]` | [] | `type`, `frequency`, `gainDB`, `q`（または `bandwidth` をオクターブ単位で）, `bypass` |
| `outputs[].effects[]` | [] | 下表を参照 |

EQ の `type` には、`parametric`、`lowShelf`、`highShelf`、`lowPass`、`highPass`、`bandPass`、`bandStop`、`resonantLowPass`、`resonantHighPass`、`resonantLowShelf`、`resonantHighShelf` を指定できます。

| エフェクト | パラメータ |
|---|---|
| `reverb` | `preset`（`smallRoom`、`mediumHall`、`cathedral` など）、`wetDryMix` |
| `delay` | `time`（秒）、`feedback`、`lowPassCutoff`、`wetDryMix` |
| `distortion` | `preset`、`preGain`、`wetDryMix` |
| `audioUnit` | `componentType` / `componentSubType` / `componentManufacturer`（4 文字コード）、`parameters`（アドレス → 値） |

インストール済みの Audio Unit は `auval -a` で一覧できます。例として、Apple のコンプレッサは `aufx dcmp appl` です。

### ローカット／ハイカット

「80 Hz 以下を完全に切る」のような用途に使います。指定した傾きに応じて Butterworth 型（12 dB/oct なら 2 次、48 dB/oct なら 8 次）のフィルターを、倍精度で計算します。カット周波数での減衰はどの傾きでも −3 dB です。48 dB/oct のローカットを 80 Hz に設定した場合、40 Hz で約 −48 dB、20 Hz で約 −96 dB になります。

AVAudioUnitEQ のハイパスを重ねる方法も試しましたが、実測で −50 dB 前後に頭打ちになったため、カットフィルターは自前で実装しています。

## 仕組み

- **入力**: AUHAL を入力専用で開き、Float32 のチャンネル分離形式で受け取ります。`systemTap` の場合は、タップを内包するプライベートな集約デバイスを作り、それを入力として開きます。
- **配信**: 出力ごとにロックフリーの SPSC リングバッファ（`PlayoutBuffer`）を持たせ、入力スレッドが全出力へ書き込みます。
- **出力**: 出力ごとに独立した `AVAudioEngine` を立て、`SourceNode → Varispeed → EQ → エフェクト → Mixer → デバイス` の順に処理します。サンプルレートの違いは Mixer で変換します。
- **クロックずれの補正**: 入力と出力は別々のクロックで動いているため、長時間再生すると少しずつずれます。100 ms ごとにバッファの充填量を観測し、PI 制御で Varispeed の速度を ±0.5% の範囲で調整して吸収します。大きく崩れた場合は、無音を挟んでバッファを溜め直すか、溜まりすぎた分を読み飛ばして立て直します。

## 開発

```sh
swift test
```

## 今後の予定

- EQ カーブ上で点をドラッグして編集する
- 複数の仮想デバイスを同時に入力にし、出力ごとに入力を選ぶ（ルーティング行列）
- 3 チャンネル以上への対応
- インストーラーの署名と公証（Developer ID Installer 証明書が必要）
