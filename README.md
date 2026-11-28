# multi-eq

macOS で再生している音（Spotify など）を 1 か所で取り込み、複数のオーディオデバイスへ同時に出力するツールです。出力先ごとに EQ・エフェクト・遅延・チャンネル処理を個別に設定できます。

```
                       ┌─▶ [EQ] ─▶ [エフェクト] ─▶ 内蔵スピーカー
Spotify など ─▶ 取り込み ─┼─▶ [EQ] ─▶ [リバーブ]   ─▶ USB スピーカー（+15 ms）
（システム音）            └─▶ [EQ] ─▶ [モノラル化] ─▶ Bluetooth スピーカー
```

## 動作要件

- macOS 15 以降（Apple Silicon / Intel）
- Swift 6 のツールチェーン（Xcode 16 以降）

## ビルド

```sh
swift build -c release
cp .build/release/multieq /usr/local/bin/   # 任意
```

## 使い方

```sh
multieq devices          # デバイス一覧（名前と UID）
multieq init             # ~/.config/multieq/config.json に雛形を作成
multieq check            # 設定の検査（デバイス名の解決を含む）
multieq run              # 起動。Ctrl-C で終了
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

[BlackHole](https://github.com/ExistentialAudio/BlackHole) などの仮想オーディオデバイスを入力として使います。

```sh
brew install blackhole-2ch        # インストールには管理者パスワードが必要
```

システムの出力先（またはアプリの出力先）を BlackHole 2ch にしたうえで、次のように設定します。

```json
"source": { "type": "device", "device": "BlackHole 2ch" }
```

出力先に BlackHole を指定しないでください。出力した音が入力に戻り、ループします。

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

- メニューバーに常駐する GUI（EQ カーブの編集、メーター表示）
- 出力デバイスの再接続の自動検出
- 3 チャンネル以上への対応
