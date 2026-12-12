# 旧 master の継続（P6）段 0: コードでできる検証の結果

Issue `flare-old-master-discard`（P6）。設計: `docs/design-old-master-continuation.md` 改訂 11（reviewer 承認済み）§13.1「段 0」。
基準: `ba649132`（`fix/handover-window-s4-2` の `e2134b85` + 承認済みの設計）。**挙動は何も変えていない。**
行番号は基準のもの（`src/lib/storage_rocksdb.cc` は本変更で未編集）。

この文書は、設計が前提にしている事実を**コードで確かめた結果**と、確かめられなかったものの**測定の計画**を記す。設計書本体は変えていない
（影響があるものは下の「設計への影響」に書き、設計書の改訂は別の作業で行う）。

## 追加したもの（すべて試験用。flared からは呼ばれない）

| ファイル | 内容 |
|---|---|
| `src/lib/left_copy_tail.h` | V3: `left_tail::judge_tail(L, latest, batches, is_reserved)`。`(L, latest]` が空か・予約キーだけか・ユーザーキー（または別の column family）を含むか・判定不能か、`L` が batch の境界か。I/O なしの純関数（header のみ、`src/lib/Makefile.am` の ENABLE_ROCKSDB に登録）。 |
| `test/lib/test_left_copy_tail.cc` | V3 の cutter（12 件）。手作りの batch（全 verdict と全 reason）と、実 RocksDB が `get_updates_since(L, …, applied_through = L)` で返す batch（`latest == L` の空、境界、batch の途中の L、`latest < L`）。 |
| `test/lib/test_old_master_stage0.cc` | V1・V4・V5・V6・V12・V13(4) の事実を縛る cutter（13 件）。下の各節に名前を挙げる。 |
| `test/lib/Makefile.am` | 上の 2 つを `ENABLE_ROCKSDB` の `noinst_LTLIBRARIES` に追加。 |

実行（out-of-tree、`/build/p6s0` に `git archive` で展開）:

```
nix develop -c bash -c 'cd /build/p6s0 && ./autogen.sh && ./configure --with-rocksdb=<rocksdb 8.3.2> && make -j8 -C src \
  && make -C test/lib test_left_copy_tail.la test_old_master_stage0.la && cd test && NO_MAKE=yes ./run-tests.sh \
  --test-case=test_left_copy_tail --test-case=test_old_master_stage0'
```

結果: `test_left_copy_tail` 12 件、`test_old_master_stage0` 13 件、すべて pass（`25 test(s), 0 failure(s)`）。Lean は触っていない。

## 一覧（V → 結果 → 設計への影響）

| V | 結果（要約） | 設計への影響 |
|---|---|---|
| V1 | 既存コピーの起動は DB に何も書かない。clean 停止は**予約キー 1 個の書き込み 1 回**（count record の Put、count が不明なら Delete）で `latest` が **L+1** になる。fence 後に書き込みを保留する仕組みは**今は無い**（role だけが止める）。保留すべき書き込み箇所は約 45（表 V1-3） | **あり（小）**: §4.3 の「clean 停止の記録を保留」は count record（`__flare_count_record`）が実体。ゲートは**ロックでは作れない**（表 V1-3）ので 1 つのフラグを全書き込み箇所で見る形にする |
| V2 | 担当外（設計の V2）。コードで分かった範囲だけ V1 の表に書いた | — |
| V3 | `judge_tail` を実装し、実 RocksDB の挙動に対して縛った。`get_updates_since(L, …, L)` で「空 = 境界かつ空」「最初の batch の sequence が L+1 = 境界」「≤ L = batch の途中」が判定できる | なし（設計 §2 P-a / P-b・D12・D13 のとおり実装できる）。meta CF の行は「予約キーだけ」に数えない（保守側） |
| V4 | 窓の中の旧 master の `latest` が L のままかは、**今はだれも検証していない**。書き込みが入りうる経路は 3 つ（reaper の 1 chunk の競合・降格後も `lazy_expiry_delete` が立ったままの読み・in-flight の forward）。E2E での観測方法を下に書いた | **あり（小）**: lazy expiry の読みは user key の Delete を書く（試験で確認）。§4.2 の④「local read の拒否」は必須で、書き込みの関所だけでは足りない |
| V5 | master が作ったコピーは meta CF に行を持たない（replica の apply だけが label 行・tombstone 行を書く）。行が無いキーは epoch と cursor だけで決まる。replica の既存の継続も同じ扱い | なし。ただし install の batch は `repl_last_lsn = S` と epoch / master_id を**同じ batch** に書く（既存の `standby_continue_chain` と同じ形） |
| V6 | 内容を差し替える全経路を列挙し、copy_id が回転することを試験で縛った。**例外が 2 系統**（WAL 適用は同系列の継続、merging dump は `copy.partial`）あり、**ギャップが 1 つ**（`_emergency_reopen_empty` の swap_in 経路） | **あり（小）**: D8 は「同じ copy_id = 同じ内容系列」とは言えない（merging dump は同じ copy_id で内容が変わる）。`copy_partial` と `master_id` の変化で別に止まるが、設計に明記する。ギャップ G1 は段 1 で閉じる |
| V7 | `wal_pin` の owner 拡張の影響範囲を列挙した。**`wal_pin_max_ms` は 120 秒の定数で設定の経路が無い** | **あり（大）**: §7.2 / §12 の pin の期間（lease 30 分、`left_rejoin_max_ms` 6 時間、`wal_pin_max_ms` 以内）は今の定数と両立しない。上限の持ち方を設計で決める |
| V8 | 測定が要る（計画あり） | — |
| V9 | 測定が要る（計画あり） | — |
| V10 | master の役割を受ける経路と user key を書く経路を全部列挙した（表 V10-1・V10-2）。`left_guard_check` の 4 か所のうち書き込みの関所は `pre_proxy_write` では**足りない**（9 経路が通らない）。`flush_all` は replica でしか拒否しない | **あり（中）**: 関所は storage 層に置く。`op_flush_all`・`op_dump`・`op_orphan_purge`・reaper・get の lazy expiry・WAL / forward の apply・snapshot swap を明示的に列挙して試験で縛る |
| V11 | 測定が要る（計画あり） | — |
| V12 | `history_commit` は incarnation も copy_id も**変えない**。`master_id'` は後継の**現在の** master_id で、通常は `left_master_id` と**同じ**。記録 v1 は 14 語で copy_id・gen・partition・時刻を持たない | **あり（大）**: §3.1.2 の許可表の `incarnation' > succ_incarnation`（厳密に大）と `master_id' ≠ left_master_id` は、今の commit では**常に偽**になり、全ての窓を拒否する。「等しい」に直すか、commit が書くものを変える |
| V13 | 書き込み箇所と予約キー・DB を消せる経路を全部列挙した。**snapshot swap / staged switch は source の予約キーを消さない**（新しい `copy_state` キーがそのまま移る）。`paranoid_checks` / `verify_checksums` は有効。flush / compaction / checkpoint / WAL sync / 再 open は sequence を進めない（試験で確認） | **あり（中）**: 新しい予約キーは swap の restore batch（`:4979-5016`）と switch の batch（`:1189`）で明示的に消す（または書き直す）。さもないと replica が source の `copy_state` を引き継ぐ |
| V14 | peer protocol に認証は**無い**（`repl_sync_wal`・`repl_continuation`・`repl_snapshot*`・`history`・`wal_pin`・`copy_discard`・`flush_all` のどれも） | なし（設計の前提どおり）。ただし pin の進捗を peer の申告する cursor から進める案（§7.2）は、偽の申告で pin を縮められる（可用性だけの影響）ので申告で release しない |
| V15 | 担当外（writer 版が先） | — |
| V16 | 設計 §4.2.1b.1 の表を今のコードで再確認した。**表は成り立つ**。行番号は基準が違うので差し替えた | なし |
| V17 | (1) V1' の送信は `runHandovers` の 1 点に集まる（確認）。(2) flared の master の適用経路を列挙した。**`history_map_gate` は tagged な map にだけ効き、V1'（master/down → master/active）は role の変化ではないので `_shift_node_role` を通らない** | **あり（中）**: R-NR2 の「map」の関所は `op_node_sync` の tag の有無に依らない新しい検査と、`_reconstruct_node` の入口（起動時の登録応答の経路）の両方に要る |
| V18 | 測定が要る（計画あり） | — |

