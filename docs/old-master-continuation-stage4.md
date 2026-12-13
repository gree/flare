# 旧 master の継続（P6）段 4: 初回の E2E の結果と修正、承認の出口の operator 側、実測の一部

Issue `flare-old-master-discard`（P6）。基準: `5daf3449`（段 3 + CI の kind 選択）。設計: `docs/design-old-master-continuation.md` 改訂 12、段 3: `docs/old-master-continuation-stage3.md`。
**定数表は未承認（`Limits.shipped.reviewed = false`）のまま。この段は定数表を承認済みにしない。** 本番で継続は動かない。

## 1. 初回の E2E（GitHub 49120713968、5daf3449、multinode kind）

成功 4: `-pvc`（旧 master を新しい履歴の replica として install、staged rebuild なし）・`-limits-missing-off`・`-kill-before-write`・`-kill-after-write`。失敗 5 の原因と対応:

| suite | 見えたこと | 原因 | 対応 |
|---|---|---|---|
| `-unmarked-rollback-unchanged` / `-abort-after-fence-no-release` | 「強制 abort が起きなかった」（前提不成立） | **harness**: 切断は master と map の先頭の replica だけ。3 コピーでは successor を operator が選び（map 順・spread・precheck）、切っていない slave が successor になって handover が普通に完了した。abort suite の最終 map は omc-abort-nodes-1 が master（切ったのは -2） | master を他の全 pod から切る（`Placement.others`、T9 と同じ方式）。「両方に適用された」の判定も全 pod に |
| `-abort-after-fence-no-release` | （上と別の欠陥） | **harness**: 印のある窓の fence 後の abort は V1' が無い（R-NR3）のに、S8 は「aborted map committed as v<N>」と「(attempt 2 of」を待つ。suite の確認文字列も operator のログに無い文面 | 新しい op `deleteMasterAbortAfterFence`: abort の行 + 「aborted after its fence point: no rollback map V1'」を待ち、V1' が**無い**ことと、fresh window の再 handover（`fresh window under generation`）の完了を確かめる |
| `-operator-down-hold-sticky` | 「no pod moved」 | **harness**: pod は作り直された（uid が変わった）が、harness は新しい incarnation が Ready のときだけ「動いた」と数え、全 pod の Ready を 300 s 待つ。HOLD の旧 master は設計上 Ready にならない | この suite だけ `oldMasterMayStayUnready`: 作り直された旧 master は Ready でなくてよく、他の pod は Ready でなければならない |
| `-kill-between-db-and-file` / `-kill-after-memory` | proxy 経路の CONNERR 18 / 19（326 / 361 ms）、client 経路 0 | **注入した crash の期待される効果**（製品の欠陥ではない）。install 後の旧 master の pod は Ready な replica で、all-pods の Service に入っている。seam が flared を殺すと、コンテナが戻るまで listener が無いのに pod は Ready のまま（readiness の ejection は 5 s × 3）なので、Service が振った接続が拒否される。`RestartWindow.lean` が flared の再起動で既に文書化している効果 | `killErrorBound`（4 つの kill suite だけ）: kind は CONNERR のみ・client 経路は 0・2 writer が 20 s に作れる数（20 ms に 1 回）以下・20 s 以内、**かつ旧 master の flared が実際に再起動したこと**を要求（しなければ前提不成立）。crash の無い切替の「エラー 0」の規則は変えない |

### 「397 s の no_partition_available」について（abort suite）

この run では abort は**起きていない**（上の harness の欠陥）ので、「fence 後の abort で partition が master 不在のまま止まる」ことの証拠ではない。ログから言えること: 最終の map は全 node で omc-abort-nodes-1 が master（active）。作り直された旧 master（-0）は 17 分以上 0/1 Ready（凍結のまま）。両 Service の約 1/3 のリクエストが `no partition available` で、残りは ACK。1 つの serving pod だけがエラーを返す形だが、**どの pod かは保存されたログからは分からない**（pod のログは ci-results にあるが、ここには無い）。製品の欠陥とも欠陥でないとも言わない。再実行は (a) 本物の fence 後の abort を通し、(b) 失敗時に各 pod の `own_role`・`left_guard`・`promotion_refused`・map version と operator の HANDOVER の行を出す。

