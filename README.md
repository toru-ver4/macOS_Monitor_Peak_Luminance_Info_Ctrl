# macOS Monitor Peak Luminance Info Ctrl

外付け HDR モニターのピーク輝度情報を Apple Silicon Mac 上で一時的に変更する実験用ツールです。CLI と SwiftUI GUI で同じ EDID 検証と復旧処理を使います。Phase 1・2 の動作検証には合成データと模擬バックエンドを使用しています。

> [!WARNING]
> **画面が映らなくなるおそれがあります。** macOS の非公開 API `IOAVServiceSetVirtualEDIDMode` を使用します。OS や接続環境によって動作しなくなったり、表示設定が変わったりする可能性があります。作業を保存し、内蔵画面などの復旧手段を確保してください。動作は無保証です。利用者ご自身の責任でお使いください。適用法令で認められる範囲で、作者は利用に伴う損害について責任を負いません。

## 表示に問題が起きたら

1. 画面を確認できない場合は確認を送らず、15 秒の試用期限を待ってください。操作できる場合は GUI の「再適用を停止して解除」か CLI の `stop` を実行します。
2. 改善しない場合は Mac 側で映像ケーブルを外し、少し待って接続し直してください。ドックや KVM 構成では Mac 側で接続が維持される場合があります。モニターの電源入れ直しも試せます。
3. それでも戻らない場合は作業を保存できる範囲で保存し、Mac を再起動してください。再起動後は `recover` と `status` で復旧結果を確認してください。

ケーブルの再接続で一時設定が解除される例が公開されています。接続構成によって結果は異なります。[vedid](https://github.com/aarlint/vedid) · [BetterDisplay の EDID ガイド](https://betterdisplay.pro/guide/interface-reference/settings/displays/display/edid/)

## ビルドとデモ

Apple Silicon Mac と Xcode を用意し、リポジトリのルートで実行します。Swift Package の最低対象は macOS 14 です。配布はソースコードのみです。

```sh
export DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer
xcrun swift build
xcrun swift test
.build/debug/monitor-peak --demo list
.build/debug/monitor-peak --demo preview 600
.build/debug/monitor-peak --demo apply 400 --accept-risk
.build/debug/MonitorPeak --demo
python3 Tests/cli_smoke.py .build/debug/monitor-peak -v
```

CLI デモで適用した場合は、確認の案内が出てから `yes` と入力し、Ctrl+C で終了します。GUI デモでは合成ディスプレイの選択、輝度コードのスライダー、nits 入力、適用と復帰を操作できます。デモの EDID と復旧記録は専用の一時ディレクトリに保存され、処理には模擬バックエンドだけを使います。

## CLI と GUI

操作前に `list` で対象の ID を確認してください。次の `ID` は一覧に表示された値に置き換えます。適用対象が一台に絞れる場合は `--display` を省略できます。

```sh
.build/debug/monitor-peak list
.build/debug/monitor-peak status
.build/debug/monitor-peak preview --display ID 600
.build/debug/monitor-peak apply --display ID 400 --accept-risk
.build/debug/monitor-peak watch --display ID 800 --accept-risk
.build/debug/monitor-peak stop
.build/debug/monitor-peak recover
.build/debug/monitor-peak help
.build/debug/MonitorPeak
```

- `apply` は Temporary、`watch` は Persistent で前面に残ります。別のターミナルから `stop` または `reset` で解除できます。終了コードは成功が 0、実行エラーが 1、入力エラーが 2、シグナルを受けた後に解除できた場合が 130 です。
- GUI ではスライダーと入力欄がプレビューを更新します。希望値と丸め後の値を確認して「適用」を押し、同意の後に画面を確認します。ウィンドウを閉じてもメニューバーから設定を開き直したり停止したりできます。アプリを終了すると解除を試みます。適用中に別の値へ変更する場合は、一度解除して新しい値を適用します。
- Persistent はプロセスの起動中に限ります。スリープ復帰後、同じ個体・接続と元 EDID を再確認できる場合に限り、一度だけ再適用を試みます。その際も 15 秒の確認が必要です。接続変更や判別できない状態を検出すると再適用を停止します。ログイン時の自動起動はありません。

## 照合・復旧と制約

- EDID の全ブロックを保持し、CTA HDR Static Metadata の有効な最大輝度コードと、該当ブロックのチェックサムだけを変更します。符号化値は `50 × 2^(code/32)` nits です。コード 0 は不明を表します。最低輝度コードを維持した場合も、最低輝度の換算値はピークに連動します。
- 個体、接続、IORegistry と AV サービスの読み戻しを照合します。内蔵・ミラーリング・識別が不確かな画面、元 EDID や仮想モードを確認できない画面への適用は拒否します。HDR 判定では、取得できるリンク設定または WindowServer の保存設定と潜在 EDR を参照します。保存値はライブの信号状態を示す測定値ではありません。
- CLI と GUI は同一ユーザーで一つの変更セッションを共有します。独立した監視プロセスが確認期限・親終了・接続変更を監視します。再起動時は復旧記録を先に照合し、元へ戻っている場合は記録を消去します。別の起動セッションの設定や、現在値が所有記録と合わない場合は解除せず、復旧記録を保持します。第三者ツールとの同時使用はサポート外です。
- 仮想 EDID の適用先は Mac 側の実行時状態です。モニターへの物理書き込み、ICC の選択変更、色変換、トーンマッピング、測色は機能の対象外です。ICC の割当と実効プロファイル、表示モード、潜在 EDR を観測します。
- 実機での SPI 呼び出しと `VirtualEDIDMode` の読み戻し可否、HDR 判定、画面の再認識、タイムアウト解除、スリープ・抜き挿し、ICC は未検証です。仮想モードの読み戻しが利用できない環境では適用を拒否します。非公開 API 呼び出しが停止した場合や OS が応答できない場合は、自動解除を保証できません。

## ローカルデータとプライバシー

元 EDID の全ブロックを `~/Library/Application Support/MonitorPeak/Backups/` に保存します。バイナリの隣に取得元、モデル、日時、SHA-256 の JSON を保存します。既存の同一データは再利用します。起動時に取得した値には、それ以前の設定が反映されている場合があります。

バックアップと復旧記録はユーザー専用権限で保存します。生 EDID には機種名や機器シリアル番号が含まれる場合があります。公開 Issue やクラウド同期先への添付に注意してください。利用状況の収集、テレメトリー、バックアップの外部送信はありません。

## 参考プロジェクトとライセンス

- Apple Silicon の実行時 EDID の参考実装。[force-edid（Igor Afanasyev、MIT License）](https://github.com/iafan/force-edid)
- IOKit SPI の適用・解除と復旧挙動の参考実装。[vedid（Austin Arlint、MIT License）](https://github.com/aarlint/vedid)

本プロジェクトの独自実装には既存の BSD 3-Clause を適用します。参照先からのソースコードの取り込みはありません。[LICENSE](LICENSE)