設計への影響が**ある**ものの要点（設計書の改訂の材料）:

1. **V12（大）**: §3.1.2 の許可表。incarnation・copy_id（gen）は commit で**変わらない**、master_id' は**通常 left と同じ**。
2. **V7（大）**: `wal_pin_max_ms` が 120 秒の定数（`storage_rocksdb.h:281`）。owner の lease を数分〜時間にするには上限の持ち方を決める必要がある。
3. **V10 / V17（中）**: 書き込みの関所は storage 層。map の関所は `_reconstruct_node` と `op_node_sync`（tag なしを含む）。`flush_all` を含む 9 経路。
4. **V13（中）**: swap / switch の batch で新しい予約キーを消す。
5. **V6（小）**: ギャップ G1（`_emergency_reopen_empty`）、merging dump の例外。

---

## V1: 起動と clean 停止が書くキー、fence の後の書き込みの保留

### 結果

**起動（既存のコピー、全ての予約キーが揃っている）は DB に何も書かない。** 試験 `test_v1_start_of_an_existing_copy_writes_nothing`（3 回再起動して `latest` 不変）。

`storage_rocksdb::open()`（`:1950-2161`）が書きうるものは、すべて「その状態が無いとき」だけ:

| 書き込み | 条件 | 場所 |
|---|---|---|
| `__flare_repl_master_id`（sync Put）+ `__flare_user_write_state = pristine` | master_id が無い（新しい DB） | `_load_or_generate_master_id` `:367-410`（`:395`, `:407`） |
| `__flare_user_write_state`（sync Put） | 前の process が restore の予約を残した | `_recover_restore_reservation` `:521-558` |
| `__flare_repl_source_epoch` / `__flare_repl_incarnation`（sync Put）、`__flare_repl_source_epoch_reason = new` | 無い（新しい DB、旧形式） | `_load_or_init_generations` `:764-809`（`:785`, `:802`） |
| `__flare_copy_id`（sync Put）+ `COPY_ID` ファイル | staging・`RESTORED` marker・キーもファイルも無い | `open()` `:2093`, `:2108`, `:2123`（+ `__flare_restored_unverified` `:2115`） |
| 完了した bulk の receipt（`__flare_bulk_chain` / `__flare_bulk_pending`） | bulk の途中で落ちた | `recover_bulk_pending` `:691`, `_finalize_bulk_receipt` `:649-664` |
| meta column family の作成 | 古い DB に無い | `_open_db` `:1918`（MANIFEST のみ。sequence は進まない: 上の試験で確認） |

RocksDB 自身の open（WAL の回復、新しい WAL ファイル、MANIFEST）は sequence を進めない（試験で、再 open の後も `latest` 不変）。

**起動の後の書き込み**は open ではなく**最初の map の適用**で起きる: 自分が master になる shift（`cluster.cc:3098-3136`）で `advance_source_epoch("promotion")`（epoch と reason の 2 Put、`:1793-1825`）、`regenerate_master_id`（`cursor > seq` のとき）、`set_repl_last_lsn`。これは §4.2.1b.1（V16）の「boot shift」と同じ経路で、`left_guard` が拒否する側にある。

**clean 停止**（`flared::shutdown()` → `storage->close()`、`flared.cc:898` → `storage_rocksdb.cc:2163`）は `_write_count_record()`（`:1217-1245`）を呼ぶ。`_count_record_on_close` は既定で真（`storage_rocksdb.h:527`）:

- count が exact なら `Put(__flare_count_record, "<count> <seq+1> <copy_id>")`（`:1241`）。
- exact でなければ `Delete(__flare_count_record)`（`:1224`）。

どちらも**予約キー 1 個・RocksDB の 1 sequence**。したがって clean 停止した旧 master の `latest` は **L+1** で、`(L, L+1]` は予約キーだけの 1 batch（`wal_tail_only_reserved` は `tail_only_reserved`）。試験: `test_v1_clean_stop_writes_exactly_one_reserved_record`、`…_with_an_unknown_count_writes_a_delete_of_the_record`、`…_without_the_record_leaves_latest_at_L`（`set_count_record_on_close_for_test(false)` なら L のまま）。kill -9 では書かれない。

### fence の後に書き込みを保留できるか（V1-2）

**今は保留する仕組みが無い**（`write_gate` / `suppress` の語は src に無い）。旧 master を静かにしているのは **role だけ**: V1 の map で master/down になり、client の書き込みは `pre_proxy_write` が転送し（`cluster.cc:2300-2441`）、reaper は `_is_reap_target()`（active な master だけ。`handler_reaper.cc:72`, `:100`, `:163`）で止まる。

保留すべき DB への書き込み箇所（`storage_rocksdb.cc` と `storage_rocksdb_handover.cc` の `_db->Put/Delete/Write`、`_persist_generation`、`CreateColumnFamily` / `DropColumnFamily` を関数ごとに数えた。全部で約 45 か所）:

| 分類 | 関数（`:行`） | whole-lock |
|---|---|---|
| ユーザーの書き込み | `set` `:2345`、`remove` `:2561`、`truncate` `:2759-2822`、`apply_forwarded_change` `:7067-7077`（replica）、`apply_wal_batches` `:7640-7677`（replica）、`apply_batch` `:6829` / `_apply_batch_with_lsn_locked` `:7743-7765`（snapshot push の tail）、`_collect_tombstones_locked` `:7252` | rd / wr |
| lazy expiry（**読みが書く**） | `get` → `remove` `:2481-2497` | rd |
| history 系の遷移 | `history_open` `handover.cc:326`、`history_seal` `:588`、`history_arm_g` `:646`、`history_discard_g` `:698-701`、`history_promote_prepare` `:3662`、`history_replica_prepare` `:3717`、`history_commit` `:3806-3863`、`history_arm` `:4006`、`history_discard` `:4259-4262`、`standby_continue_chain` `:4146-4153`、`continuation_observe_source_epoch` `:3968` | wr |
| 世代・identity（**whole-lock を取らない**） | `_persist_generation` `:722`（呼び出し多数）、`set_master_id` `:592`、`advance_source_epoch` `:1796-1805`、`advance_incarnation` `:1830`、`new_copy_identity` `:996`、`bump_copy_generation` `:1036`、`set_rebuilt_from` `:1736-1751`、`suspend_rebuilt_from` `:1682-1684`、`clear_suspended_rebuilt_from` `:1707`、`_clear_rebuilt_from_locked` `:959`、`_finalize_bulk_receipt` `:660-664` | なし |
| open / close | `_load_or_generate_master_id` `:395,407`、`_recover_restore_reservation` `:558`、`_load_or_init_generations` `:785,802`、`_write_count_record` `:1224,1241` | なし |
| copy の入れ替え | `_swap_in_verified` `:4941-5016`、`switch_to_staging` `:1191`、`adopt_history`（staging のみ）`:1496-1518`、`hard_reset`・`quarantine_reset`（DB の削除） | wr |
| restore / partition binding | `reserve_restore` `:470`、`release_restore` `:487`、`_note_user_write` `:435`、`check_partition_binding` `:5253-5264`、`set_repl_last_lsn` `:7834`、`abandon_snapshot_tail` `:5896` | rd / なし |

**要点**: 約 45 か所のうち whole-lock を**排他**で取るのは history 系・copy の入れ替え・`truncate` だけ。世代・identity 系（`advance_source_epoch` など）は whole-lock も取らない。したがって「F1 で whole-lock を排他で取って `latest` を読む」だけでは、`advance_source_epoch` や `set_master_id` の同時実行を止められない。**ゲートは 1 つのフラグ（`_db` への全ての書き込みが通る 1 か所、または rocksdb::StackableDB のラッパ）で見る**必要がある。`StackableDB` は未検証の案。

V2（設計の V2: 書き込みの頻度）に関するコード上の事実だけ: reaper は active な master だけ・1 chunk（既定 10000 key、chunk 間 100 ms、`ini_option.h:242-245`）ごとに role を再確認するので、V1 の map が着いた時点で走っていた 1 chunk の Delete が `fence_report` の L の読み取りの後に入る競合がありうる（`fence_report` が待つのは forward の in-flight だけで、reaper の chunk の完了は待たない）。頻度の測定は V4 の E2E 観測に含める。

