# 旧 master の継続（P6）段 3: 継続の経路を端から端まで通す（flared の再合流 + operator の I/O）

Issue `flare-old-master-discard`（P6）。設計: `docs/design-old-master-continuation.md` 改訂 12（reviewer 承認済み）§5・§6・§6.2・§7・§8・§13.1「段 2・段 3」・§13.2。
基準: `777f5dd3`（段 1 の flared + 段 2 の operator、どちらも inert、reviewer 承認済み）。**定数表は未承認（`Limits.shipped.reviewed = false`、`valid` は偽）のままで、operator は窓に継続の印を付けない。** 段 3 の経路は全て印のある窓の先にあり、本番では動かない。試験は自前の定数表と test-only seam で動かす。

この文書は、段 3 で入れたもの、設計の文面を実装で決めた点、**段 2 の誤りの訂正**、試験の範囲、段 4 に残るものを記す。

## 入れたもの

### flared（段 1 の「段 2 に残るもの」）

| 項目 | 場所 | 試験（cutter） |
|---|---|---|
| `decide_left_copy`（D0〜D18）。純関数。`continue` は全条件が揃う 1 通りだけ（壊れる行の全部分集合 2^21 を数えて縛る） | `src/lib/left_rejoin.h` | `test_left_rejoin`（29） |
| `left_copy_rejoin` = ドライバ `left_rejoin_attempt`（読む・probe・決める・confirm・排他ロックの中で決め直す・install）、HOLD は sticky の marker（`hold:<reason>`）、再起動で解けない | `storage_rocksdb_leftrejoin.cc` | `test_left_rejoin_disk`（33） |
| `repl_left_confirm`（H4: 記録・pin owner・latch）、`repl_left_installed`（latch 解除）。latch が有る間は後継が新しい handover の `left_pending` / `fence_report` を `left_confirm_busy` で拒否する（§6.2） | `op_repl_left_confirm.{h,cc}`、`storage_rocksdb_leftrejoin.cc`、`op_history.cc` | `test_left_rejoin_disk`・`test_left_rejoin_op`（17） |
| `repl_left_grant` の flared 側 = `history left_rejoin_grant`（operator の行、段 2 で固定）。dg を生の項目から再計算し、marker・copy_id・hid・世代・lease の世代・map version・期限に束縛。`history left_rejoin_revoke`（best effort） | `left_rejoin.h` `check_grant`、`op_history.cc` | 同上 |
| install = 1 つの synced batch（epoch・reason・master_id・cursor S・rebuilt_from・H5 `__flare_repl_left_rejoin`・copy_state replica・`left_pending` の削除・copy_id の世代 +1）。閉じた gate を install の token 1 つで通す。COPY_ID ファイル・メモリ・marker の削除が続く。**途中の死**は次の open が H5 から片づける（`rejoin_before_write` / `between_db_and_file` / `after_write` / `after_memory` / `after_marker` の全点を試験） | `storage_rocksdb_leftrejoin.cc` `_left_install`・`_lr_settle_at_open`、`storage_rocksdb.cc`（open の呼び出し） | `test_left_rejoin_disk` |
| 人が承認した discard / rebuild の出口 `history left_exit`。承認は pod UID・copy_id・hid・凍結の状態・期限・1 回限りに束縛し、flared が全部を自分で検査する。承認が通ると凍結が終わり（copy_state `replica`・marker の削除・guard ok）、コピーは**既存の rebuild / discard-before-copy に戻る**（継続しない） | `left_rejoin.h` `check_exit`、`storage_rocksdb_leftrejoin.cc` `_left_exit_release` | `test_left_rejoin`・`test_left_rejoin_disk`・`test_left_rejoin_op` |
| pin renew の operator の命令 `wal_pin renew <hid> left:<copy_id> <grant_id> <d2>`。confirm が束縛した grant の分だけ（再起動後は後継の記録の d2 に束縛）。cap を超えない | `op_wal_pin.cc`、`storage_rocksdb.cc` `_wal_pin_renew_left_locked` | `test_left_rejoin_disk`・`test_left_rejoin_op` |
| 後継の probe の拡張 `repl_continuation <E> copy`（`COPY <copy_id>` と `REASON <reason>` を足す。`copy` なしは 1 バイトも変わらない） | `op_repl_continuation.{h,cc}` | `test_left_rejoin_disk` |
| 再合流後の reconstruction の起動 `cluster::resume_after_left_guard()`（凍結の間に起動されなかった Slave/Prepare の reconstruction を、install と人の承認の後に起動する） | `cluster.cc` | `test_left_rejoin_op`（呼び出しの回数） |
| validator の tick（`left_guard` が `fenced` の間、各 tick でドライバを回す。grant が来ない場合の `left_grant_wait_ms` の経過 → sticky HOLD） | `handler_source_validator.cc` | `test_left_rejoin_op`（入口の棚卸し） |
| stats `left_rejoin_*`（grant・last・installed・latch・confirm の数・exit）。guard と rejoin の行は storage が作る（`left_stats_pairs`）ので、operator が読む形が 1 か所 | `storage_rocksdb_leftrejoin.cc`、`op_stats.cc` | `test_left_rejoin_wire` |

