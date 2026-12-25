# macOS Monitor Peak Luminance Info Ctrl

Apple Silicon Mac の外付け HDR モニター向け検証ツールです。GUI と CLI から仮想 EDID でピーク輝度情報を変更し、基準白を約 203 nits に簡易調整できます。測色した設定の保存と復元にも対応します。

> [!WARNING]
> **画面が映らなくなる恐れがあります。** 非公開 API を使います。無保証・自己責任です。<br>
> **他の EDID 変更ツールは終了してください。** 既存の設定を上書き・解除することがあります。<br>
> ピーク輝度の変更で映らなければ確認せず15秒待ち、戻らなければ映像ケーブルを抜き挿ししてください。<br>
> 基準白の調整は画面全体に影響します。変更が残った場合は「元の設定に戻す」または `white-restore` を使ってください。

## 表示に問題が起きたら

1. 画面を確認できない場合は確認を送らず、15 秒の試用期限を待ってください。内蔵画面など操作できる画面から、GUI の「再適用を停止して解除」か CLI の `stop` を実行できます。
2. 復旧が保留された場合や画面が戻らない場合は、Mac 側で映像ケーブルを外し、少し待って接続し直してください。ドックや KVM 構成では Mac 側で接続が維持される場合があります。必要に応じてモニターの電源を入れ直すか、作業を保存して Mac を再起動してください。
3. `recover` と `status` で復旧結果を確認してください。元の表示と適用条件を確認できたら、GUI で対象を選び直して適用するか、CLI で `apply` / `watch` を実行して手動で再開できます。