### 設計への影響

- §4.1 F1 の「内部の書き込みも保留」と §4.3 の「clean 停止の記録」は、具体的には **`__flare_count_record` の Put / Delete**（`_write_count_record`）と、上表の約 45 か所。fence 後は `_count_record_on_close` を偽にする経路（試験のシームと同じ）で足りる。
- 保留できない書き込みは**見つからなかった**（全部が `_db` への書き込みで、フラグで止められる）。「F1〜F3 の前に済ませる」への切り替えは不要。
- ただしゲートの実装は上の「ロックでは作れない」点を踏まえる。

---

## V3: `wal_tail_only_reserved(L)` と batch の境界

`left_tail::judge_tail`（`src/lib/left_copy_tail.h`）。入力は `storage_rocksdb::get_updates_since(L, updates, 0, 0, NULL, /*applied_through=*/ L)` が返す batch（呼び出し側が WAL を読む。この関数は I/O をしない）。試験が縛る RocksDB の挙動:

- `latest == L`: 何も返らない（L を含む batch は `applied_through` で飛ばされる）→ `tail_empty`、境界。
- L が batch の境界: 最初の batch の sequence が L+1。
- L が batch の途中: その batch が丸ごと返り、sequence ≤ L → `why_not_boundary`（D13）。試験は 3 operation の 1 batch の全ての途中の L で確認。
- `latest < L`: `why_behind`（D12 の `behind_old_last`）。`get_updates_since` も sequence が未来のときは負を返す。
- batch の欠け・重なり・L+1 から始まらない・`latest` で終わらない: `why_gap`（判定不能 = HOLD）。
- Merge / DeleteRange / 件数の合わない batch: `why_unsupported_op`（flare は書かない。判定不能）。
- **別の column family の operation（meta CF の label・tombstone 行）は「予約キーだけ」に数えない**（`tail_has_user_ops`、`other_cf_ops`）。master の tail に replica だけが書く行が出るのは異常。
- 予約キーかどうかは `storage_rocksdb::is_reserved_key`（`:112-121`）を呼び出し側が渡す。名前が似ているだけのキー（`__flare_repl_not_a_reserved_key`）はユーザーキー。

試験: `test_left_copy_tail`（12 件）。**配線していない**（flared は呼ばない）。

---

## V4: 窓の中の旧 master の `latest_sequence_number` は L のままか

### 結果

窓の E2E も operator も、**旧 master の `latest` が L のままかは検証していない**。operator が見るのは fence 時の identity（boot・incarnation・master_id・epoch）と forward の dropped / failed だけ（`Handovers.lean:911-914`、`HandoverWindowProto.revalidate` `:426-433`）。`fence_report` の `fence_latest_seq` は**呼ぶたびに現在の `latest`** を返す（`op_history.cc:341`）ので、L は報告の時点の値にすぎない。後継は `cursor == L` を待つ（`seal`、`storage_rocksdb_handover.cc:493-`）。

旧 master（V1 の map の後は master/down）に書き込みが入りうる経路:

1. reaper の 1 chunk（V1 の末尾）。
2. **get の lazy expiry**: `set_lazy_expiry_delete(new_role == role_master)`（`cluster.cc:3011`）は role が変わるときだけ設定される。master/down への降格は role が master のままなので**フラグは真のまま**で、降格後に読みが来れば期限切れの key を Delete する（`:2481-2497`）。試験 `test_v4_lazy_expiry_read_on_a_master_moves_latest_but_not_on_a_replica`: `latest` が +1 になり、tail は `tail_has_user_ops`。
3. fence_report が待つのは forward の in-flight（`fence_drained`）だけで、これは L の前に収まる。reaper の chunk と lazy expiry の Delete は、forward を待つ仕組みとは別に L の後に入りうる。

その他（tombstone GC は replica の apply の中だけ `op_repl_sync_wal.cc:1022`、`wal_pin_tick` → `history_discard` は pending の記録があるときだけ `:4535-4537`、旧 master は記録を持たない）は書かない。

### E2E での観測方法（計画）

- どこで: `flare_operator/FlareOperator/E2E/Tests/HandoverWindowE2E.lean` の S-measure（負荷下の ordered handover）と S-F 系の seam（`FLARE_TEST_WINDOW_PAUSE_DIR` の `pause-before-v2`、`Handovers.lean:569-580`）。
- 何を: `fence_report` の `STAT fence_latest_seq`（= L）と、**seam で窓を止めている間**の旧 master の `stats` の `rocksdb_latest_sequence_number`（`op_stats.cc:537`）を、V2 の前に 2 回以上読み、L と一致することを assert する。窓の後は今の経路が旧 master を rebuild で入れ替える（新しい copy_id・新しい sequence 空間）ので、**V2 の後は意味が無い**。fenced のまま残る P6 の HOLD-A（段 4 の E2E）では、時間をおいて何度でも読める。
- 負荷: S-measure の書き込み負荷と、期限切れ key を含む読み（lazy expiry を踏む）を同時に流す。reaper の競合は `reap-expired-interval` を短くして窓の直前に sweep が走る条件を作る。

### 設計への影響

小。§4.2 の INV-LG④（local read の拒否）が lazy expiry の書き込みを塞ぐ必要がある（書き込みの関所だけでは `get` の中の `remove` を止められない）。F1 のゲートが storage 層なら両方を止める。

---

## V5: master が作ったコピーを E' の replica として扱えるか

### 結果

**扱える。** replica の既存の「継続 commit」が既にやっていることと同じ前提で成り立つ。

- master の `set` / `remove` は default CF の 1 key だけを書き、meta CF の label 行・tombstone 行を書かない（`set` `:2345`、`remove` `:2561`。label は `e.seq_label` として forward に載るだけ `:2363`）。試験 `test_v5_a_masters_own_writes_leave_no_replication_metadata`: master の 3 operation の tail に `other_cf_ops == 0`、`count_repl_tombstones == 0`。同じ変更を identified change として apply すると 1 変更ごとに label 行が 1 つ付き、delete は tombstone 行を残す。
- replica の apply は master の batch をそのまま書かない。**decode して key ごとに data と meta 行を書き直す**（`wal_decoder` `:7121-7172`、`apply_wal_batches` `:7627-7650`）ので、replica の sequence 空間は source のものと別で、`repl_last_lsn` が source の位置を持つ。旧 master のコピーも install 後に同じ形（cursor = S、以後の変更は E' の WAL から decode して適用）になる。
- 行の無い key の判定は **epoch と cursor だけ**で決まる（`_decide_change` `:6925-6944`）。試験 `test_v5_an_absent_label_row_decides_by_epoch_and_cursor_only`: cursor 100 のとき label 100 は skip、101 は適用、別 epoch の tag は `identified_refused_history`。
- 旧 master が replica だった時代の meta 行は**他の epoch の行**（absent と同じ扱い、`_collect_tombstones_locked` が label に関係なく落とす `:7194-7255`。設計 6 版 §8-3 の既存の規則）。tombstone の live 数は open のたびに走査で作り直す（`_seed_repl_tombstones_by_scan` `:1928`）。
- 耐久カウンタ（S2）は**このブランチに無い**（別ブランチ `docs/durable-key-count-s2.md`）。ここにあるのは `__flare_count_record`（V1）だけ。S2 が入るときは copy_id と sequence に束縛された記録なので、install（copy_id の世代 +1）で無効になり open が走査で作り直す。

### 設計への影響

なし。install の batch は epoch・master_id・`repl_last_lsn = S`・予約キー類を**1 つの synced batch** に載せる（`standby_continue_chain` `:4146-4153` と同じ形）。

---

## V6: `new_copy_identity` / `bump_copy_generation` の呼び出し元

### 結果（呼び出し元）

`new_copy_identity`（新しい uuid、世代 1）: `open()` の 3 か所（staging `:2093`、`RESTORED` marker `:2108`、キーもファイルも無い `:2123`）、`bump_copy_generation`（id が空のとき `:1042`）、`_swap_in_verified` `:5102`（snapshot swap。seed は restore batch に `kCopyIdKey` を書く `:4993`）、`hard_reset` `:5606`、`quarantine_reset` `:5699`。
`bump_copy_generation`（同じ uuid、世代 +1）: `truncate` `:2767`（`flush_all`）。