### operator

| 項目 | 場所 | 試験（Lean `flare_unit`） |
|---|---|---|
| grant の送信と**台帳の CAS を送信の前に**書く（`granted` と書いた entry の後ろに送信がある）、期限（失効 → 回収して fallback）、revoke（次の handover の開始が未使用の grant を回収する、best effort）、resend（旧 master が grant を持っていないとき、5 秒に 1 回まで） | `Operator/LeftIo.lean`（`recordStep` / `grantStep` / `grantedStep` / `installedStep` / `stepKept`）、`Operator/Handovers.lean`（`leftWorld`・kept entry の枝・開始の待機） | `UnitTestsLeftIo`（各 step、書き込みの拒否、旧 master が読めない、各 fallback、再起動、鎖） |
| `repl_continuation <E> copy` の probe と `checkRecord`（→ `recorded`）、pin owner の確認、**終わった entry の保持**（`sealed` を含む。記録の読み戻しの前に落とさない） | `OldMasterContinuation.lean` 7 節（`parseProbe`・`recordDecision`・`keepAfterDone`） | 同上 |
| `installed → caughtUp` の監視と `wal_pin release … left:<copy_id>`（旧 master の cursor が S を越えたとき）。その間は `wal_pin renew` を grant に束縛して送る | `installedAct`・`installedStep` | 同上 |
| Event（`FlareOldMasterContinued` / `…ContinuationFallback` / `…Hold` / `…AbortedAfterFence`）と metric（`flare_operator_left_copy_continued_total` / `fallback_total` / `hold_total`） | `transitionEvent`・`holdEvent`、`Metrics/Prometheus.lean` | 同上 |
| CRD の読み戻し: `handovers` は `x-kubernetes-preserve-unknown-fields` で `leftCopy` は削られない。説明を `crds.yaml` に足し、JSON の往復（`keptSinceMs` / `grantSentMs` を含む）を単体で縛り、kind の suite が読み戻す | `helm/flare-operator/templates/crds.yaml`、`LeftCopy.lean` | `UnitTestsLeftIo`（台帳）、E2E（段 4 で実行） |
| HOLD の forbidden 分類と `PromotionEvidence.continuedFor` の結線。install された旧 master（追いつくまで）の継続した履歴（node・master_id・E'）を `contHistC` / `contHistI` に足す | `OldMasterContinuation.lean` `leftContinuedHistory`、`Main.lean` | 同上 |
| 継続の entry が kept の間は次の handover を待たせる（`leftGrantWaitMs` まで） | `deferNext`、`Handovers.lean` の開始の枝 | 同上 |

### test-only seam（本番では未設定。この文書で明示する）