## 2. 承認の出口の operator 側（`FlareCopyDiscardApproval` → `history left_exit`）

- operation に `left-rebuild` / `left-discard` を足した（CRD の enum、`leftHid`・`leftReason` の 2 項目）。operator は既存の承認（UID・期限・1 回限り）の検査（`CopyDiscardApproval.decide`）に、`leftReason` が必須・`leftHid` は任意（窓の無い broken のコピー）・他の operation にはこの 2 項目を付けない、を足した。
- 送る行: `history left_exit <requestId> <rebuild|discard> <podUID> <copyId> <hid|-> <reason> <expires_ms>`（`src/lib/left_rejoin.h` `exit_request`）。`expires_ms` は `expiresAt`（RFC 3339 UTC）をエポックのミリ秒にしたもの（`expiresMs`、純関数。flared の wall clock と比べられる）。
- flared の答え（`STAT history_result`）: `released` → `Applied`、`refused:spent`（この id は使用済み。最初の送信が効いて記録だけ失われた可能性）→ `Unknown`（再送しない・pod を調べる）、他の `refused:*` → `Refused`、答えなし → `Pending`（再送。flared は id を 1 回だけ受ける）。
- 試験: `flare_unit`（`checkCopyDiscardApproval` に 4 件: 検査・行・エポックの変換（4 つの既知の値と不正な形）・答えの分類）。E2E: 新しい suite `old-master-continuation-hold-approved-exit`（HOLD → 承認 → 凍結が終わる → 今の staged rebuild で Ready → 継続はしない → 同じ id の再送は Unknown/Refused）。**まだ実行していない。**
- 承認の出口の後の reconstruction の実機での確認（`resume_after_left_guard` が Slave/Prepare の reconstruction を起動する）は、上の suite が最初の実機の確認になる。

## 3. 実測

| 項目 | 状態 |
|---|---|
| V8（本番の WAL 量 r・適用速度 A・T_down） | **測っていない**。stage-0 文書の計画は「本番クラスタで read-only に coder が実測する。Pod の中からはやらない」。この Pod からはできない |
| V9（fence の fsync） | **この Pod のノードのローカル ext4（/build）で、marker の durable 化（tmp → fsync → rename → ディレクトリ fsync）と固定領域 + fdatasync を N=1000 ずつ**測った（下）。本番の PVC の storage class ではない。窓の E2E での前後比較（計画の (2)）は E2E の実行が要る |
| V11（`install_margin` / `confirm_ttl` / `left_grant_wait`） | V9 の最悪値の材料だけ（下の負荷あり）。ディスクの I/O 遅延の注入（`tc` / `dm-delay`）は kind の E2E が要る |
| V18（fence 後の abort の費用） | 今回の修正で、fence 後の abort の E2E（`-abort-after-fence-no-release`）が初めて実際の abort を通せる。書き込み不可の時間の差（今の rollback と fresh window）は、その run の `absentSummary` が材料になる。**未測定** |

### V9（この Pod のノード、ローカル ext4、/build、N=1000、200 byte）

| 手順 | 負荷 | p50 | p99 | max |
|---|---|---|---|---|
| tmp → fsync → rename → dir fsync（`copy_fs::write_file_durable` と同じ手順） | なし | 6.7 ms | 14.9 ms | 24.7 ms |
| 同上 | 別 thread が 1 MiB を fsync し続ける | 16.4 ms | 36.4 ms | 75.0 ms |
| 固定領域 + fdatasync | なし | 1.2 ms | 3.6 ms | 6.4 ms |
| 同上 | 同上 | 2.6 ms | 9.8 ms | 17.7 ms |

読み方（結論ではなく材料）: marker の手順（rename + ディレクトリ fsync）は固定領域より約 5 倍遅いが、どちらも窓の予算（`fenceWaitMs` 300 ms、`windowBoundMs` 2000 ms）の 1 桁下。このノードは同時に Lean のビルドが走っていた共有の SSD で、**本番の PVC の値ではない**。`install_margin`（既定 10 s）の根拠になる「fsync が止まる最悪値」は、ここでは負荷ありの max 75 ms まで。本番相当の PVC での再測定が、定数表の承認の前に要る。