ケーブルの再接続で一時設定が解除される例が公開されています。接続構成によって結果は異なります。[vedid](https://github.com/aarlint/vedid) · [BetterDisplay の EDID ガイド](https://betterdisplay.pro/guide/interface-reference/settings/displays/display/edid/)

## ビルドとデモ

Apple Silicon Mac と Xcode を用意し、リポジトリのルートで実行します。Swift Package の最低対象は macOS 14 です。配布はソースコードのみです。

```sh
export DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer SWIFTPM_MODULECACHE_OVERRIDE="$PWD/.build/mods" CLANG_MODULE_CACHE_PATH="$PWD/.build/mods"
xcrun swift build --disable-sandbox --cache-path .build/cache --manifest-cache local
xcrun swift test --disable-sandbox --cache-path .build/cache --manifest-cache local
.build/debug/monitor-peak --demo list
.build/debug/monitor-peak --demo diagnose
.build/debug/monitor-peak --demo preview 600
.build/debug/monitor-peak --demo apply 400 --accept-risk
.build/debug/MonitorPeak --demo
python3 Tests/cli_smoke.py .build/debug/monitor-peak -v
```

CLI デモで適用した場合は、案内に表示された確認番号を入力し、Ctrl+C で終了します。デモではパイプで確認番号を入力できます。GUI デモでは合成ディスプレイの選択、プリセット、カスタム入力、適用と復旧を試せます。デモの EDID と復旧記録は専用の一時ディレクトリに保存され、処理には模擬バックエンドだけを使います。`--demo --demo-root DIR` で複数のデモコマンドに同じ専用一時ディレクトリを指定できます。

## BMD HDMI 受信機（UltraStudio）を使う

検証済みの BMD HDMI 受信機は通常版の GUI と CLI から一時適用できます。初回だけ接続先を登録します。登録しても画面設定は変わりません。

1. 受信機を拡張画面として接続し、メイン画面以外、3840×2160、HDR 有効に設定します。ほかの EDID ツールは終了してください。
2. `.build/debug/monitor-peak diagnose` を実行します。機器を確認し、表示された `bmd-register` の UUID を使って `.build/debug/monitor-peak bmd-register UUID` を実行します。登録先はこの Mac のユーザー専用ファイル `~/Library/Application Support/MonitorPeak/BMDPort.json` に 1 件だけ保存します。
3. GUI を開き直すか「更新」を押し、**登録済み BMD HDMI** を選びます。CLI では登録後の `list` で選択 ID を確認し、`preview --display ID 400`、`apply --display ID 400 --accept-risk` の順に実行します。登録用の UUID と選択 ID は異なります。
4. 受信映像が正常なときだけ 15 秒以内に確認します。終了時は GUI の「再適用を停止して解除」または CLI の Ctrl+C で解除し、`status` で元の状態を確認します。

選べる値は **400 / 800 / 3200 / 6400 / 10000 nits** です。10000 nits はコード 245（約 10086.28 nits）に変換します。カスタム値、復帰時の再適用（`watch`）、基準白の調整は BMD では利用できません。登録先の変更は、適用と復旧を終えた後に `bmd-unregister` を実行してから再登録してください。

製品 ID が 0 の BMD HDMI には、登録した画面 UUID、メーカー・製品・シリアル番号、画面名、非メイン・非ミラーの状態、接続の一意性、二経路の EDID 全体の一致を要求します。新規適用は検証済みの元 EDID と ICC を確認できる場合に限ります。変更案は検証済み 5 種の SHA-256 と照合し、変更後の EDID からの重ね掛けは拒否します。ファームウェアや EDID が異なる機器は対象外です。すべての識別情報と画面 UUID が同じ場合は、同型機の入れ替えを検出できません。

開発時は、元の EDID バイナリのパスを環境変数 `MONITOR_PEAK_BMD_EDID` に指定して上記の Swift テストを実行すると、5 種の変更と復旧を模擬検証できます。このファイルを指定しない場合、実データを使うテストだけをスキップします。

### UltraStudio Mini Recorder 12G での実機試験

2026 年 12 月 25 日、macOS 27.2.1、3840×2160 / 60 Hz、HDR 有効の環境で、通常版 `d371157`（SwiftPM Debug）を試験しました。**GUI と CLI の両方で、全 5 プリセットの一時適用、HDMI 受信、元の EDID への復帰を確認しました。** 適用中に受信を確認できたのは GUI で 8 回中 7 回、CLI で 5 回中 5 回です。

表の受信欄は「HDMI 信号のロックを確認した回数 / 試行回数」です。受信を確認した試行では、同じプリセットで読み戻した EDID 全体の SHA-256 と潜在 EDR が GUI と CLI で一致しました。

| 指定値（nits） | コード | EDID 設定値（nits） | 潜在 EDR | GUI 受信 | CLI 受信 |
|---:|---:|---:|---:|---:|---:|
| 400 | 96 | 400.00 | 4.0 | 1/1 | 1/1 |
| 800 | 128 | 800.00 | 8.0 | 3/4 | 1/1 |
| 3,200 | 192 | 3,200.00 | 32.0 | 1/1 | 1/1 |
| 6,400 | 224 | 6,400.00 | 40.0 | 1/1 | 1/1 |
| 10,000 | 245 | 10,086.28 | 40.0 | 1/1 | 1/1 |

この環境では、6,400 と 10,000 nits で EDID の値が異なっても、macOS が報告した潜在 EDR はどちらも 40.0 でした。画面の発光輝度と HDMI の画素値は測定していません。

**800 nits での受信確認**　GUI の 4 回中 1 回は、適用後に受信を開始して約 1 秒後の時点で信号にロックしていませんでした。確定せず自動解除を待ち、復帰後の受信を確認しました。原因は特定していません。

別の試行では、適用前から HDMI 受信を継続しました。ロック喪失から再検出までの時間は、適用時に約 2.81 秒、アプリ終了による解除時に約 2.85 秒でした。約 0.2 秒間隔で観測した概算です。

**誤操作の防止**　GUI では BMD 用の 5 プリセットだけが表示され、カスタム入力、復帰時の再適用、基準白の調整は選べませんでした。CLI は適用中の再指定、未対応の 600 nits、無効な画面 ID、`white-status` を拒否しました。

**解除と復帰**　GUI と CLI の両方で、15 秒の確認期限が切れると自動解除されました。GUI では確定前後の手動解除と確定後のアプリ終了、CLI では確認待ち中の `stop` と SIGINT（Ctrl+C 相当）でも復帰を確認しました。

両経路で `VirtualEDIDMode` を取得できなかったため、IORegistry と AV サービスから読み戻した EDID 全体を適用前と照合しました。解除後は最大輝度が未指定、潜在 EDR が 10.0 に戻り、ICC、表示モード、HDR、UltraStudio の入力設定も試験前と一致しました。未処理の復旧記録はありませんでした。

## ピーク輝度の GUI 操作

画面上部の「ピーク輝度の設定」→「基準白の調整（任意）」の順に進めます。基準白だけを調整したいときは、最初から「基準白の調整」を選べます。

1. **外付けディスプレイを選ぶ**　複数の画面がある場合は「画面を識別」で番号を確認します。
2. **ピーク輝度を選ぶ**　プリセットを選ぶか、「カスタム」でスライダーまたは数値入力を使います。右側に適用前・現在の EDID・希望値・設定する値が表示されます。ここではまだ変更されません。
3. **適用方法を選ぶ**　「一時適用」か「復帰時に再適用」を選び、「仮想 EDID を適用」を押します。リスクに同意した後、画面が正常なら 15 秒以内に確認します。

確認後、適用結果と「白の明るさも調整しますか？」が表示されます。**「基準白の調整へ」** で同じ画面の調整に進みます。移動するだけでは明るさは変わりません。ピーク輝度の変更だけで十分なら「このまま使う」を選びます。後からでも調整できます。

手順 3 で「画面の確認後に基準白も約 203 nits に簡易調整」にチェックした場合は、確認後に一度だけ調整して結果を表示します。「基準白の確認・調整へ」で設定を確認できます。

GUI のプリセットと数値入力では、指定値以上で最も近い EDID の値を使います。ちょうど表せる値はそのままです。スライダーは有効な輝度コードを 1 段ずつ選びます。全画面平均輝度を下回る指定はできません。CLI の輝度指定は従来どおり最も近いコードに丸めます。

| プリセット（nits） | EDID の設定値（nits） | コード |
|---:|---:|---:|
| 400 | 400.00 | 96 |
| 600 | 603.67 | 115 |
| 1000 | 1015.24 | 139 |
| 2000 | 2030.48 | 171 |
| 4000 | 4060.96 | 203 |
| 10000 | 10086.28 | 245 |

「ピーク輝度の設定」にある「再適用を停止して解除」で仮想 EDID を解除します。復帰時の再適用もピーク輝度専用です。**基準白は別途「元の設定に戻す」で解除してください。**

## HDR Reference White (203 nits)

外付け HDR 画面の macOS の線形輝度設定を使い、静止画の基準白を合わせる実験機能です。203 nits は目標です。非公開 API `DisplayServicesGetLinearBrightness` と `DisplayServicesSetLinearBrightness` で読み書きする数値に単位はありません。調整はデスクトップ全体に影響します。アプリごとの色変換や階調処理はそのままです。

### 測色器なしで簡易調整

「基準白の調整」で画面を選び、「簡易調整」→「約 203 nits に簡易調整」を押します。ピーク輝度の変更は不要です。測色済みの値がある場合は「保存した設定を適用」で再利用できます。簡易調整をしても保存値は変わりません。

ピーク輝度だけでは、線形設定 1 に対応する白の輝度は決まりません。簡易調整では、IORegistry の `BLNitsCap ÷ 65536` を白の上限と仮定し、`203 ÷ 白の上限` を設定します。対象を一意に識別でき、`IOMFBBrightnessLevel ÷ BLNitsCap` が現在の線形設定に合い、上限が 203 nits 以上かつ EDID のピーク以下の場合に使えます。非公開の情報を使った推定のため、機種や OS によっては利用できません。

AW3225QF と macOS 27.2.1 の一例では、ピーク 993.49 nits、白の上限 276.78 nits から線形設定 0.73343 を算出しました。Edge の 203 nits パッチは実測平均 198.31 nits（10 回、目標比 −2.3%）でした。測色器の機種別補正はしていません。他の表示条件やアプリで同じ精度になる保証はありません。

### GUI での測定と復帰

1. 「基準白の調整」で対象を選び、「測色・手動」に切り替えます。プレビューなど検証したいアプリで PQ のテスト画像を HDR 表示し、中央の白を測ります。
2. 測色器で測った輝度を「実測値」に入力し、「203 nits に近づける」を押します。現在の線形設定 × 203 ÷ 実測値で試算します。線形設定は 0.001 〜 1 の範囲でスライダーや直接入力からも試せます。測定値が動かない場合は補正を繰り返さず、元に戻してください。
3. 同じ位置を測り直し、目標に合えばその実測値を入れて「現在の設定を保存」を押します。「保存した設定を適用」で再利用できます。測定後は左右の階調や他のアプリも確認してください。画像の大きさ、モニターのモード、ICC やピーク設定が変わった場合は再測定を推奨します。

「元の設定に戻す」で最初の変更前の線形設定に戻します。アプリ終了時も、その GUI が最後に設定し、同じ接続・値を確認できた画面では復帰を試みます。ウィンドウを閉じてもメニューバーには残ります。異常終了や切断後は再接続して同じ画面を選択し、手動で復帰できます。基準白の変更にはピーク輝度の 15 秒タイマーとスリープ復帰時の自動再適用はありません。

### テスト画像

Python 3 と libaom 対応の FFmpeg・ffprobe がある場合に実行できます。画像はローカルの `.build` に生成されます。

```sh
python3 Tests/generate_pq_pattern.py
open -a Preview .build/PQ-100-203-400.avif
```

BT.2020 / PQ、10 bit フルレンジ。左から順にコード 520・594・668 で、信号相当値は約 100.23・202.92・401.51 nits です。出力ファイルの色記述と復号結果も検査します。

### CLI での基準白調整

各コマンドは単独で終了します。**変更は `white-restore` まで残る場合があります。** `stop` はピーク輝度専用です。`white-status` は読み取り専用で、簡易調整の可否と推定値も表示します。`white-auto --accept-risk` で簡易調整します。次はシミュレーション用の例です。実機では `--demo --demo-root "$dir"` を外し、例の数値を実測した値に置き換えます。外付けが複数なら各コマンドに `--display ID` を付けてください。

```sh
dir=$(mktemp -d)
.build/debug/monitor-peak --demo --demo-root "$dir" white-status
.build/debug/monitor-peak --demo --demo-root "$dir" white-auto --accept-risk
.build/debug/monitor-peak --demo --demo-root "$dir" white-restore
.build/debug/monitor-peak --demo --demo-root "$dir" white-fit 100 --accept-risk
.build/debug/monitor-peak --demo --demo-root "$dir" white-save 203.1
.build/debug/monitor-peak --demo --demo-root "$dir" white-restore
.build/debug/monitor-peak --demo --demo-root "$dir" white-apply --accept-risk
.build/debug/monitor-peak --demo --demo-root "$dir" white-restore
```

`white-set 0.08 --accept-risk` のように線形設定を直接指定することもできます。調整前の値と直近の変更、保存した設定と実測値は、画面ごとに `~/Library/Application Support/MonitorPeak/White-*.json` に保存します。元の値は復元が確認できるまで保持します。基準白の操作では EDID や ICC を書き換えません。

AW3225QF と macOS 27.2.1 では、線形設定を 2.03 倍にしても CoreDisplay の公称値は 100 nits のままでした。線形設定の変更・復帰だけでは、画像が 203 nits で発光したとは判断できません。

## ピーク輝度の CLI と GUI の動作

操作前に `list` で対象の ID を確認してください。次の `ID` は一覧に表示された値に置き換えます。外付けが一台のときだけ `--display` を省略できます。複数台の場合には判定不能な画面も一覧に含まれます。GUI の「画面を識別」で、アクティブな各外付け画面に一覧と同じ画面番号と選択 ID を表示します。

```sh
.build/debug/monitor-peak list
.build/debug/monitor-peak status
.build/debug/monitor-peak diagnose
.build/debug/monitor-peak preview --display ID 600
.build/debug/monitor-peak preview-file EDID.bin 600
.build/debug/monitor-peak backup --display ID
.build/debug/monitor-peak apply --display ID 400 --accept-risk
.build/debug/monitor-peak watch --display ID 800 --accept-risk
.build/debug/monitor-peak stop
.build/debug/monitor-peak recover
.build/debug/monitor-peak help
.build/debug/MonitorPeak
```

- `preview-file EDID.bin 600` は保存済みの EDID バイナリを読み、600 nits に設定した場合のコード、元データと変更案の SHA-256 を表示します。`EDID.bin` は手元のファイルパスに置き換えてください。画面の接続は不要です。復旧記録を参照せず、ファイルも画面設定も変更しません。
- `list`、`status`、`preview`、`diagnose` はデモを含め読み取り専用です。復旧記録の有無を報告します。`diagnose` では関連ノードごとの `VirtualEDIDMode` の有無・型、照合候補数、二経路の EDID の一致、HDR 情報源、変更用 SPI の有無を表示します。バックアップや復旧の書き込みは行いません。
- 復旧記録が破損などで読み取れない場合、`diagnose` は標準エラーに理由を表示し、画面の診断を続けて終了コード 1 を返します。復旧状態は未確認のままで、`apply` と `watch` は拒否されます。
- `apply` は Temporary、`watch` は Persistent で前面に残ります。実機では標準入力と標準出力を前面の対話端末に接続してください。`--accept-risk` は適用前の同意です。適用後に発行された番号を 15 秒の試用期限内に入力します。再適用時にも新しい番号が必要です。別のターミナルから `stop` または `reset` を実行できます。終了コードは成功が 0、実行エラーが 1、入力エラーが 2、シグナルを受けて停止できた場合が 130 です。
- GUI では起動警告の後に残存記録を照合します。対応候補がなければ理由と CLI の復旧・診断手順を示して通常起動を終了します。CLI の `list` と `status` は対応候補がなければ終了コード 1 を返し、`diagnose` は利用できます。HDR オフ、HDR 情報不足、個体・接続・EDID の照合不能を区別します。
- GUI のウィンドウを閉じてもメニューバーから設定を開き直したり停止したりできます。アプリを終了すると解除を試みます。適用中に別の値へ変更する場合は、一度解除して新しい値を適用します。
- Persistent はプロセスの起動中に限ります。通知が別画面に属すと判別できる場合は監視を継続します。スリープから復帰して同じ個体・接続と元 EDID を再確認できたとき、セッション中に一度だけ再適用し、再確認を求めます。対象の切断や所属不明の接続通知、照合不能を検出すると自動再適用を停止します。停止理由を確認し、上の復旧手順で手動再開してください。

## 照合・復旧と制約

- CTA HDR Static Metadata に最大輝度欄があれば、そのコードと該当ブロックのチェックサムだけを変更します。コード 1〜255 の符号化値は `50 × 2^(code/32)` nits です。コード 0 と欄の省略は「未指定」と表示します。ピークが未指定の間は基準白の簡易調整を利用できません。最低輝度コードを維持した場合も、最低輝度の換算値はピークに連動します。
- PQ 対応の HDR Static Metadata に最大輝度欄がないときは、同じ CTA 拡張の末尾に空きがある場合に限り、欄を 1 バイト追加します。後続のデータと詳細タイミング記述を移動し、長さ・オフセット・チェックサムを更新します。変更案を再解析し、許可した変更を逆にたどって元の全バイトと照合します。HDR ブロック自体の新設は行いません。
- 製品 ID が 0 の機器は、上記の BMD HDMI の登録・照合条件を満たす場合に限り使用できます。適用対象外の機器でも保存済みの EDID は `preview-file` で検証できます。
- 適用前に IORegistry と AV サービスから同じ EDID が読めることを確認します。両方に `VirtualEDIDMode` がない場合も、現在の EDID を基準にプレビュー・保存・適用・解除ができます。専用オプションや事前に用意したファイルは不要です。
- 「仮想モード不明」では、適用前から存在する上書きや、別のアプリによる同じ内容の再設定を区別できません。解除すると、その設定も失われることがあります。解除後は適用前の EDID に戻ったかを表示します。
- 仮想モードがすでに有効な場合、値が不正または矛盾する場合、対象が一意に決まらない場合は新規適用を拒否します。最初に取得できたモードが途中で読めなくなった場合も監視を停止し、復旧記録を残します。
- CLI と GUI は同一ユーザーで一つの変更セッションを共有します。自動解除には、同じ Mac の起動中であること、同一の個体・接続、適用成功の記録、変更案と両経路の EDID の一致が必要です。別の接続先には解除操作を送りません。
- HDR 判定にはリンク設定または WindowServer の保存設定と潜在 EDR を使います。保存値は現在の信号と異なることがあります。
- 仮想 EDID の適用先は Mac 側の実行時状態です。モニターへの物理書き込み、ICC の選択変更、色変換、トーンマッピング、測色は機能の対象外です。ICC の割当と実効プロファイル、表示モード、潜在 EDR を観測します。適用・解除後は別プロセスで潜在 EDR を読み直し、対象と EDID を照合できない場合は「取得不可」と表示します。
- macOS の非公開 API `IOAVServiceSetVirtualEDIDMode` を使用します。OS や接続環境によっては動作せず、画面設定が変わることがあります。OS や API が応答しなければ自動解除は保証できません。作業を保存し、内蔵画面などの復旧手段を確保してください。適用法令で認められる範囲で、作者は利用に伴う損害について責任を負いません。

## ローカルデータとプライバシー

適用前に読み取った EDID の全ブロックを `~/Library/Application Support/MonitorPeak/Backups/` に保存します。GUI の起動時に外付けが一台で元の状態を確認できた場合、GUI で対象を選択した場合、CLI で `backup` を実行した場合に保存できます。適用直前にも元 EDID の再照合とバックアップの確認を行います。バイナリの隣に取得元、モデル、日時、SHA-256 の JSON を保存し、既存の同一データを再利用します。他の設定が反映されている場合があり、工場出荷時の EDID とは限りません。

バックアップと復旧記録はユーザー専用権限で保存します。生 EDID には機種名や機器シリアル番号が含まれる場合があります。公開 Issue やクラウド同期先への添付に注意してください。利用状況の収集、テレメトリー、バックアップの外部送信はありません。

## 参考プロジェクトとライセンス

- Apple Silicon の実行時 EDID の参考実装。[force-edid（Igor Afanasyev、MIT License）](https://github.com/iafan/force-edid)
- IOKit SPI の適用・解除と復旧挙動の参考実装。[vedid（Austin Arlint、MIT License）](https://github.com/aarlint/vedid)

本プロジェクトの独自実装には既存の BSD 3-Clause を適用します。参照先からのソースコードの取り込みはありません。[LICENSE](LICENSE)