| seam | どこ | 用途 |
|---|---|---|
| `FLARE_OPERATOR_TEST_APPROVE_LEFT_LIMITS=1`（operator の環境） | `LeftCopy.lean` `Limits.testApproved` / `Limits.current` | E2E で継続を走らせる（定数表の承認の代わりではない。`reviewed` と 2 つの admission の限界値だけが `shipped` と違う）。どの manifest・chart・既定も設定しない |
| `FLARE_TEST_LEFT_LIMITS=key=value,…`（operator と flared の環境） | `LeftCopy.lean` `Limits.withOverrides`、`left_limits.h` `apply_test_overrides` | E2E の待ちを短くする。**全部か何もしないか**で、不正な値・順序を満たさない値は表を変えない。operator は approve seam がある間だけ読む |
| `FLARE_TEST_REJOIN_CRASH_AT=<point>` と `FLARE_TEST_REJOIN_CRASH_ONCE_DIR=<dir>`（flared） | `storage_rocksdb_leftrejoin.cc` `crash_at` | install の途中で process を殺す（volume ごとに 1 回） |
| `FLARE_TEST_LEFT_HOLD_FILE=<file>`（operator） | `LeftIo.World.held` | ファイルが有る間 grant の step が何もしない（operator / API の不通の模擬） |
| `storage_rocksdb::_test_wall_ms` / `_test_mono_ms`（cutter のみ） | `storage_rocksdb_leftrejoin.cc` | 時計を動かす |

## 設計の文面を実装で決めた点（設計の規則は変えていない）

1. **ドライバの置き場**: 旧 master の flared は grant の行を受けた op の中で決め（後継を dial して probe・confirm する）、さらに validator の tick で `left_guard = fenced` の間回す。ネットワークの前後の読みは `left_peer`（`left_rejoin_peer.h`）の interface の向こうで、tcp 版は node map の partition の master を 1 問ごとに短い deadline で dial する。cutter は後継の**実の op**（`repl_continuation`・`repl_left_confirm`・`repl_left_installed`）を呼ぶ peer を使う。ドライバは 1 つずつ（`_lr_attempt_mutex`）。
2. **D5**: 記録が無い・読めない場合は、grant が無ければ skip（`no_record`）、grant が有れば HOLD（`no_record`）。別の窓の記録（from_epoch が自分の epoch でない）・後の切替（to_epoch / master_id / incarnation / copy_id' が違う）は `re_switched`。probe は後継の copy_id を持たないので `copy` の拡張で運ぶ。
3. **D10**: 3 つの reason（`no_grant` / `grant_expired` / `grant_mismatch`）はどれも `left_grant_wait_ms` まで wait、超えたら sticky HOLD。受信時に dg が合わない grant は保存しない（`refused:dg_mismatch`）。wait の起点は、旧 master が Slave/Prepare かつ marker を持つと最初に分かった時刻（process が再起動すると数え直す。凍結のままなので安全側）。
4. **D14 / D15**: 後継の最新が S のとき（S+1 以降が無い）は NEXT を要求しない（wait し続けない）。後継の最新が S より小さければ `wal_gap`。
5. **D12 / D13**: `latest != L` は 1 つの内部キーでも HOLD。L が batch の境界であることは `left_copy_tail.h` の `judge_tail`（段 0）で見る。
6. **D17 の再確認**は排他ロックの中で D2・D8・D12 に当たる値（epoch・copy_id・master_id・incarnation・latest・guard・marker）を読み直し、最初の読みと違えば HOLD（`changed_under_lock`）。latch の期限は旧 master 自身の単調時計で、確認の要求を出す前に起点を取る（`confirm_ttl_ms − install_margin_ms` を越えたら `confirm_expired`）。
7. **sticky HOLD の書き方**: marker の state を `hold:<reason>` に書き直す（DB には何も書かない）。最初の reason が残る。再起動後の open は `hold` と判定する（試験済み）。
8. **人の承認の出口を「凍結を解いて既存の経路へ戻す」にした**: 凍結中の `hard_reset` などを承認で個別に通す案（段 1 の文書の書き方）は、凍結の間は reconstruction も replication client も起動しないため、rebuild の入口が無い。承認が通ると copy_state を `replica`・marker を削除・guard を ok にして Slave/Prepare の reconstruction を起動し、あとは今の staged rebuild / discard-before-copy が働く。承認は 1 回限り（id を process が覚える）で、**継続はしない**（epoch は旧 master のまま）。途中で死んだ場合は replica の記録と marker が並んで次の open が `broken` になり、承認を取り直す（今より悪くならない）。
9. **HOLD-B（§6.2 の `reswitch_after_install`）は作っていない**: install の後に epoch が進めば、そのコピーは E' の遅れた replica として今の経路（follower が epoch_mismatch → 既存の staged rebuild）に任せる。設計は「自動の rebuild をしない」としているので、段 4 / 有効化の前に決める（下の「残るもの」）。
10. **pin renew の束縛**: confirm が覚えた grant（メモリ）か、後継の記録の d2（永続）。後者は後継の再起動後のため。d2 は秘密ではないので、偽の renew は cap で止まる（可用性の費用だけ、安全には効かない）。
11. **operator の `notBeforeMs`（記録の commit 時刻の下限）は 0 を渡す**: 記録は hid に束縛されており（窓ごとに一意）、別の窓の記録の流用は hid の不一致で既に落ちる。時刻の下限は台帳に flared の wall clock の窓の開始が無く、operator の再起動で単調時計が使えないため。
12. **operator は旧 master を昇格させない・release しない**: kept entry の step が旧 master に送る行は `stats` と grant（と revoke）だけ、後継へは `stats`・probe・`wal_pin renew` / `release` だけ（試験で全 step の送信の集合を縛る）。map・role・昇格の送信は無い。