### 内容を差し替える経路と回転（試験 `test_v6_content_replacing_paths_rotate_the_copy_id`）

| 経路 | 回転 | 試験 |
|---|---|---|
| `truncate`（flush_all） | 世代 +1（uuid 同じ）、`COPY_ID` ファイルと一致 | ✔ |
| `hard_reset`（in-process Case A、`discard-before-copy` の実体） | 新しい uuid | ✔ |
| `quarantine_reset` | 新しい uuid（移した copy は元の id を保つ） | ✔ |
| `switch_to_staging`（staged rebuild） | staging が open のときに新しい uuid を持つ（`:2093`）。switch は `expected_new_id` と一致を要求 `:1083-1090` | ✔ |
| `RESTORED` marker 付きの open（backup bootstrap・restore hook） | 新しい uuid | ✔ |
| `swap_in_snapshot`（reseed） | 新しい uuid（source の id でもない） | ✔ |
| open 時の `copy_fs::recover` / `_apply_restore_switch` / `_discard_incomplete_restore` / `_finish_interrupted_discard` | open の続きで key・ファイルが揃っていれば**その copy 自身の id**、無ければ「最初の open」で mint | コードのみ |

### 例外（内容が変わるが copy_id は回転しない）— 設計が「同じ copy_id = 同じ内容系列」と読んではいけない経路

試験 `test_v6_paths_that_change_content_without_rotating_the_copy_id`:

1. **WAL / forward の apply**（`apply_wal_batches`・`apply_forwarded_change`・`apply_batch`）: 同じ系列の続き。cursor・epoch・master_id で守られる。
2. **merging full dump**（`handler_reconstruction.cc:482-556`: `copy.partial` を書き、`op_dump` が key ごとに `set(behavior_dump)`、最後に `set_master_id`）: copy_id は**そのまま**で内容が変わる。守りは `copy.partial`（`promotion_forbidden`、D1）と、`master_id` が peer のものに変わること。D8 の `left_master_id ≠ own master_id` がこの copy を止める。

### ギャップ G1

`_emergency_reopen_empty`（`:5545-5573`）は DB ディレクトリを消して空で開き直すが、**identity を作らない**。`hard_reset`（`:5596`）と `quarantine_reset`（`:5690`）は直後に `new_copy_identity` を呼ぶが、`_swap_in_verified` の emergency 分岐（`:4879-4883`）は `break` するだけで、**メモリ上の copy_id は消えた copy の id のまま**、次の open が「キーもファイルも無い」と見て mint する（`:2123`）まで続く。reopen 失敗という稀な経路で、D12（`latest ≠ L`）が空のコピーを止めるので安全には効かないが、段 1 で `_emergency_reopen_empty` の中で mint して閉じる。

### 試験（失敗する条件）

`test_v6_copy_id_rotation_call_sites_are_the_audited_ones`: `storage_rocksdb.cc` を読み、`new_copy_identity(` / `bump_copy_generation(` の呼び出しが上の関数別の件数（open 3、bump 1、`_swap_in_verified` 1、`hard_reset` 1、`quarantine_reset` 1、`truncate` の bump 1）と一致すること、`remove_tree(this->_data_path)` を呼ぶ関数が `{_emergency_reopen_empty, hard_reset, _swap_in_verified, _discard_incomplete_restore, _finish_interrupted_discard}` であること、`_emergency_reopen_empty` が mint しないこと（G1 を閉じたら表を更新する）を縛る。**新しい経路が増えると失敗し、copy_id を回転すべきかの判断を強制する。** `BASE_DIR`（`run-tests.sh` が設定）から `src/lib` を探せないときは omit。

### 設計への影響

小。§3.3 に「WAL apply と merging dump は copy_id を変えない」を明記する。G1 は段 1 の修正項目。

---

## V7: `wal_pin` の owner 拡張の影響範囲

### 現状（コード）

- marker は `data_dir/WAL_PIN`（`wal_pin.h`）: `v1 <hid> <seq> <deadline_ms> [<requested_deadline_ms>]`、**1 つ・owner は hid 1 つ**。別 hid の `set` は `refused:another_pin`（`wal_pin_set` `:4378-4432`）。
- 取る場所: successor の `history_commit`（`role == "successor"`、commit の batch の**前**に `wal_pin_set`、commit が失敗したら release `:3746-3787`, `:3909`）。設計の「seal の中で取る」とは違い、**今は commit の中**。
- release: operator が `wal_pin release <hid>`（`Handovers.lean:336-353`、全ての継続 replica が S を越えた後）、deadline（`wal_pin_tick` `:4485-`）、free space floor（`:4500-4512`）。flared は**follower の進捗を見て release しない**。
- pin 中は WAL の TTL 10 年・サイズ上限なし・recycle なし（`kKeepAllTtlSeconds`）で `DisableFileDeletions`。**marker の `seq` は保持の下限として使われていない**（pin の間は archive の全ファイルが残る）。保持量は w × T_pin に加えて pin 時点で archive にあるもの。
- open の前に読む（`_wal_pin_before_open` `:4287-4324`）。壊れた marker は `invalid` = 全 WAL を保持して開く（fail closed）。期限切れは削除して通常 open。

### 影響を受ける箇所（owner の集合に拡張すると）

| 箇所 | 今 | 拡張での影響 |
|---|---|---|
| `wal_pin::serialize / parse / decide`（`wal_pin.h`） | 1 pin | marker に owners。**旧形式は 1 owner として読む**（設計のとおり）。逆（旧 flared が新形式を読む）は `invalid` = fail closed で keep-all（安全だが、承認つきの `release_invalid` が要る）。ロールバック時の手順に書く |
| `wal_pin_set` | 同 hid は `already` / `different_pin`、別 hid は `another_pin` | owner ごとに同じ規則。別 owner は追加 |
| `history_commit` の確認（`:3772-3786`） | `w.state == "active" && w.hid == p.hid && w.seq == p.seq` | **単一の `get_wal_pin_status()` では owner を特定できない**。owner を引いて確認する形に変える |
| `wal_pin_release` / `_wal_pin_release_locked` | marker 全体を消し、deletions を戻す | owner を外し、残りが無いときだけ marker を消す |
| `wal_pin_tick` | 全体の deadline と floor | owner ごとの期限。floor は全 owner を解放（設計の「旧 master の owner を先に外す」は新しい優先順位） |
| `release_invalid` | invalid な marker | 変わらない |
| `op_stats` の `wal_pin_*`（`:477-487`）と E2E（`HistoryContinuation.lean:178-190` の `wal_pin_released +1`） | 1 pin | owner 数・owner 別の stat。`wal_pin_released` の意味（release 1 回 = 1 pin）を決める |
| 既存の単体 | `test_wal_pin_*` 9 件ほか（`test_storage_rocksdb.cc:636-1000`） | 旧形式の marker の読みで全て通ること |

### 見つかった問題（設計への影響: 大）

**`_wal_pin_max_ms` は 120000（120 秒）の定数**（`storage_rocksdb.h:281`）で、`set_wal_pin_max_ms`（`:846`）を呼ぶ箇所は src にも test にも**無い**（ini・flared からの設定の経路が無い）。`wal_pin_set` は deadline を `now + 120 s` で切り（`:4404`）、`wal_pin::decide` は**上限の 2 倍（240 秒）より先の deadline を信じない**（`wal_pin.h:57-63`）。今の replica の継続は秒単位で追いつくので足りているが、設計 §7.2 / §12 の旧 master の pin（lease 30 分、`left_rejoin_max_ms` 6 時間、「`wal_pin_max_ms` 以内」）は**今の定数と両立しない**。段 1 の前に、(a) 定数を上げる（全ての pin に効く）、(b) owner ごとの上限を marker に持たせる（旧 master の owner だけ長い）のどちらかを設計で決める。「フラグなし」の方針と、レビュー済み定数（§13.3）の扱いも要る。

### その他