## 4. §13.2 の残りの suite

この段で足したのは `old-master-continuation-hold-approved-exit` だけ。残りは、段 3 の文書の通り seam と負荷の作り方を決めてから書く（WAL・marker・copy_state の直接の書き換え、時計・fsync の停止、`pre-fence-cancel` を作る seam など、flared 側の test-only seam が要るもの）。新しい設計判断が要るものは無いが、seam が要るので、実行できない環境で推測で書くより、E2E の実行結果を見てから足す。

## 5. HOLD-B（`reswitch_after_install`）

選択肢と推奨を判断項目にまとめた: `docs/decision-old-master-hold-b.md`（ユーザーの判断待ち、どれも選んでいない）。**実装は設計の既定（HOLD-B で止める）と違い、今は自動の staged rebuild に任せている**（段 3 の文書 9.）。

## 6. E2E の実行（coder が GitHub で dispatch するもの）

全て multinode kind（`node-ops*` の group、single-suite でも `old-master-continuation-` は multinode になる。`.github/workflows/e2e-tests.yaml` の 591〜592 行）。suite 名（`E2E/Tests/OldMasterContinuation.lean` の `suiteOf "<name>"` と一致）:

- 修正の確認（優先）: `old-master-continuation-unmarked-rollback-unchanged`、`old-master-continuation-abort-after-fence-no-release`、`old-master-continuation-operator-down-hold-sticky`、`old-master-continuation-kill-between-db-and-file`、`old-master-continuation-kill-after-memory`
- 新しい: `old-master-continuation-hold-approved-exit`（group `node-ops-left-copy-f`）
- 前回成功（回帰確認）: `old-master-continuation-pvc`、`old-master-continuation-limits-missing-off`、`old-master-continuation-kill-before-write`、`old-master-continuation-kill-after-write`
- group 単位: `node-ops-left-copy-a` から `-f`（f が新しい）

## 7. 検証の範囲

- `kjob lake build FlareOperator flare_operator flare_e2e flare_unit` は成功。`kjob lake exe flare_unit`: **1707 checks passed**（段 3 の 1703 + 承認の出口 4）。
- 実行していないもの: **kind の E2E 全て**（修正の確認は GitHub の dispatch が要る。上の 6.）、`nix build .#test-flare-rocksdb` / `test-flare`（C++ は変更していないので再実行していない。段 3 の全 cutter の結果が基準）、V8、本番相当の V9。

## 8. 2 回目の E2E（49136553341、55d36b5f）の結果と修正

成功 6: `-pvc`・`-limits-missing-off`・4 つの `-kill-*`。失敗 4 の判定（log の行つき）:

