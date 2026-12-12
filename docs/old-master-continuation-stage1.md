# 旧 master の継続（P6）段 1: flared の実装の記録

Issue `flare-old-master-discard`（P6）。設計: `docs/design-old-master-continuation.md` 改訂 12（reviewer 承認済み）§13.1「段 1」。
基準: `0f3b94ce`。**窓に継続の印が付かない限り、挙動は何も変わらない**（印を付けるのは operator で、定数表が未承認の間は付けない。flared には印を付ける経路が無い）。

この文書は、段 1 で入れたものと、設計書の文面を実装で決めた点、段 2 に残るもの、検証の範囲を記す。

## 入れたもの（項目 → 場所 → 試験）

| 項目 | 場所 | 試験（cutter） |
|---|---|---|
| 正準符号化と digest（d01 / d2 / dg / copy_state、SHA-256、ドメイン分離、golden） | `src/lib/left_digest.h`、`test/lib/gen_left_digest_golden.py`（python の独立参照）、`test/lib/left_digest_golden.txt` | `test_left_digest`（8） |
| 定数表（レビュー済み定数、**全値が placeholder・未承認**） | `src/lib/left_limits.h`（`reviewed = false`、`valid()` は偽、`continuation_approved()` は偽） | `test_left_pin` |
| WAL pin の owner 拡張（v2 marker、旧 master の owner に lease と絶対の hard cap、`decide` を owner の種類ごとに） | `src/lib/wal_pin.{h,cc}`、`storage_rocksdb.cc`（`wal_pin_set` 他）、`op_wal_pin.cc`（`release <hid> left:<copy_id>`）、`op_stats.cc` | `test_left_pin`（18） |
| 継続の記録 v2（`partition`・`gen`・`left_copy_id`・`copy_id'`・`committed_at_ms`・`prev_digest`・`d2`）。v1 は 1 バイトも変えず、読める | `storage_rocksdb.{h,cc}`（`continuation_record`）、`wal_standby_policy.h`（外部 standby は v2 を内包する v1 として読む） | `test_left_record`（12） |
| seal の引数（`left_copy_id`、H0 の map version、operator の d01）。後継は生の項目から d01 を再計算し、違えば `refused:d01_mismatch` | `storage_rocksdb_handover.cc`、`op_history.cc`（`seal` の 15 語の形） | `test_left_record` |
| commit が `left:<copy_id>` owner を、replica の pin と**同じ marker の書き込み 1 回**で、batch の前に取る。commit が失敗したら両方を外す。許可表（R-D）の検査 `check_record_binding` | `storage_rocksdb.cc`（`history_commit`、`check_record_binding`） | `test_left_record`（実際の `history_commit` の出力から作った記録が通る肯定の試験を含む） |
| `LEFT_FENCE` marker（応答の前に durable。crc、tmp + fsync + rename + dir fsync） | `src/lib/left_fence_marker.{h,cc}` | `test_left_guard`（10） |
| P0（`left_pending`）・F1..F5（`left_fence_begin` / `left_fence_finish`）・`left_pending_cancel` | `storage_rocksdb_leftguard.cc`、`op_history.cc` | `test_left_window`（16）、`test_left_op`（12） |
| 予約キー `__flare_repl_left_pending`（P0 の detail）、`__flare_repl_copy_state`、`__flare_repl_left_rejoin`（段 2 のために予約） | `storage_rocksdb.cc`（`is_reserved_key`） | `test_left_guard_disk`（予約キーの棚卸し） |
| `copy_state` の writer（遷移と同じ synced batch）: 新しい copy_id（`new_copy_identity`）、世代の +1（`bump_copy_generation`）、P0、cancel、swap の restore batch、switch の batch、role の割り当て（`serving`） | `src/lib/copy_state.h`、`storage_rocksdb_leftguard.cc`、`cluster.cc` | `test_left_window`、`test_left_guard_disk` |
| INV-LG `left_guard`: open の判定（G1・G2・G4）、role（`promotion_forbidden`）、map（`_reconstruct_node` の入口 + `op_node_sync`。tag の有無・role の変化の有無に依らない、V1' と最初の map を含む）、書き込みの関所（storage 層の 1 つのフラグ + drain）、local read の拒否 | `src/lib/left_guard.{h,cc}`、`storage_rocksdb*.cc`、`cluster.cc`、`op_node_sync.cc` | `test_left_guard`（全組合せ）、`test_left_guard_disk`（23 通りの損傷）、`test_left_op` |
| R-FROZEN: flared 起点の書き込み・flush・compaction・SetOptions を止める。凍結中は reconstruction も replication client も起動しない。RocksDB 自身の自動作業は止めず、論理状態 LS（latest・全 CF の全キー全値）の不変で見る | `storage_rocksdb.h`（`_w_*`）、`cluster.cc` | `test_left_window`（W1〜W11、`force_background_work_for_test`） |
| R-NR2: `fence_started` / `fenced` / `hold` は Master の role・promotion・自分を master にする map・release 型の命令を拒否（時計・世代・nonce に依らない）。`left_fence_release*` は存在しない命令（`refused:release_unsupported`） | 同上、`op_history.cc` | `test_left_window`、`test_left_op`、`test_left_guard`（`refuse` の表） |
| G1: `_emergency_reopen_empty` が identity（と copy_state）を作る | `storage_rocksdb.cc` | `test_left_guard_disk`、段 0 の `test_old_master_stage0`（表を更新） |
| swap の restore batch と switch の batch が `copy_state` を書き直し、`left_*` を消す（V13） | `storage_rocksdb.cc` | `test_left_guard_disk`（non-seed swap・seed swap・staged switch） |
| 予約キーの棚卸しと、`_db` への直接の書き込みが残らないことの cutter | — | `test_left_guard_disk` |