- 旧 master の進捗（`repl_sync_wal` の cursor）から owner の `seq` を進める案（§7.2「進捗の追従」）は、**要求側の identity が wire に無い**（V14）ので、owner を特定できない。申告された cursor で release しない（偽の申告で pin を縮められる。可用性だけの影響）。release は今と同じく operator の `wal_pin release` か deadline に限る。
- `history_commit` の pin の取得が commit の**前**で、commit 失敗時に release する形は、owner を足しても同じ（commit の batch の後に別 owner を足すと、その間に落ちたとき保護が無い）。`left:<copy_id>` owner は同じ `wal_pin_set` の呼び出しで、successor の owner と**同じ marker の書き込み 1 回**で取る。

---

## V10: master の役割を受ける経路と、user key を書く経路

### 表 V10-1: master の役割 / 権限を受ける経路（flared）

flared の text parser が受ける `node` 命令は **`node sync` だけ**（`op_parser_text_node.cc:108-116`。`node role|state|add|remove` は flarei 側）。binary parser に node 命令は無い。map が flared に入る経路は 3 つ:

| # | 経路 | 場所 | 検査（今） |
|---|---|---|---|
| M1 | `node sync <v> [<g> <hid>]` → `reconstruct_node` | `op_node_sync.cc:156-168` | **tag（`_fence_gen != 0`）があるときだけ** `handover_map_gate`（`cluster.cc:2853-2866` → `history_map_gate` `handover.cc:724-762`: 自分が master/active になる map は sealed record か committed な hid を要求）。tag なしの map は検査なし |
| M2 | 起動時の登録応答 → `reconstruct_node(v)`（version 0 の map は無条件に受理） | `cluster.cc:398`, `:1612-1623`, `:1636-1655` | **M1 の gate を通らない**。自分の role が proxy 以外なら boot shift を予約 |
| M3 | boot shift → `_shift_node_role(proxy → role)` | `cluster.cc:1745-1746`, `:1870-1914` | `_shift_node_role` の中（M4） |
| M4 | `_shift_node_role`（role か partition が変わるとき**だけ**呼ばれる `:1697-1701`） | `cluster.cc:3001-` | `promotion_forbidden`（copy の健全性）と partition binding のみ。通れば `history_on_promotion` / `advance_source_epoch("promotion")` |
| M5 | **state だけが変わる map**（master/down → master/active = **V1'**） | `_reconstruct_node` `:1727` → `_shift_node_state` `:2965` | `_shift_node_state` は**何もしない**（`// nothing to do?`）。role が同じなので M4 も呼ばれない。残る検査は M1 の tag の gate だけ |

`history_on_map`（`cluster.cc:1806`）は replica の commit / discard で、master の権限には関与しない。

### 表 V10-2: user key を書く（または DB 内容を変える）経路

| # | 経路 | 入口 | `pre_proxy_write` を通るか | 今の拒否 |
|---|---|---|---|---|
| W1 | set / add / replace / cas / append / prepend / touch | `op_set.cc:119` | 通る | role（master でなければ転送）、`_promotion_refused`（`cluster.cc:2354`） |
| W2 | delete | `op_delete.cc:97` | 通る | 同上 |
| W3 | incr / decr | `op_incr.cc:156` | 通る | 同上 |
| W4 | **flush_all** | `op_flush_all.cc:114-147`（→ `truncate`） | **通らない** | **replica のときだけ拒否**。master/down・proxy は通る。`flush_all_enabled` の設定のみ |
| W5 | **dump（key を書き込む側）** | `op_dump.cc:393`（`set(behavior_dump)`）、reconstruction の merging dump | **通らない** | なし（`handler_reconstruction` が `copy.partial` を立てる） |
| W6 | **orphan_purge** | `op_orphan_purge.cc:122`（`remove`） | **通らない** | partition が無いときだけ拒否 |
| W7 | **reaper** | `handler_reaper.cc:109` → `reap_expired` `:6099` | 通らない | `_is_reap_target()`（active な master）。chunk ごとに再確認 |
| W8 | **get の lazy expiry** | `storage_rocksdb.cc:2481-2497` | 通らない（読み） | `_lazy_expiry_delete`（master の role で立つ。降格で下りない） |
| W9 | WAL follower の apply / forward の apply（replica） | `apply_wal_batches` `:7483`、`apply_forwarded_change` `:7007`（`op_set.cc:153` は `pre_proxy_write` の `local_proxy_request` の replica 分岐 `cluster.cc:2374-2385` を通る） | 一部 | `_follow_paused`・epoch・incarnation・cursor |
| W10 | snapshot の受け取り（pull `op_repl_snapshot.cc:657`、push `op_repl_snapshot_push.cc:438`, `:530`）、staged switch（`handler_reconstruction.cc:1492`）、`hard_reset` / `quarantine_reset` / `discard_copy` | 各 op | 通らない | `reserve_restore`、rebuild の状態 |
| W11 | restore / backup 系（`op_backup.cc:84`、`op_copy_discard.cc:60`、`op_wal_pin.cc`、`op_history.cc`） | 各 op | 通らない | op ごと |

### `left_guard_check` に挙げる箇所（V10 の成果）

設計 §4.2 の 4 か所のうち:

- **open**: `storage_rocksdb::open()`（`:1950`）。`_open_db` の後・`_load_or_init_generations` の前。
- **role**: `cluster::_shift_node_role` の master 分岐（M4）。**これだけでは V1' を止められない（M5）**。
- **map**: **`cluster::_reconstruct_node` の入口**（`:1612`、M1・M2 の両方が通る 1 点）。`op_node_sync` の tag の有無に依らない（R-NR2(b) は tagged な V1' 型の map も無条件に拒否）。`history_map_gate` の `is_master_in_map = role_master && active` と同じ判定を、tag なしの map にも適用する。
- **書き込みの関所**: **`pre_proxy_write` では足りない**（W4〜W11 が通らない）。**storage 層**（V1 の「1 つのフラグ」）に置き、W1〜W11 を**明示的に列挙した試験**で縛る。特に W4（flush_all）は今 master/down・proxy で通るので、設計の「user write・local read（④）」に `truncate` を含めること。

### 設計への影響

中。上の 4 か所の置き場所（特に map = `_reconstruct_node`、書き込み = storage 層）と、W4・W5・W6・W8 の明示。V10 は「保護は V10 の結果に依存しない」とされているが、**関所を `pre_proxy_write` に置く実装は誤り**になる。

---

## V12: `history_commit` の実際の書き込みと §3.1.2 の許可表

### 結果（successor の commit、`storage_rocksdb.cc:3730-3912`）

1 つの synced batch（`:3863`）が書くもの: `kReplSourceEpochKey = to_epoch`、`kReplSourceEpochReasonKey = continued`、`kReplMasterIdKey = p.master_id`、（replica のみ `kReplContinuedKey`・`kReplLastLsnKey = S`・`kReplRebuiltFromKey`）、successor は `cursor > S` のときだけ `kReplLastLsnKey = S`、`kReplRebuiltFromKey` / `Suspended` / `kReplContinuedKey` の delete、継続の記録 `kReplContinuationKey`、`kReplPendingHistoryKey` の delete、`kReplHandoverDoneKey`。**`kReplIncarnationKey` も `kCopyIdKey` も書かない**。

§3.1.2 の許可表との突き合わせ（試験 `test_v12_commit_keeps_incarnation_copy_id_and_master_id_in_the_normal_case`、`…_master_id_is_new_only_when_the_cursor_is_above_the_own_sequence`）:

| 項目 | 設計の許可表 | 実際（コード・試験） | 判定 |
|---|---|---|---|
| `E' ≠ E` | 必須 | open で `_mint_generation(epoch)`（`:3633`）、commit が書く | ✔ |
| `incarnation'` | **`> succ_incarnation`（厳密に大）** | **`== succ_incarnation`**。open で `p.incarnation = get_incarnation()`（`handover.cc:316`、`:3648`）、seal・commit で「変わっていたら `refused:incarnation`」（`handover.cc:535`、`:3802`）。記録の `incarnation` は現在の incarnation（`:3848`） | **✘ 全ての窓を拒否する** |
| `master_id'` | **`master_id' ≠ left_master_id`**、seal の引数と一致 | seal は `get_master_id() == left_master_id` を要求（`handover.cc:531`）し、`p.master_id = get_master_id()`（`:572`）。**新しい uuid になるのは `cursor > 自分の sequence` のときだけ**（`:566-570`、`:3640-3643`）。通常は **`master_id' == left_master_id`** | **✘ 通常の窓を拒否する** |
| `copy_id` の uuid | 同じ | 同じ（commit は copy_id に触れない。試験: copy_id・`COPY_ID` ファイル不変） | ✔ |
| `copy_id` の世代 | `succ_gen ≤ gen' ≤ succ_gen + 1` | **`gen' == succ_gen`**（変化 0）。幅 +1 は使われない | ✔（狭く縛れる） |
| `map_version_c` | `≥ H0 の map_version` | `p.armed_version`（commit が適用される V2 の map の version、`:3852`） | ✔ |
| `leader_epoch` | 変化なし | `p.leader_epoch`（prepare の引数）をそのまま | ✔ |
| `committed_at_ms` | あり | **記録 v1 に無い**（`continuation_record` `storage_rocksdb.h:670-684`。`now_ms` は commit が grace の deadline に使うだけ `:3796`） | v2 で追加（設計どおり） |
| 記録の形 | v2 | 現在の v1 は **14 語**（`serialize_continuation` `:3484-3494`）。`gen`・`partition`・`copy_id`・`left_copy_id`・時刻・`d01` は無い（試験が語数を縛る） | v2 は新しい版 |

### 設計への影響（大）

§3.1.2 の許可表の次の 2 行は、今の commit では**常にまたは通常は偽**になるので、そのまま実装すると継続が一度も成立しない:

1. `incarnation' > succ_incarnation` → **`incarnation' == succ_incarnation`**（commit は incarnation を変えない。後継が窓の間に入れ替わったことは、等しい値の検査と pod UID・copy_id の uuid で見る）。
2. `master_id' ≠ left_master_id` → 削除（または「`cursor > seq` の分岐でない限り等しい」）。D8 の「`left_master_id ≠ 自分の master_id` → HOLD」は、旧 master も replica として後継の master_id を持っていた系列なので**等しいことが正常**。旧コピーの同一性は copy_id（と L・hid・gen・d01）で取り、master_id は補助にする。

設計の「合わなければ許可表を広げずに設計を直す」の指示どおり、許可表の広げ方でなく**行の意味を直す**必要がある。

---

## V13: 状態記録・予約キー・DB を消す経路

### (1) 状態記録の書き方

`__flare_repl_copy_state` は**まだ無い**。role は DB にも data_dir にも**保存されていない**（map から毎回得る。`FENCE_GEN` ファイルが leader の世代だけを持つ `:1910`）。したがって「role を DB の外にも持つ経路」は無い。既存の同種の遷移（1 つの synced batch に載せる形の前例）: `history_commit` `:3863`、`history_discard` `:4260`、`swap_in` の restore batch `:5016`、`standby_continue_chain` `:4153`、`switch_to_staging` の batch `:1191`。**逆の前例（2 つの synced Put に分かれる）**: `advance_source_epoch`（epoch `:1796` → reason `:1805`。reason は失敗すると「不明」を許す設計）、`new_copy_identity`（キー `:996` → `COPY_ID` ファイル）。新しい記録は前者の形で書く。

- `is_reserved_key` への追加: `:112-121` の 1 か所（`copy_state`・`left_pending`・`left_rejoin`）。`truncate`（`:2800`）、curr_items の count、`_count_live_keys`、tail rewrite（`:5917-5926`）、WAL decoder（`:7142`）が全部これを見る。
- **stream**: 予約キーの Put は WAL に載るが、replica の `wal_decoder` は予約キーを**番号は数えて内容は捨てる**（`:7139-7152`）ので replica の DB に移らない。
- **snapshot / staging: 移る**（下の (2)）。

### (2) 予約キー・DB を消せる経路（全列挙）

| 経路 | 予約キー | DB | 記録の扱い |
|---|---|---|---|
| `truncate`（flush_all） | 残す（`is_reserved_key` を skip）。ただし `kReplLastLsnKey` を明示的に delete `:2822` | ユーザーキーを 1 つずつ `Delete`（**DeleteRange は使わない**） | 保護される。copy_id の世代 +1 と epoch の進行あり |
| `hard_reset` / `quarantine_reset` / `_emergency_reopen_empty` | 全て消える | `remove_tree(data_path)`（または移動） | 新しい copy_id（G1 を除く）。記録は消えるので「記録なし」の扱い（G4）が要る |
| `_swap_in_verified`（snapshot swap） | **source のものが移る**。restore batch が書き換える・消すのは `last_lsn`・`source_epoch`・`reason`・`incarnation`・`restore_done`・`rebuilt_from`・`partition_binding`・`restored_unverified`（`:4979-5016`）。**`__flare_repl_continuation` / `pending_history` / `continued` / `handover_done` / `__flare_standby_continuation` / `bulk_chain`（seed 以外）/ `count_record` は消さない** | `remove_tree` + `rename(staging)` `:4867-4870` | **新しい `copy_state` は明示的に消す・書き直す必要がある** |
| `switch_to_staging`（staged rebuild） | staging の DB のキーがそのまま live になる。switch が消すのは `restored_unverified`・`partition_binding` だけ `:1189-1191` | `copy_fs::switch_dirs`（rename） | **同上** |
| `_discard_incomplete_restore` / `_finish_interrupted_discard` | 全て消える | `remove_tree` | open の続きで mint |
| `adopt_history`（staging のみ） | `:1515-1522` で書き換え・delete | meta CF を drop して作り直す `:1496-1505` | live に影響しない |
| `_swap_in_verified` の meta CF | — | `DropColumnFamily` + 再作成 `:4941-4955` | meta CF は予約キーを持たない |
| `flush_all` 以外の DeleteRange | **使っていない**。replicated batch は `NotSupported`（`:6625`、`:6696`、tail rewrite `:5939`、decoder の `unsupported` `:7168-7173`） | — | — |
| CF の drop | meta CF だけ（上の 2 か所）。default CF は drop しない | — | — |
| compaction filter / TTL DB / ingest / `DestroyDB` | **使っていない**（grep で無し） | — | compaction は予約キーを消さない |
| flush_all の epoch / receipt（`__flare_bulk_*`） | 書く | — | 既存 |

**見つかった問題（設計への影響: 中）**: swap と staged switch は source / staging の予約キーを**そのまま移す**ので、`__flare_repl_copy_state`（`kind = serving` や `left_*`）と `__flare_repl_left_pending` / `__flare_repl_left_rejoin` は、明示的に消す（または新しいコピー用に書き直す）処理を **restore batch（`:4979-5016`）と switch の batch（`:1189`）に足さないと**、replica が別のコピーの状態記録を持ち込む。既存の継続関連キー（`continuation` 等）が同じ形で移っている現状は、段 1 で一緒に棚卸しする（本変更では直さない）。

### (3) `paranoid_checks` / `verify_checksums`

`_read_options.verify_checksums = true`（`:321`）。`paranoid_checks` は設定していない = RocksDB の既定 **true**（nixpkgs の rocksdb 8.3.2 `options.h:489`。本番イメージは `librocksdb8.9`、`Dockerfile.flare-node-rocksdb`）。読み取りの破損は `Status::Corruption`、書き込みの Corruption は `_note_write_status`（`:5469`）が `_corrupted` を立てる。**`wal_recovery_mode` も既定の `kPointInTimeRecovery`**（`options.h:1152`）で、**WAL の途中の破損は黙って後ろを切り捨てて open する**。これは `latest < L`（D12）として現れるので HOLD で受ける（電源断の末尾欠落と同じ）。予約キー 1 つの破損が checksum でどう見えるか（G4）は、状態記録を実装した後の試験（`__flare_repl_copy_state` の digest）で縛る。

### (4) O1 の RocksDB recovery・自動 flush / compaction が sequence を進めない

**確認した（試験 `test_v13_flush_compaction_checkpoint_and_wal_sync_do_not_move_latest`）**: `flush_for_test`・`compact_for_test`（blob 値を含む）・`sync_wal_now`・`disable/enable_file_deletions`・`verify_integrity`・`create_snapshot_checkpoint`（返る `seq` は `latest`）・`count`・`get`・stats のどれも `latest` を動かさない。クリーン停止の記録なしで閉じて再 open しても不変（`test_v1_start_…`）。background の flush / compaction は同じ機構。RocksDB 8.3.2 の既定で `persist_stats_to_disk = false`（`options.h:875`、flared は設定していない）なので、統計の書き込みで sequence が進むことは無い。本番の 8.9 でも E2E（段 4）で `latest` の不変を観測する。