## 段 2 の誤りの訂正

- **`leftGuardForbids` と grant の判定は `left_guard` の stats の値の全体を比べていた**。実際の flared は `fenced:fenced`・`hold:hold:no_grant`・`broken:<why>`（`<state>:<why>`）と出す（`ok` だけが単独）。`guardStat == "fenced"` は実機の fenced の旧 master に当たらず、**fenced の旧 master が promotion の候補として forbidden にならなかった**（`startsWith "hold"` などは当たる）。state の語（最初の `:` の前）で比べるように直した（`guardWord`）。実際の flared の出力を golden にして（下）、両方の言語で縛った。

## 試験

- **cutter**（`test/lib`、`nix build .#test-flare-rocksdb` の `make check` に入る）: `test_left_rejoin`（29: D0〜D18 の各行、`continue` が 1 通りだけ、grant・confirm・H5・exit の純関数、limits の seam）、`test_left_rejoin_disk`（33: 2 つの実 storage で P0 → fence → open / seal / arm / commit → grant → install、実 op を通す peer、install は 1 batch で user key に触れない、行の各 reason、wait → sticky HOLD、revoke、期限、各 install 点の死、confirm と latch、pin renew、人の承認）、`test_left_rejoin_op`（17: op の形、grant op がドライバを回す、exit op、confirm / installed、latch と次の handover、wal_pin renew、tcp peer を canned server に対して、入口の棚卸し）、`test_left_rejoin_wire`（1: **flared ↔ operator の往復**。operator の行で実 op を operator の順に通した各段の flared の答えを golden（`test/lib/left_rejoin_wire_golden.txt`）と比べる。`FLARE_LEFT_WIRE_GOLDEN_REGEN=1` で再生成）。
- **Lean**（`UnitTestsLeftIo`・`UnitTestsLeftWire`）: 各 I/O step を canned な世界（送った行・台帳の書き込みの数・時計・書き込みの拒否）で、再起動（entry を JSON から読み戻す）、失効・revoke、鎖（sealed → … → caughtUp）。`UnitTestsLeftWire` は同じ golden（`flare_operator/FlareOperatorTests/left_rejoin_wire_golden.txt`、`scripts/check_left_golden_copy.sh` で同一に保つ）を operator の parser で読む。
- **kind の E2E**（設計 §13.2、**書いて matrix に登録した。定数の承認の seam が無いと継続が走らない。この段では実行していない**）: `E2E/Tests/OldMasterContinuation.lean` の 9 suite（`old-master-continuation-pvc` / `-limits-missing-off` / `-unmarked-rollback-unchanged` / `-abort-after-fence-no-release` / `-kill-before-write` / `-kill-between-db-and-file` / `-kill-after-write` / `-kill-after-memory` / `-operator-down-hold-sticky`）。`.github/workflows/e2e-tests.yaml` の group `node-ops-left-copy-a`〜`e`。