| suite | 判定 | 根拠 | 対応 |
|---|---|---|---|
| `-unmarked-rollback-unchanged` | **harness**（製品は設計どおり） | operator の HANDOVER 行が全て `the old master omc-unm-nodes-0… is TERMINATING: no rollback map V1' (it would lose the acknowledged writes the pod's exit takes); handing over again to omc-unm-nodes-2…`。切断は効いた（Th で abort 済みで、この行は abort 後の rollback 判定の行）。`kubectl delete pod` した旧 master は Terminating で、`Handover.rollbackGuard`（d32a0896）は Terminating の旧 master に V1' を送らず次の候補へ再 handover する。S8 の待つ「aborted map committed as v<N>」は今の operator では書かれない | 新しい op `deleteMasterAbortTerminating`: abort（`draining -> aborted`・`not drained within`）と上の拒否の行を待ち、V1' が**無い**ことと、切断を外した後の再 handover の完了（`fresh window` か `attempt 2`）を確かめる。印の無い窓の「今の動作」を同じ強さで検査している（弱めていない）。`node-ops-switch-abortretry`（S8 本体）は触っていない |
| `-abort-after-fence-no-release` | **harness** | abort は意図どおり起きた（`aborted on Th=true; rollback map none applied by both=true`、再 handover 完了 10 s、最終 master は -2）。`moved=false` は harness の判定: 作り直された -0（uid が変わった: 689e9438… → 7b9ed471…）は fence 後の abort で凍結のまま（設計上 Ready にならない）なのに、`oldMasterMayStayUnready` を付けていなかった | この suite に `oldMasterMayStayUnready := true`。**製品の欠陥ではない**: 前回の 397 s の `no_partition_available` は abort が起きていない run のもので、今回は master 不在 25.7 s（切断中の V2 の窓）の後に -2 が master、エラーは 4 件（3 ms） |
| `-operator-down-hold-sticky` / `-hold-approved-exit` | **未確定**（harness か製品か、このログからは言えない） | 切替は完了（master -> -2、旧 master の uid は変わり 10 s で `all pods` の判定を通過（HOLD 許容の判定では Ready 不要））。その後 420 s 待っても `left_guard` が `hold…` にならない。保存された log は operator と flared の末尾 80〜200 行だけ（reconstruct の行）で、旧 master の guard の状態・窓が印付きだったか・record の有無が残っていない | 診断を足した: HOLD を待つ間、全 pod の `left_guard / left_rejoin_last` の変化を時系列で出し、HOLD に達しなければ全 pod の `left_*`・copy・role stats、operator の mark / grant / window / replica の行（全 log から）、各 pod の flared の rejoin・guard・rebuild の行を出す。**疑っていること（未証明）**: (a) 窓が印付きにならず今の rebuild の経路を通った、(b) 旧 master が D3（master を観測できない）/ D5（record 無し・grant 無しは skip）で待ち続け、D10 の HOLD に達しない（`left_rejoin.h`、D5 は grant が無いと `skip`）。次の run の `guard words:` と `no HOLD` の行で決まる |

### 再実行する suite（全て multinode kind、`E2E/Tests/OldMasterContinuation.lean` の `suiteOf` と同名）

`old-master-continuation-unmarked-rollback-unchanged`, `old-master-continuation-abort-after-fence-no-release`, `old-master-continuation-operator-down-hold-sticky`, `old-master-continuation-hold-approved-exit`（残りの 6 は変更なし）。

### 未証明
- HOLD の 2 suite の原因（上）。
- `node-ops-switch-abortretry`（S8 本体）も同じ理由（Terminating への V1' 拒否）で、この branch では待つ文字列が出ないはず。master には d32a0896 が無いので S8 は master では通る。この branch で S8 を流して確かめる必要がある（流していない）。

## 9. 3 回目の E2E（49146480828、7f07b070）の結果と修正

10 suite 中 5 成功（`-pvc`・`-limits-missing-off`・3 つの `-kill-*`）。leg は 124 で timeout（残りの suite は走っていない）。