O0〜O4 の間に flared が DB へ書く経路は、V1 の表のとおり**条件つきのものだけ**（新しい DB・旧形式・restore の予約・bulk の receipt・identity の mint）。条件が揃った既存の旧 master では無い。

### (5) role / map の適用が書く永続状態

| 契機 | 書くもの | 場所 |
|---|---|---|
| 自分が master になる shift（M4） | `advance_source_epoch("promotion")`（epoch と reason）。ordered handover は `history_commit`。`cursor > seq` なら `regenerate_master_id` + `set_repl_last_lsn(seq)` | `cluster.cc:3098-3136` |
| replica の commit / discard（`history_on_map`） | `history_commit` / `history_discard` の batch | `cluster.cc:1806`、`storage_rocksdb.cc:4179-4235` |
| slave への shift（reconstruction） | `truncate` / staged rebuild / merging dump / WAL follow（`cluster.cc:3149-`、`handler_reconstruction.cc`）。`set_lazy_expiry_delete`（メモリ） | — |
| partition binding の確認（master になる / 移る） | `check_partition_binding` が binding を書く `:5253-5264` | `cluster.cc:3037-3050` |

fenced な旧 master に対しては、M1・M2（map）と M4（role）の入口で拒否すれば、上の書き込みは起きない。

### (6) `seq_before` / `n_ops` が gate の内側で確定するか

**今は成り立たない**（ゲートが無い。V1 の表）。`set` は whole-lock（rd）+ slot lock の中で `Put` し、`e.seq_label = GetLatestSequenceNumber()` をその中で読む（`:2357`）ので、**ユーザーの書き込みについては** whole-lock を排他で取れば `latest` は動かない。**世代・identity 系は whole-lock を取らない**ので、F3 の `latest` の二読一致の前にゲートのフラグで止めておく必要がある（V1）。

### 設計への影響

(2) の swap / switch の batch が中。他は小または無し。**「記録を遷移と同じ batch に置けない遷移が見つかったら出荷しない」に当たる遷移は見つからなかった**（新しい遷移は全て新規コードで、前例の形で書ける）。

---

## V14: peer protocol の認証

**認証は無い**（最終確認）。`src/lib` と `src/flared` を `auth|ssl|tls|password|secret|hmac|SO_PEERCRED|whitelist|allowlist` で grep: ヒットは `flarei` の `@author`、ZooKeeper の認証文字列（coordinator 用）、`logger` の facility だけ。`op_flush_all.h:45` の注記は「memcached has no authentication, so an exposed flared answers …」。`flared` の text parser は `repl_sync_wal`・`repl_continuation`・`repl_snapshot_request`・`repl_snapshot`・`repl_snapshot_push`・`history`・`wal_pin`・`copy_discard`・`flush_all`・`dump`・`orphan_purge`・`backup` をいずれも接続元の検査なしで受ける（`op_parser_text_node.cc:114-190`）。`repl_sync_wal` は**role を見ない**（master/down でも serve する。`op_repl_sync_wal.cc:205-300`）。`flare_operator` / helm に NetworkPolicy の定義は無い（E2E の `WalArchive.lean` とバックアップのスクリプトに語が出るだけ）。

設計の方針（G3 は判定に使わない）は変わらない。

---

## V16: 再起動した旧 master に今の flared が何をするか

設計 §4.2.1b.1 の表を今のコードで確認した（基準 `ba649132`）。**表は成り立つ。** 行番号の差し替え:

| 段階 | 確認 | 場所（今） |
|---|---|---|
| 起動・登録 | index に `node add` できなければ起動しない（`return -1`）。K8s 版は接続不能を**有限の予算で待ってから**終了する（`set_wait_first_index_connect(true)`、予算は `first_index_connect_budget_ms`）。`first_build_approval_pending` の待機中も listen しない | `cluster.cc:318-365`, `:495-`、`flared.cc:385-425` |
| listen | 登録の応答を適用し storage を open した**後** | `flared.cc:523`, `:532`（`run_boot_shift`） |
| 最初の map | version 0 は無条件に受理（`get_node_map_version() > 0 && >` のときだけ古い map を無視）。自分の role が proxy 以外なら boot shift を予約 | `cluster.cc:1612-1623`, `:1636-1655` |
| Master の role | `_shift_node_role`: `promotion_forbidden`（`storage_rocksdb.cc:6039-6061`: discard 済み・switch 未解決・rebuild 中・parked・tail 未完・partial・quarantine・identity 不一致）と partition binding のみ。通れば `history_on_promotion` / `advance_source_epoch("promotion")` | `cluster.cc:3024-3060`, `:3098-3136` |
| 書き込みの関所 | `pre_proxy_write`: map の master が自分で `_promotion_refused` でなければ通す。epoch・term・map の鮮度との照合は無い | `cluster.cc:2354-2362` |
| slave 側の epoch 検査 | `epoch_mismatch` は slave が master の WAL を引くときの検査 | `op_repl_sync_wal.cc:266` |
| **新しく分かったこと** | (a) **state だけの map（master/down → master/active）は role の変化でないので `_shift_node_role` も通らず、flared 側の検査は tag 付きのとき `history_map_gate` だけ**（V10 の M5）。(b) **`first_build_approval_pending` 以外でも registration が失敗すると process が終了して再起動ループ**になる（既存の挙動） | `cluster.cc:1697-1701`, `:2965-2975` |

cutter での特性化: 「起動して `latest` が変わらない」「promotion の shift が epoch・reason の 2 Put を書く」は `test_v1_start_…` と V1 の表で確認した。map を入れる試験は `cluster` の mock が要るため**段 4 の E2E（`…-restart-after-failover-*`）に回す**（設計 §13.2 のとおり）。P7 の根拠（古い map・誤った Master 割り当てで今は書き込み可能になる）は表の「最初の map」「Master の role」の行で**コード上確認できた**。実測（ログ・stats）は E2E で取る。

### 設計への影響

なし（表は有効）。V10 の M5 を §4.2.1b.1 の表に 1 行足すとよい。

---

## V17: operator の V1' の送信経路と flared の Master の適用経路

### (1) operator: V1' の送信経路

`runHandovers`（`flare_operator/FlareOperator/Operator/Handovers.lean`）の中で、**V1' を含む map を出す `act := .send` は次の 1 か所に集まる**:

- guard: `if act == .send && Handover.rollbackDue e1 then … Handover.rollbackGuard …`（`:2141-2194`。コメント `:2125-2135`「EVERY path that can send the rollback map V1' passes here」）。`rollbackDue`（`StateMachine/Handover.lean:814`）= `v1.isSome && vBack.isNone && !noRollback && (rollingBack || aborted)`。
- 送信: `Handover.apply cur e1`（`:2250-2262`）。window の entry は `Server.tagMap v e1.gen`（`:2259`）。V1' と判定するのは `:2263-2266`。
- V1' に至る入口（全て `e1.phase := .rollingBack` / `.aborted` にして `act := .send`）: 窓の中の失敗（`windowSeq` → `.rollBack` `:1829-1830`、`WindowProto.toRollBack` `HandoverWindowProto.lean:688`）、promotion gate の拒否（`:1919-1921`）、takeover の `recover`（`:1789`, `:1960`）、legacy の prepare 失敗・replica 未 commit（`Handover.lean:508`, `:533`）。discard の確認（`:2199-2217`）はその前の別の guard。

**確認できたこと**: V1' はこの 1 点に集まり、P6 の「印のある窓で fence 点の後なら V1' を送らず `abortedAfterFence`」の guard は `:2141` の guard に足せる。
**注意（設計への影響: 小）**: operator の**通常の map 更新**（failover・scale・reconcile。`Handover.apply` を通らない）も旧 master を Master に戻しうる。これは V1' ではなく設計の R-NR4 / `PromotionEvidence`（`leftCopy.state ∈ {fenced, abortedAfterFence}` を昇格の候補にしない）で扱う範囲。R-NR2 が flared 側の最後の砦。

### (2) flared の Master の適用経路