## 段 4 に残るもの

- **kind の E2E の実行**と、実行して出る修正。§13.2 の一覧のうち、この段で書いたのは上の 9 suite。残りは（`…-boundary-writes` / `-l-minus-1` / `-pin-lease` / `-pin-hard-cap` / `-reswitch-*` / `-install-after-latch-expiry` / `-pre-fence-cancel`（生きている旧 master で窓が fence の前に終わる場面を作る seam が要る）/ `-abort-after-fence-fresh-window` / `-abort-after-fence-failover` / `-fenced-master-refused-restart` / `-copy-state-*` / `-left-guard-*` ほか）、段 1 の flared の guard の試験が cutter で縛っている部分が多く、kind では seam と負荷の作り方を決めてから書く。
- **人の承認の出口の operator 側**（`FlareCopyDiscardApproval` から `history left_exit` を送る経路）。flared の検査と出口は入った。
- **承認の出口の後の reconstruction の実機での確認**（Slave/Prepare の role の shift を `resume_after_left_guard` が再実行する。mock の cluster では呼び出しの回数だけ）と、**install の後の reconstruction（cursor S からの WAL の増分）の実機での確認**。
- **HOLD-B（上の 9.）の扱いの決定**。
- 実測 V8（書き込み量・適用速度）・V9（fence の fsync）・V11（`install_margin` / `confirm_ttl` / `left_grant_wait`）・V18（abort の費用）。定数表の承認（`Limits.shipped` / `left_limits.h` の値と `reviewed`）の根拠になる。
- reader 段（`kEnforceMissingRecord` の反転、V15 の一覧）。

## 検証の範囲

- out-of-tree の全 cutter（`/build` に `git archive` で展開、`./configure --with-rocksdb`、`make -C src` と `make -C test/lib`、`run-tests.sh`）: **6161 test、4,548,537 assertion、failure 0、error 0**（omission 2 は `FLARE_BLOB_GC_SOAK_DIR` が無いときの測定専用の既存の試験）。段 3 の新規は `test_left_rejoin` 29、`test_left_rejoin_disk` 33、`test_left_rejoin_op` 17、`test_left_rejoin_wire` 1。既存の suite は変更なしで通る。RocksDB なしの版の `make -C src` も通る。
- `kjob lake build FlareOperator flare_operator flare_e2e flare_unit` は成功。`kjob lake exe flare_unit`: **1703 checks passed**（既存の checks は変更なしで通り、段 3 は `UnitTestsLeftIo` と `UnitTestsLeftWire` を足した）。
- `scripts/check_safety_evidence.py --base origin/feature/lossless-switch` は通る。`scripts/check_left_golden_copy.sh` も通る（2 つの golden の複製が同一）。
- 実行していないもの: kind 上の E2E（段 4）、flared と実 operator の往復（cutter の peer は後継の実 op を呼ぶが、tcp は canned server まで）、実機の fsync・書き込み量・abort の費用（V8 / V9 / V11 / V18）、`nix build .#test-flare-rocksdb`（同じ cutter を out-of-tree で全部回した）。