| suite | 判定 | 根拠 | 対応 |
|---|---|---|---|
| `-unmarked-rollback-unchanged` | **製品の欠陥ではない**（d32a0896 の設計どおりの結果）。suite の誤差の規則が無かった | operator: V1 公開（master 不在の窓が開く）→ 10 s の drain が Th で abort → `is TERMINATING: no rollback map V1'` → 再 handover（a2）→ また Th で abort → 再々 handover（a3）が cut 解除後に V2。窓は V1 から V2 まで **26.7 s**（`absentSummary`）。この間 partition に master が無く、client 経路 4 / proxy 経路 2 の `no_partition_available`（1200 req/s のうち 6 件: 他は hold で遅れただけ）。master の pod は削除済みで、cut で全 pod から切られているので drain の証明が取れず、V1' を送れば pod の終了で ack 済みの write を失う（d32a0896 の理由）。**d32a0896 の前は V1' で master を戻していた**（Terminating の pod へ）ので、その代わりに「可用性」を捨てて「ack 済み write の保全」を取った変更の、意図した帰結 | `NodeOpsSwitch.abortNoV1Bound`（kind は `no_partition_available` のみ・40 件・40 s。`HandoverWindowE2E` S-F6、つまり d32a0896 自身の E2E と同じ上限を 1 つの kind に絞った）。**operator のログに V1' の拒否の行があったときだけ**使う（`v1Refused`）。V1' を送った run は 0 件のまま。通常の切替の「エラー 0」は変えない |
| `node-ops-switch-abortretry`（S8） | 同上（待つ文字列が古い） | 同じ HANDOVER の行（`is TERMINATING: no rollback map V1'`・`aborted -> requested`）。S8 も master の pod を削除する | abort の待ちを「V1' が commit された」**または**「V1' の拒否の行」の両方を受ける（d32a0896 の無い master でも通る）。どちらだったかをログから読み、拒否のときだけ上の上限、V1' のときは 0 件 |
| `-abort-after-fence-no-release` | **harness** | 切替は成功（master -2、エラー 4 件）。最終 map: -2 が master、-0（作り直された旧 master）が slave（`prepare`・Ready でない・凍結）、**-1 は proxy**（`own role=proxy partition=-1`）。harness は replica を map の slave から選ぶので -0 を読もうとして読めず UNOBSERVABLE。`redundant` も 600 s 待って false | `oldMasterMayStayUnready` の suite だけ: redundancy は要求せず（60 s だけ待つ）master が Ready であることを要求、凍結した旧 master のコピーは読まない（event に書く）。master の ack 済み write の欠落 0 は今までどおり検査する。**未確定**: 「-1 が proxy になって凍結した -0 が slave になる」のは operator の設計どおりか（replicas=2 per partition で、旧 master のコピーを第 2 のコピーとして残すため、と読んだが未確認）。次の run の最終 map と `own_role` で見る |
| `-operator-down-hold-sticky` / `-hold-approved-exit` | **試験の設定の欠陥**（harness と flared の seam の不一致） | 旧 master の `guard words: fenced:fenced / wait:no_grant`（19:08:59）が 424 s 変わらず、HOLD にならなかった（D5 / D3 ではなく、D10 の**待ち**の途中）。`testLimits` の `grant_wait_ms=60000` は効いていない: 同じ文字列に operator だけの `grant_ttl_ms` があり、`left_limits.h apply_test_overrides` は**未知の key で表全体を捨てる**（仕様）ので、flared は既定の 10 min（`left_grant_wait_ms`）のままだった。窓は印付き（`marked for the old master continuation`）で、D3/D5 の skip ではない | `apply_test_overrides` は `grant_ttl_ms` を（operator の key として）読んで無視する（`flare_unit` ではなく `test_left_rejoin.cc` に 1 件）。**他の suite の flared も、今度は本当に短い limits（confirm 30 s / margin 5 s / rejoin 30 min / pin）で動く**ので、`-pvc` と `-kill-*` を回帰として再実行する |

### 再実行する suite（全て multinode kind、1 run 最大 3）

1. `node-ops-switch-abortretry`、`old-master-continuation-unmarked-rollback-unchanged`、`old-master-continuation-abort-after-fence-no-release`
2. `old-master-continuation-operator-down-hold-sticky`、`old-master-continuation-hold-approved-exit`、`old-master-continuation-pvc`（flared の C++ が変わる）
3. `old-master-continuation-limits-missing-off`、`old-master-continuation-kill-before-write`、`old-master-continuation-kill-between-db-and-file`
4. `old-master-continuation-kill-after-write`、`old-master-continuation-kill-after-memory`（flared の limits が変わるので回帰）

### 検証・未証明
- `kjob lake build FlareOperator flare_operator flare_e2e flare_unit` 成功、`flare_unit` 1707 checks passed。`left_limits.h` の新しい分岐は単体の g++ でだけ確かめた（`apply_test_overrides` が 2 件・`grant_ttl_ms=0` は 0）。`nix build .#test-flare` / `test-flare-rocksdb` は**この run では流していない**。
- **未証明**: (1) 製品側で「terminating な master の abort 後の master 不在をもっと短くできるか」は調べていない（drain 10 s × 2 + cut の長さ。短縮は V1' の安全性と引き換えで、設計判断）。(2) 上の abort suite の -1 が proxy になる件。(3) HOLD の 2 suite が実際に 60 s で HOLD になるか（次の run）。