## 設計書の文面を実装で決めた点（設計の規則は変えていない）

1. **P0 は 2 つの媒体に書く**: §4.1 は予約キー `__flare_repl_left_pending`、§4.2.1a は「`copy_state` の `left_pending` に統合し別キーを持たない」と読める。依頼どおり**両方**を書く（`copy_state` の `left_pending` + detail キー、同じ synced batch）。`classify` は 3 者（marker・record・detail）が同じ hid・copy_id・epoch を指すことを要求する。
2. **記録 v2 の形**: v1 の 14 語を先頭にそのまま置き、`completed` の後に `v2 <partition> <gen> <left_copy_id> <copy_id'> <committed_at_ms> <prev_digest> <d2>` を付ける。外部 standby の parser（`wal_standby_policy.h`）は v2 の尾を持つ行を、それが内包する v1 の記録として読む。尾を認識しない古い parser は読めず skip する（v2 の記録は印のある窓だけ。出荷順は flared 先行）。
3. **許可表は実際の `history_commit` に合わせた**（改訂 12）: `master_id' == succ_master_id == left_master_id`、`incarnation'`・`copy_id'` は変化なし。`master_id'` の再生成（`cursor > seq` の分岐）は seal を失敗させず、記録が `h2_field_mismatch:master_id` で 3 者に拒否される。
4. **`kEnforceMissingRecord = false`（writer 段）**: 非空で記録の無いコピーは `unknown` にせず、ok（`record_missing_tolerated`、stats に出る）。次の role / identity の遷移で記録が付く（`note_role_serving` / `note_role_replica`）。reader 段で定数を反転する。`classify()` は引数で両方を試験済み。
5. **marker の cancel と再起動**: marker が `pending` のまま process が再起動すると open は `broken`（`pending_marker_at_open`）。この状態の cancel は拒否される（人の承認）。`left_pending_cancel` が受理されるのは同じ process の中で `fence_started` が立っていないときだけ。
6. **P0 の後の role 割り当て**: `note_role_serving` は `left_pending` の記録を `serving` に戻さない（pending の marker と `serving` の矛盾を作らない）。戻すのは cancel だけ。
7. **ゲートの拒否は storage エラーではない**: 書き込みの関所の拒否は `Status::Aborted`。`remove` の `on_storage_error` は呼ばず、世代・incarnation の永続化の失敗でも `_generations_broken` を立てない（`_persist_generation` が -2 を返す）。
8. **凍結した open**: master_id・世代・identity の初期化が書き込みを要するときは、その書き込みを諦めて open を続ける（`frozen_open`）。通常の旧 master は全部のキーを持つので書き込みは起きない（試験: 凍結 open は disk を変えない）。
9. **stats**: `left_guard`（常に）、凍結・窓の途中・拒否があるときだけ `left_guard_*`。pin の owner は `wal_pin_left_*`。
10. **`history` の新しい行**: `left_pending <hid> <g> <part> <leader_epoch> <map_version> <E> <left_copy_id> <left_master_id> <left_incarnation> <succ_master_id> <succ_incarnation> <succ_copy_id>`、`left_pending_cancel <hid> <g>`、`fence_report <hid> <g> <part> <V1> <wait_ms> marked <leader_epoch> <map_version> <E> <left_copy_id> <left_master_id> <left_incarnation> <succ_master_id> <succ_incarnation> <succ_copy_id>`（印の無い `fence_report` の 6 語は今のまま）。`fence_report` の応答の `fence_marker_durable 1` は、marker が durable になった後にだけ付く。
11. **別のコピーの記録・window の key は証拠にしない**: 予約キーを知らない旧版の flared は、master の WAL にある `__flare_repl_copy_state` / `__flare_repl_left_pending` を**ふつうの key として replica に適用する**（`wal_decoder` が捨てるのは `is_reserved_key` が知っている名前だけ）。ローリング更新でその replica を上げると、master のコピーを指す記録が見つかる。記録は自分が記述するコピーの id を名指すので、**自分の copy_id と違う記録・detail key は「別のコピーのもの」として無視**する（記録なしと同じ扱い。stats `left_guard_copy_state_foreign`）。marker は data_dir の証拠で、これは無視しない。旧版に戻す場合も、予約キーは旧版でふつうの key として見える（件数が 1 つ増え、dump に出る）。無害だが、戻す手順に書く。
12. **RESTORED のコピー**: backup の checkpoint から置いたコピー（`RESTORED` marker）は、checkpoint が運んできた記録・detail key を証拠にしない（open が新しい identity を作り、記録を `replica` で書き直す）。data_dir の `LEFT_FENCE` は証拠のまま。
13. **凍結したコピーを戻す手作業**: marker は copy ではなく data_dir に置く（copy の入れ替えを跨いで残る）。人が DB だけを消して作り直しても、`LEFT_FENCE` が残っていれば新しいコピーも `broken` になる。段 1 の手順は「data_dir ごと作り直す」か「`LEFT_FENCE` も消す」。承認つきの経路は段 2。