V10 の表 V10-1（M1〜M5）。`left_guard_check()` の「role」「map」は上の置き場所に置く。`fence_started` / marker `fenced` の間に拒否すべき経路: M1（tag の有無に依らない）・M2・M4・M5。`promote` という命令は flared に無い（`history` の `promote_prepare` は successor の準備で、role を与えない）。管理用の経路: `op_node_role` 等は flared に配線されていない（parser）。

### (3) F1 の `fence_started`・`refused:no_p0`・`left_pending_cancel`

今の `fence_report` は**ロックを取らない読み取り**（`op_history.cc:279-352`、`handover-window-flared.md` §5 の既知の未対応）。F1 の排他ロックの区間・`fence_started`・P0 の記録の要求・`left_pending_cancel` はすべて**新規**。既存の history 操作が使う `_wholelock_wrlock_copy_change`（`:7318`）と `_fence_gen` の検査（`gen_refusal`）に並べられる（lock 順序は `docs/handover-window-flared.md` §1 の表）。

### (4) fenced な旧 master が同じ L を返し続け、後継の source として働き、fresh window が成り立つか

- **同じ L を返す**: `fence_report` は `latest` を呼ぶたびに読む（`op_history.cc:332-341`）ので、書き込みが無ければ同じ L。再送で冪等（V4）。`not_fenced:still_master` は role が master/active のときだけ（`:310`）。**master/down のままなら何度でも `fenced` を返せる**。
- **後継の source として働く**: `repl_sync_wal` は role を見ない（V14）。窓の中で demote された旧 master から後継が tail を吸う設計は既に動いている（`Handovers.lean:445-447`「flared keeps a running follower on its demoted source」、E2E の S-measure）。retiring の扱い（`_retire_s` `op_repl_sync_wal.cc:236-244`）は降格後の適用を除く別の仕組み。
- **fresh window が fenced の旧 master の上で成立する**: flared 側は `fence_report <hid> <g> <part> <V1> <wait>` が `get_node_map_version() >= V1` と「master/active でない」だけを見る（`op_history.cc:302-311`）ので、**旧 master が master/down のままなら新しい hid の fence_report が通る**。operator 側は `windowReHandover`（`Handovers.lean:1060`）が V1 を保ったまま新しい hid・E' で窓を張る実装で、コメントに「V1 stays」とある（`Handover.lean:847-848` の legacy の再 handover と同じ）。**flared 側に成立を妨げるものは見つからなかった**。operator 側の成立は段 3 の単体と E2E（`…-abort-after-fence-*`）で縛る。
- 設計の R-NR3 の (iv-a) は使える見込み。成立しなかった場合の (iv-b) は設計どおり。

### (5) 安全の判定に時計・lease・nonce・世代の期限を使う経路が無いこと

P6 のコードはまだ無いので、**今あるものの棚卸し**: 窓の記録の deadline（`pending_history.deadline_ms`、`refused:deadline`: `storage_rocksdb_handover.cc:523`、`storage_rocksdb.cc:3798`）と wall-clock の `continued_deadline`（`:3796`）は**窓の liveness の上限で、期限を過ぎると拒否の方向にだけ働く**（commit できなくなる）。`FENCE_GEN` は世代（単調な数）で時計ではない。P6 の新しい判定に時計を入れない確認は、段 1・2 の実装後に (a) `grep -n 'now_ms\|clock_gettime\|MONOTONIC' <P6 の新しい関数>` を CI の確認にし、(b) 全時計の停止・跳びの注入は段 4 の E2E（設計の V17-5）で行う。

---

## 実測が必要なもの（計画）

### V8: mon-prod の実際の WAL 量（r）、WAL 適用速度 A、停止時間 T_down

- **何を**: (r) 各 partition の master の書き込み量: ops/s（`rocksdb_latest_sequence_number` の差 / 秒）と WAL の bytes/s。(A) replica の WAL 適用速度: `repl_wal_applied` の差 / 秒（`op_stats.cc:511`）と、catch-up 中の `repl_applied_lsn` / `repl_source_lsn`（`:310-311`）。(T_down) 旧 master の停止（`terminationGracePeriodSeconds`・preStop drain・pod 再作成・起動の走査）の所要時間。
- **どこで**: 本番クラスタ。**read-only**（coder が実クラスタで実測する。Pod の中からはやらない）。
- **どうやって**: 各 pod の `stats` を 10 秒おきに 24 時間以上（ピークの曜日を含む）読む。bytes/s は `rocksdb_wal_*` 系が無いので、WAL ディレクトリのファイルサイズ（`kubectl exec … du` の差、archive を含む）か、WAL の `Data().size()` の合計を `get_updates_since` の読み出しで見積もる。T_down は直近の rolling restart の pod の Event とログ（`flared` の `storage open` と `curr_items seeded …` の時刻）から。結果は `docs/design-old-master-continuation.md` §12.2 の表の置き換えと、§13.3 の上限（`max_pin_bytes`・`A_min`）の根拠にする。

### V9: fence の F1〜F5 の遅延、marker の fsync

- **何を**: `LEFT_FENCE` marker の durable 化（tmp → fsync → rename → ディレクトリ fsync）と、固定領域 + `fdatasync` の 2 案の p50 / p99 / max。窓の予算（`windowBoundMs` = 2000 ms の上限、`sealBudgetMs` 1000 ms、`fenceWaitMs` 300 ms。`HandoverWindowProto.lean:387-389`）に収まるか。
- **どこで**: kind（CI の E2E クラスタ）と、本番と同じ storage class の PVC を持つ検証環境。
- **どうやって**: (1) cutter ではなく、`copy_fs::write_file_durable`（`copy_switch.cc:40-67`。marker と同じ手順）を N = 1000 回呼ぶ小さな計測ツールを段 1 で足し、PVC 上で実行。(2) 窓の E2E の S-measure（`HandoverWindowE2E.lean`）で、marker の書き込みを入れた flared の窓の最大・p99 を、入れる前と比べる。今の窓の最大は同じ E2E が報告している。

### V11: `install_margin` の根拠、`confirm_ttl`、`left_grant_wait_ms`

- **何を**: fsync の停止の上限（ディスクが詰まったときの `fdatasync` の最悪値）、確認 latch の期限、grant 待ちの上限。
- **どこで**: kind の fault injection（ディスクの I/O 遅延: `tc` や `dm-delay`、または `FLARE_TEST_*` の seam）と本番の既存の fsync 系のメトリクス（`repl_apply_lock_hold_us_max` `:517-518` など、whole-lock の最大保持時間）。
- **どうやって**: V9 の計測ツールを I/O 遅延の下で回して最大値を取り、`install_margin` を最大値 + 余裕にする。operator の lease の更新間隔（`runHandovers` の tick）から `left_grant_wait_ms` の下限を決める。値は設計の §13.3 のレビュー済み定数の表に載せる。

### V18: fence 後の abort の可用性の費用（R-NR6）

- **何を**: (1) 窓の abort（rollback の各経路）の頻度。(2) 今の rollback（discard 確認 → V1' → 全 pod、`rollbackPublishMs` ≤ 5 s）と fresh window（discard 確認 → re-open → fence_report → seal → V2）の、partition の書き込み不可の時間の差。(3) fresh window が成立しない（候補が ready でない）割合と failover までの時間。(4) 旧コピーの rebuild の量と時間。
- **どこで**: (1) 本番と kind の既存の Event・台帳（`status.handovers` の `abortedAfterFence` に相当する phase の履歴、`HANDOVER p… rollingBack` のログ）。(2)(3) kind の E2E（`windowFailSeam`（`Handovers.lean:587-`）の `seal`・`promotion` の seam で abort を強制し、書き込みの途切れを既存の 100 ms 窓の測定 `absentSummary` で測る）。(4) §12 の表を V8 の WAL 量と staged rebuild の実測（13〜30 分 / 47 GB）で置き換える。
- **どうやって**: (2) は P6 の guard を入れた operator（段 3）が必要なので**段 4 の E2E の一部**。今のコードで測れるのは「今の rollback の書き込み不可の時間」（基準値）で、S-F6 の seam（`fail-seal`）の E2E に既に近い測定がある。

### 参考: 担当外・後の段

- V2（書き込みの頻度）: V1・V4 の観測に含める。
- V15（全 partition の全コピーが有効な `copy_state` を持つ）: writer 版（段 1）の後。