## 段 2 に残るもの

- `decide_left_copy`（D0〜D18）、`left_copy_rejoin`、`repl_left_confirm`（確認 latch）、`repl_left_installed`、`left_rejoin_grant`、install の 1 batch（`__flare_repl_left_rejoin`、`left_* → replica`、copy_id の世代 +1）。
- **人が承認した discard / rebuild の出口**: 段 1 の凍結したコピー（`broken` / `fenced` / `hold`）は、`hard_reset`・`quarantine_reset`・`switch_to_staging`・snapshot swap・`flush_all` を**全部拒否**する（`gate_allow` の token の仕組みはあるが、承認の消費と別 data_dir の rebuild の経路は段 2）。それまで凍結の解除は data_dir の手作業。
- pin の renew の operator 向けの命令（`wal_pin_renew_left` は storage にあり、cap で止まる。grant に束縛した命令は段 2）。
- 凍結中の `repl_sync_wal` の source としての振る舞いの E2E（後継の catch-up は WAL を読む。段 1 は WAL の読みを止めていない）。
- reader 段（`kEnforceMissingRecord` の反転と V15 の一覧）。operator の台帳・grant・印・V1' の guard は段 3。kind の E2E は段 4。

## 検証の範囲

- 新規の cutter 7 module（`test_left_digest` 8、`test_left_pin` 18、`test_left_record` 12、`test_left_guard` 11、`test_left_guard_disk` 13、`test_left_window` 17、`test_left_op` 12。段 0 の `test_left_copy_tail` 12 と `test_old_master_stage0` 13 は表を 1 か所更新して通る）。
- 既存の suite は**変更なし**で通る。変えた既存の試験は `test_old_master_stage0` の V6 の表だけで、その試験自身が「G1 を閉じたらこの表を更新する」と書いていた箇所（`_emergency_reopen_empty` を mint する側に移した。厳しくなる向き）。
- `nix build .#test-flare-rocksdb`（RocksDB 版の build、`make check` の全 cutter、flare-tests の sandbox の e2e）と `nix build .#flare`（RocksDB なしの版の build と `make check`）。結果は Issue の報告に書く。
- 実行していないもの: kind 上の E2E（段 4）、実機での fsync の遅延（V9）、書き込み量（V8）、abort の費用（V18）。operator は触っていない（Lean は未実行）。
