# 計画的な切替の旧 master を作り直さず、新しい履歴の続きとして使う設計（P6、設計のみ）

Issue `flare-old-master-discard`（P6）。基準: ブランチ `fix/handover-window-s4-2` HEAD 6fa30a4a（窓プロトコル）。
このブランチの変更は本書だけで、コードは変えない。

前提として読んだ文書とコード:

- `docs/design-handover-window-100ms.md`（改訂 1・2）、`docs/handover-window-flared.md`、`docs/handover-window-operator.md`
- `docs/design-handover-history-continuation.md`（replica の継続: prepare / arm / commit）
- `docs/design-wal-standby-chain.md`（外部 follower の継続: 継続の記録と probe `repl_continuation`）
- コード: `src/lib/op_repl_sync_wal.cc`、`handler_wal_follower.cc`、`handler_reconstruction.cc`、`storage_rocksdb.cc`
  （`history_commit`、`standby_continue_chain`、`continuation_probe`）、`storage_rocksdb_handover.cc`、`chain_continuation.h`、
  `flare_operator/.../StateMachine/{Handover,HistoryContinuation,PromotionEvidence,RedundantCopy}.lean`
- 実測の根拠: 本番の入替の事後分析（47 GB のコピー、staged rebuild 1 台 13〜30 分、ディスク使用量 2 倍、300 GB への外挿）

---

## 0. 結論

1. **旧 master を作り直さずに続けられる。ただし、必要な証拠の大半はすでに後継が持っている。**
   窓プロトコルの後継の継続 commit は、旧 master の最終位置 L、旧 master の master_id と incarnation、
   E→E'、S、`caught_up`（後継の cursor が commit の排他区間の中で L に一致）を 1 つの synced batch で
   `__flare_repl_continuation` に書き、probe `repl_continuation <E>` で読める（外部 standby 用に実装済み）。
   足りないのは、(a) 旧 master のコピーが「L までで、その後ユーザーの書き込みを受けていない」ことを
   **旧 master 側で**確かめる手続き、(b) その結果を 1 つの原子的な書き込みで E' の cursor S に載せ替える手続き、
   (c) 記録に旧コピーの copy id と窓の印を足すこと、の 3 つ。
2. **推奨: flared 主導（自己証明）の再合流。** 旧 master が再起動して Slave/Prepare に座ったとき、再構築の経路
   （`handler_reconstruction`）の先頭で、現在の master に probe を引き、決定表（§4）を満たすときだけ
   1 回の synced batch で epoch・master_id・cursor を載せ替えて、そのまま WAL の増分で追う。
   1 つでも満たさなければ何も書かずに今の経路（`epoch_mismatch` → staged rebuild）へ進む（fail closed）。
   operator は台帳に証拠を残し、結果を観測するだけで、新しい権限は持たない。
3. **ユーザーの書き込みが fence の後に旧 master に入っていないこと**は、旧 master 自身の WAL の
   `(L, latest]` を走査して、予約キーしか無いことで確かめる（§4 C5）。fence の仕組み（V1、`fence_report`）に
   依存しない。だから窓プロトコルの記録だけでなく、legacy の記録でも同じ証明が成り立つが、
   初版は窓の記録だけを対象にする（§6）。
4. **discard-before-copy は継続の代替ではなく、継続が拒否されたときの経路。** ディスクのピークは 1 コピー分に
   なるが、作り直しの時間（300 GB で 1.4〜3.2 時間）は変わらず、その間は旧コピーという最後の手段が無くなる。
   「他に履歴を共有する Active なコピーが 2 つ以上」のときだけ許す（§8）。
5. **規模**: 継続のコストはデータ量によらない（再起動後の WAL の増分だけ）。300 GB では作り直しが
   1.4〜3.2 時間・600 GB の空きになり、10 倍の書き込みで収束しないおそれがある（§9）。継続は前提になる。
6. 実装は 5 段（§10）。段 0 は「前提の実測と確認」だけで、挙動は変えない。段 2 までは既定で無効。

---

## 1. 今、なぜ作り直しになるか

### 1.1 経路

1. 窓プロトコルの V2 では、旧 master は **Proxy・Active・partition なし**になる（`Handover.lean` の `apply`、
   `.promoting | .done | .committingReplicas` の枝: `role := Proxy, partition := -1`）。
   replica の継続（prepare / arm / commit）に旧 master は含まれない。`HistoryContinuation.partition` は
   replica だけを数え、`history_open role=replica` は follower の cursor == L を要求する。
   master には cursor が無い（あっても過去の別履歴の値）。
2. 計画的な入替では、その後に旧 master の pod が消され、同じ PVC で作り直される。flared は Proxy として起動する。
3. operator の割り当てが Slave/Prepare に座らせると、flared の role 差分が `handler_reconstruction` を起動する。
4. `_try_wal_reconstruction`（`handler_reconstruction.cc:1663〜`）が WAL の増分を試みる。
   前提は `repl_last_lsn != 0`、自分の master_id == 相手の master_id、コピーの履歴 epoch（`rebuilt_from` の epoch、
   なければ `source_epoch`）を `repl_sync_wal` に載せること。
5. 後継は E' を名乗る。要求の epoch E と違うので **`epoch_mismatch`** を返す（次節）。増分は失敗し、
   `_staged_rebuild`（同ファイル 1228〜）が staging にコピーを作り、検証して切り替える。旧コピーは切替まで
   残るので、ディスクは 2 倍になる（本番で 47 GB + 49 GB = 約 93 GB）。起動時に 47 GB を走査し、その後捨てた。

### 1.2 `epoch_mismatch` の判定と、それが守るもの

| 場所 | 判定 |
|---|---|
| source 側 `op_repl_sync_wal.cc:262〜267` | `_client_epoch` が空でなく `server_epoch`（`get_source_epoch()`）と違えば、WAL を 1 つも返さず `epoch_mismatch <server_epoch>`。この前に `lsn_ahead` と `master_id_mismatch` の検査がある |
| follower 側 `op_repl_sync_wal.cc:692〜709` | `continuation_source_behind`（継続して離れた履歴を後継がまだ名乗っている）のときだけ retry。それ以外は `client_epoch_mismatch` |
| `handler_wal_follower.cc:90〜110` | `epoch_mismatch`・`master_id_mismatch`・`lsn_purged`・`lsn_ahead` は `attempt_needs_rebuild`。再構築の経路に渡す |
| 適用側 `apply_wal_batches` | session / incarnation が違う batch は `apply_refused_session / _incarnation`（同じく epoch_mismatch に写る） |

守っているもの: **cursor は source の sequence 空間の位置**で、別の RocksDB インスタンスの sequence は互いに無関係。
epoch は「その空間の同一性」を表す印（昇格・再構築・reseed で進む）。違う epoch の cursor で WAL を読むと、
別の batch を適用する、または適用すべき batch を飛ばす。どちらも黙って内容がずれる。だから検査は
「cursor の数値が大きい・小さい」ではなく、空間の同一性で行う。
この検査自体は正しく、本設計はそれを弱めない。**E の空間の位置 L と E' の空間の位置 S の対応を、証拠つきで
明示的に記録し、1 回の原子的な書き込みで載せ替える**ことで、新しい空間の cursor として使えるようにする。

### 1.3 replica にできて旧 master にできない理由

replica は V2 の前に prepare（pending を永続化）されており、V2 で commit が `epoch := E'`、`master_id := M'`、
`repl_last_lsn := S` を 1 batch で書く（`storage_rocksdb.cc:3649〜`の `history_commit`、`role == "replica"` の枝）。
旧 master は、(a) V2 では role が Proxy で arm / commit の対象でなく、(b) cursor を持たず（L は自分の
`latest_sequence_number`）、(c) prepare の時点で「既に fence され、もう書かない」ことを flared が自分で確かめる
手段が無かった。本設計はこの 3 点を、後継の記録と旧 master 自身の WAL の走査で埋める。

---

## 2. 継続の考え方と、成り立つべき命題

窓プロトコルの時系列:

```
旧 master（履歴 E）: ... 書き込み ... ─ V1 ─ fence: L を報告 ─(以後ユーザーの書き込みなし)
後継（replica）  : WAL follow で cursor == L まで追う ─ seal: S = 自分の最新 sequence ─ V2 で commit: 履歴 E'
```

**命題（旧 master のコピーは E' の S 時点の接頭辞）**: 次の 4 つが成り立てば、旧 master のコピーの論理内容は、
後継の S 時点（commit 直後）の論理内容に等しい。その後の E' の変更は、後継の WAL の S+1 以降にすべてある。

- P-a 旧 master の WAL の `(L, latest]` にユーザーキーの操作が無い（予約キーだけ）。
- P-b 旧 master の sequence が L まで連続して存在する（L が batch の境界、`latest >= L`）。
- P-c 後継の cursor は commit の排他区間の中で L に一致していた（`caught_up`）。cursor は連続性検査つきで進むので、
  E の WAL の `≤ L` の全 batch が後継に適用済み。これは後継の記録に永続化されている。
- P-d 後継の WAL に S+1 から続く batch が残っている（`NEXT base == S+1`、欠番も重なりも無い）。

P-a と P-b は旧 master のコピーが他の何でもなく「E の WAL の L までの結果」であること、P-c は後継がそれを
全部持っていること、P-d は S から先を欠けなく取れることを表す。この 4 つが揃うとき、旧 master のコピーを
E' の cursor S に置くのは、**replica の継続 commit が既にやっていることと同じ**（replica は cursor == L だけを根拠に
E' の S に載せ替えている）。旧 master を載せ替える新しいリスクは、P-a・P-b を自分で確かめる必要があること
（replica は follower の連続適用が P-a・P-b に当たる）だけである。

この命題の根拠は旧 master を fence した方法に**依存しない**。L が実際より小さくても（旧 master が L 以降も書いていた）、
P-a が走査で見つける。L が実際より大きければ、P-b（latest >= L かつ batch 境界）と、後継の cursor が source の
latest を超えられない性質（`lsn_ahead`）で外れる。だから fence の失敗は「継続しない」に倒れるだけで、
データの食い違いにはならない。

replica との差が 1 つある。replica の内容は master の WAL の結果として作られるが、旧 master のコピーは
自分でユーザーの書き込みを適用して作られた。内容の一致は WAL のバイト単位の再生で保証される（同じ batch）が、
master だけが書く補助状態（meta CF の label 行、tombstone の件数、耐久カウンタ）は replica と同じ扱いにできるか
確かめる必要がある（§11 の確認 V5）。

---

## 3. 何を記録するか

### 3.1 後継（既存）: `__flare_repl_continuation`

現在の v1 の項目: `hid, from_epoch E, to_epoch E', seq S, left_master_id, left_incarnation, master_id', incarnation,
old_last_lsn L, caught_up, leader_epoch, map_version, completed`（`docs/design-wal-standby-chain.md` §5）。
commit の 1 つの synced batch に書かれ、`repl_continuation <E>` で読める（読み取り専用、WAL も key も返さない。
`NEXT` で S の次の batch の base も返す）。後継の次の epoch 変更まで残り、それ以降は `stale` と答える。

### 3.2 後継（追加、記録 v2）

旧 master が自己証明するために足す項目:

| 追加項目 | 理由 |
|---|---|
| `left_copy_id` | 旧コピーの同一性。incarnation は「コピーが置き換わると進む」複製側の印、copy id は保持・切替側の印で、別の鍵（`kReplIncarnationKey` と `kCopyIdKey`）。両方を縛る |
| `gen`（窓の世代。legacy は 0） | 窓プロトコルで作られた記録だけを初版の対象にする（§6）。operator の leader 世代と同じ値 |
| `committed_at_ms` | 再合流の有効期間の上限（WAL の TTL 以内）を、時計の単調な値でなく wall-clock で縛る。期限切れは `expired` |

operator が `seal` に渡す値（`left_master_id`、`left_incarnation`、L）に `left_copy_id` を足す。旧 master の stats は
`rocksdb_copy_id` を出しているので、窓の前の旧 master の束縛（pod UID, boot id, incarnation, copy id の 4 つ組）から取れる。
v1 の記録を読んだ旧 master は `record_v1` で拒否し、今の経路へ進む（古い後継・legacy の記録は自然に対象外）。
記録の形式は読み手が項目数で判別できるようにし、`standby` 側の parser は v2 を v1 として読めるように
追加項目を末尾に置く（外部 standby に影響しないことを cutter で確かめる）。

### 3.3 operator の台帳（`status.handovers[]` の entry に追加、監査と観測のため）

安全性の根拠は後継の記録と旧 master の自己検査にあり、**台帳は根拠ではない**（台帳が失われても、
再合流が拒否されるだけで安全は変わらない）。台帳に足すのは次。

| 項目 | 内容 |
|---|---|
| `leftCopy.binding` | 旧 master の pod UID、boot id、incarnation、copy id、master_id（窓の前に束縛した値。再合流の判定には pod UID と boot id は使わない: pod の再作成と再起動で必ず変わる） |
| `leftCopy.L`、`E`、`E'`、`S`、`master_id'`、`hid`、`gen` | fence_report の L、seal の応答の S・E'・master_id' |
| `leftCopy.state` | `recorded` → `rejoined`（旧 master の stats が `continued` を報告）／ `refused:<reason>`（今の経路に任せた）／ `expired` |

書き込みは窓の後の既存の status 書き込み（`status write (after V2)`）に同乗させ、**窓の中に新しい API 書き込みは足さない**。
state の更新は、旧 master が Slave に座った後の tick で stats から読んで行う。`refused:*` は Event
`FlareOldMasterRebuilt`（reason 付き）と metric にする。

### 3.4 旧 master 自身（再合流の成功時に書く、予約キー `__flare_repl_left_rejoin`）

`v1 <hid> <E> <E'> <S> <L> <master_id'>`。`is_reserved_key` に加える。後継の記録が後で消えても、再合流が済んだことの
証拠と冪等性（2 回目は `already`）に使う。

---

## 4. 旧 master が再起動で証明すること（決定表）

純関数 `decide_left_copy`（`chain_continuation.h` の `decide_chain` と同じ作り: 入力の構造体、決定、理由。
全入力の組合せを数える試験で「継続するのは全条件が揃う 1 通りだけ」を縛る）。上から順に評価し、最初に当たった行が結果。
結果は `continue`（載せ替える）／`wait`（待つ。上限付き。コピーは変えない）／`rebuild`（今の経路。何も書かない）。

| # | 条件 | 結果 | reason |
|---|---|---|---|
| C0 | 機能が無効、または割り当てが Slave/Prepare でない | rebuild（今の経路） | disabled |
| C1 | コピーが健全でない: `copy_partial`・`rebuild_in_flight`・`rebuild_parked`・`switch_unresolved` が 0 でない、identity 不整合、quarantine、restored_unverified、bulk pending | rebuild | copy_unhealthy |
| C2 | 自分の epoch が現在の master の epoch と同じ（継続の必要なし）| 通常の follow | same_epoch |
| C3 | master の識別（epoch・incarnation・master_id・reason）を最後まで読めていない、または probe の前後で変わった | wait | unobservable |
| C4 | master の epoch の reason が `continued` でない | rebuild | not_continued |
| C5 | probe の記録が無い・読めない・`from_epoch` が自分の epoch でない・`to_epoch` / master_id / incarnation が今の master と違う（stale: 後の切替・再構築） | rebuild | no_record / other_from_epoch / stale |
| C6 | 記録が v1（`left_copy_id` なし、窓の印なし） | rebuild | record_v1 |
| C7 | 記録が `completed` でない、`caught_up` でない、L または S が 0、`to == from` | rebuild | not_completed / not_caught_up / bad_record |
| C8 | `left_master_id` ≠ 自分の master_id、`left_incarnation` ≠ 自分の incarnation、`left_copy_id` ≠ 自分の copy id | rebuild | identity_mismatch |
| C9 | 記録の hid の partition ≠ 割り当ての partition ≠ コピーの partition binding | rebuild | other_partition |
| C10 | 記録の `committed_at_ms` から `left_rejoin_max_ms`（既定 6 h、WAL の TTL 以内）を超えた | rebuild | expired |
| C11 | 自分の `latest_sequence_number` < L | rebuild | behind_old_last（旧 master が末尾を失った。電源断など） |
| C12 | L が自分の WAL の batch の境界でない（L の次の batch の base ≠ L+1）| rebuild | l_not_boundary |
| C13 | 自分の WAL の `(L, latest]` に予約キー以外の操作（put・delete・merge・range delete・column family の操作）がある | rebuild + CRITICAL | write_after_fence |
| C14 | `(L, latest]` を読めない（WAL が無い・壊れている） | rebuild | tail_unreadable |
| C15 | probe の `NEXT` がまだ読めない | wait | next_unknown |
| C16 | `NEXT` の base > S+1（欠番、後継の WAL が S+1 を失った）または ≤ S（重なり） | rebuild | gap / overlap |
| C17 | 排他ロックの中で C2・C8・C11〜C13 をもう一度確かめて 1 つでも変わっている | rebuild | changed_under_lock |
| C18 | 上のすべてを満たす | **continue**（§5） | continued |

C13 は「fence の後に旧 master が書いた」ことの検出（brief の「あり得ないはずだが検出する」）。見つけたら
CRITICAL のログ、Event、metric を出す。書き込みを受けた旧 master の ACK が後継に無いことを意味するので、
再合流の拒否だけでなく調査の対象にする（ACK 済みの書き込みの損失の疑い）。

予約キーの判定は `storage_rocksdb::is_reserved_key` と同じ集合を使う。起動と停止で書かれる補助キー
（clean-stop の記録、耐久カウンタ、incarnation・copy id・epoch の記録）が全部この集合に入っているかは、
段 0 で単体試験にする（確認 V1）。入っていないものがあれば、集合に足す（読み手の decoder が捨てる予約キーと
一致させる）か、C13 の除外に明示する。

`left_rejoin_max_ms` は記録から再合流までの上限。後継の WAL（既定の TTL 24 h・サイズ 10 GiB）が S+1 を
持っていることは C16 が直接確かめるので、時間の上限は二重の安全弁で、運用で短くできる。

---

## 5. 再合流の手順（C18 のとき）

場所: `handler_reconstruction` の `_try_wal_reconstruction` の直前（probe の応答で `peer_*` が分かった後）。
新しい経路 `_try_left_copy_rejoin`。成功すれば、その場で既存の `_try_wal_reconstruction`（WAL の増分）に進む。
どこかで拒否・失敗したら、**何も書かずに**今の経路に落ちる。

1. probe（`repl_continuation <自分の E>`）を引き、§4 の C0〜C16 を評価する（読み取りだけ）。
2. 新しい関数 `storage_rocksdb::left_copy_rejoin(expect, record, result)`（`standby_continue_chain` と同じ形）:
   1. `_wholelock_wrlock_copy_change()`（排他ロック）。
   2. C2・C8・C11〜C13 を**ロックの中でもう一度**確かめる（C17）。WAL の走査はロックの中で行う（範囲は小さい）。
   3. 1 つの `WriteBatch`（sync）で書く: `source_epoch := E'`、`source_epoch_reason := continued`、
      `master_id := M'`、`repl_last_lsn := S`、`rebuilt_from := (M' E' E')`、`__flare_repl_left_rejoin`。
      **ユーザーのデータには一切触らない**。incarnation は変えない（コピーは置き換わっていない）。
   4. 書けたら、同じロックの中でメモリ側の `_source_epoch`・`_master_id` と、`_superseded_epoch := E`、
      follower の世代の更新（`bump_follow_generation`）を行い、E の履歴の古い stream の遅れた group を
      `apply_refused_stale_follower` で落とす（replica の `history_commit` と同じ手当て）。
   5. 書けなければ何も変えず `failed:write`（今の経路へ）。
3. 続いて `_try_wal_reconstruction` が cursor S・master_id M'・epoch E' で増分を引く。ここから先は通常の replica と同じ
   （連続性・epoch・incarnation 検査つきの適用）。`lsn_purged` になれば従来どおり staged rebuild（E' のコピーの
   作り直しになるが、これは今も replica に起きうる経路）。
4. 完了すると Slave/Active になる。operator は stats の `rocksdb_left_rejoin`（`continued` / `refused:<reason>`）と
   reconstruction の結果を読み、台帳の `leftCopy.state` を更新する。

### 5.1 原子性と途中の落ち方

- 載せ替えは 1 回の synced `WriteBatch`。落ちるのは (a) 書く前（E のまま、次の起動で同じ判定をやり直す）、
  (b) 書いた後（E'・cursor S、通常の follower として再開）のどちらかで、中間は無い。
- (a) の後の再試行で C11〜C13 は変わらない。ただし再起動で予約キーが増えているので、走査は C13 の範囲を
  毎回 `(L, latest]` 全体にする（前回の位置を覚えない）。
- 載せ替え前に staged rebuild が始まっていた場合は、再合流を試みない（C1: `rebuild_in_flight` など）。
  逆に載せ替えが済んだコピーは epoch E' なので、staged rebuild の対象にならない。

### 5.2 二重 master にならないこと

再合流は role にも map にも触れない。旧 master は V2 の Proxy から operator の割り当てで Slave に座るだけで、
master になる経路は変わらない（R3 の分類・昇格の gate は、載せ替えた後のコピーを replica の継続 commit 後と
同じ証拠（`rebuilt_from = (M', E', E')`、reason `continued`）で見る）。載せ替えが master を作る・止める効果は無い。

---

## 6. ケース別の扱い

| ケース | 扱い |
|---|---|
| **fence の後に旧 master が書いた**（あってはならない） | C13 が走査で検出。再合流を拒否して今の作り直し、CRITICAL・Event・metric。窓の設計上は V1 の後に書き込みは入らない（`cluster.cc` の master/down placeholder と `fence_report` の in_flight == 0）。reaper は Active な master だけが動かし（`handler_reaper.cc:73,159〜170`）、V1 で Down になった旧 master は止まる。ただし sweep の途中の chunk は「chunk の間に mastership を再確認する」設計なので、1 chunk 分が V1 の後に走る可能性は段 0 で測る（確認 V2） |
| **L の不一致** | 旧 master の latest < L（C11）、L が batch の境界でない（C12）、後継の `caught_up` が偽（C7）はすべて作り直し。旧 master が非同期書き込み（`sync_writes` の既定は false）の末尾を電源断で失った場合は C11 に当たる。プロセスの kill では OS のページキャッシュが残るので latest は変わらない |
| **後継の WAL が S+1 を失った** | C16（probe の `NEXT`）で載せ替え**前**に検出し、作り直し。載せ替え後に起きれば follower の `lsn_purged` で今の経路。後継の WAL は既定で TTL 24 h・10 GiB を保持し、WAL pin は全 replica が S を越えるか期限で解ける。旧 master 用に pin を延ばすかは §11 Q4 |
| **旧 master の停止中に落ちた** | (a) 窓の最中（V1〜V2）の落ち: 既存の takeover の規則（`recover`）。再合流は V2 の後の話。(b) V2 の後の clean 停止中の落ち（clean-stop の記録を書く途中・flush 中）: RocksDB の WAL 回復は接頭辞の一貫性（`kPointInTimeRecovery`）。回復後の latest が L 以上かつ `(L, latest]` が予約キーだけなら継続、足りなければ C11、で作り直し。`kill -9` 後は起動時の走査が長いが、判定は変わらない |
| **再合流の前にもう一度切替が起きた** | 後継（現 master）の記録は E'→E'' に上書きされ、probe が `other_from_epoch` を返す（C5）。作り直し（今の動作）。複数 hop の記録を持って 1 hop ずつ辿る拡張は、E' の WAL を持つ source が master でないので設計が膨らむ。初版は対象外（§11 Q6） |
| **後継が commit 後に落ちた・再起動した** | 記録は DB の永続キーなので残る（probe は `Get` で読む）。epoch が変わらない限り有効。failover で別の master が立てば C5 で作り直し |
| **後継が commit する前に旧 master が座った** | master の epoch が E のまま（C2 同じ epoch で通常 follow）、または master_id が合わず待ち（既存の `same_epoch_other_copy` と同じ扱い。上限を超えれば従来の経路） |
| **legacy（窓なし）の切替** | 後継の記録は v1（`gen` なし）→ C6 で作り直し（**今と同じ**）。安全性は §2 の命題が旧 master 自身の検査に基づくので、legacy にも広げられる（`gen == 0` を許す設定を足すだけ）が、legacy の L の取り方（stats の 2 回読み）の追加の試験が要る。初版は広げない（§11 Q2） |
| **tmpfs**（pod を消すとコピーが無い） | 再起動した pod は空のコピー。C1 以前に `items == 0`・epoch なし → 再合流の対象外で、**挙動は今と同じ**。コンテナの再起動だけ（同じ pod の emptyDir は残る）なら再合流できる |
| **同じ PVC で pod を作り直す（rolling）** | 主な対象。pod UID・boot id・IP は変わるが、copy id と incarnation は DB の中に残る。判定は C8（copy の同一性）と C13（WAL の接尾）で、pod の同一性には依存しない |
| **PVC が作り直された・別のコピー** | 空、または copy id / incarnation が違う → C8 で作り直し |
| **座る partition が変わった**（再配置） | C9 で作り直し |
| **rollback（V1'）で旧 master が master に戻る** | 後継は `discard` の後は commit できないので記録が作られない。旧 master は epoch E のまま master を続け、再合流は起きない |
| **旧 master が rejoin 中に再起動** | 載せ替え前なら同じ判定をやり直す。載せ替え後なら通常の follower |
| **staged rebuild が既に始まっている** | C1 で再合流しない。始まっていなければ再合流が先。再合流が拒否されたあとは今の staged rebuild（旧コピーは retained として残る） |

---

## 7. 安全性の論証（要約）

- **Q1 内容の一致**: §2 の命題。P-a は旧 master の WAL の走査（C13）、P-b は C11・C12、P-c は後継の記録の
  `caught_up`（commit の排他区間の中で後継が決める）、P-d は C16。
- **Q2 ACK の損失 0**: L 以下の ACK は後継にあり（P-c、窓プロトコルの R4 gate）、旧 master にもある。S より後の変更は
  E' にしかなく、旧 master は WAL の S+1 から取る。旧 master に L より後の独自の書き込みがあれば C13 が止める。
  再合流の失敗の行き先は今の作り直しで、旧コピーは最後の手段として残る（staged rebuild は旧コピーを retain する）。
- **Q3 履歴は 1 本**: 載せ替えの後、旧 master は E' の follower。E の古い stream の group は stale として落ちる。
  `(M', E', E')` の `rebuilt_from` で R3 は E' の source との一致を確かめる。
- **Q4 原子性**: 1 回の synced batch、ロックの中の再確認、書いた後のメモリの更新を同じ排他区間で行う。
- **Q5 fail closed**: 決定表のどの行も「何も書かない」か「何かを書く前に止める」。`wait` はコピーに触れない。
  読み取りだけの probe は副作用が無い。
- **Q6 新しい権限が無い**: 再合流は master を作らず、map も変えない。operator の昇格・割り当ての規則は不変。

**この設計が守らないもの**: 旧 master の「replica だけが持つ補助状態」とのずれ（§2 末尾、確認 V5）、
再合流の後に起きる通常の replica の障害（lsn_purged など）、複数 hop。

---

## 8. 代替: discard-before-copy

作り直しは残すが、旧コピーを先に捨ててからコピーを受ける（ディスクのピークが 1 コピー分）。
既存の仕組み: `FlareCopyDiscardApproval` の operation `discard-before-copy`（master でも Active な slave でもない
ノードの live コピー、identity 一致、1 回限り）と、`RedundantCopy.decide`（`rebuild_resume discard <uid> <copy id> <version>`、
operator が grant を自動で出す。parked の staged rebuild の旧コピーが対象）。

必要な条件（grant してよいのは全部のとき）:

1. partition に Active な master があり、**履歴（master_id・epoch）を共有する Active な slave が他の pod に 2 つ以上**ある。
   1 つだと、作り直しの間（300 GB で 1.4〜3.2 時間）に master が失われたとき、旧コピーも無く、残る 1 つが
   単一障害点になる（今は旧コピー（古いが残っている最後の手段）がある）。
2. 他のコピーの `proxy_write_dropped` / `proxy_write_failed` が 0、identity 整合、quarantine なし（`RedundantCopy.Other`）。
3. 旧コピーが Active な slave でも promotion の候補でもない。
4. 再合流が拒否された（`refused:*`）後であること。**継続できるなら捨てない**。
5. 空き容量が 2 コピー分に満たないときに限って自動にする設定（既定は従来どおり retained を残す。容量が足りるなら
   旧コピーを残す方が安全）。

効果: ディスクのピークは 1 コピー + staging の増分（旧コピー分が要らない）。時間は変わらない。
起動時の全 key 走査（47 GB で約 10 分、300 GB で約 60 分）は、捨てると決まっているコピーには不要だが、flared は
open する前に捨てるかどうかを知らない。省くには、operator が旧 master が Proxy で動いている間（pod を消す前）に
discard を指示する順序にする（今の parked staged rebuild の grant は起動後）。これは本書の範囲外（別 Issue）。

位置づけ: **継続（本命）が拒否されたときの経路**であり、(a) 継続が使えない legacy・複数 hop・WAL が purged の場合、
(b) 容量が足りない場合に必要。継続が既定で有効になっても残す。

---

## 9. 規模の評価（47 GB と 300 GB）

作り直しの数値は本番の実測（1 コピー 47 GB、13〜30 分、ディスク 2 倍）から、データ量に比例して伸ばした見積り
（300 GB は 6.4 倍）。継続の数値は設計上の見積りで、**未実測**（段 0・4 で測る）。

| 項目 | 47 GB | 300 GB | 備考 |
|---|---|---|---|
| 今の staged rebuild の時間 | 13〜30 分（実測。約 26〜60 MB/s） | 約 1.4〜3.2 時間 | コピー中の書き込みを WAL で追う量が 10 倍負荷でさらに増え、**収束しないおそれ** |
| 今のディスクのピーク | 約 93 GB（実測。旧 47 + staging 49） | 約 600 GB 以上（旧 300 + staging 300 + WAL） | PVC の容量を 2 倍にするか、旧コピーを先に捨てる |
| 継続の再合流の判定 | 1 秒未満（probe 1 往復 + WAL の接尾の走査 + 1 回の fsync） | 同じ | データ量によらない。接尾は予約キーの数件 |
| 継続の catch-up | 停止中の書き込みの WAL の再生 | 同じ | 書き込みの量 × 停止時間。例（説明用、実測ではない）: 10 MB/s の WAL を 10 分止めると約 6 GB。コピー 300 GB の 1/50 |
| 継続のディスクのピーク | 1 コピー + 後継の WAL | 同じ | staging なし。後継の WAL の保持は停止時間分 |
| 起動時の走査（再起動の側のコスト） | クリーン停止で約 1 分（見積り）、kill 後は耐久カウンタで短縮 | 約 7〜8 分 / 耐久カウンタ | 継続も作り直しも払う。別 Issue（起動時の走査）の対象 |
| discard-before-copy | ピーク約 1 コピー、時間は作り直しと同じ | ピーク約 1 コピー（300 GB）、時間 1.4〜3.2 時間 | 他に 2 つ以上の Active が要る。旧コピーを失う |

要点:

- 継続はコピーのサイズに依存しない。作り直しは線形で、書き込みが増えるほど追いつきにくくなる。
- 継続が使える間は、後継の WAL の保持に必要な量は「停止時間 × 書き込み量」で、作り直しの「コピー時間 × 書き込み量」の
  数十分の 1。10 GiB の既定の上限に収まるかは書き込み量による（段 4 で測る）。
- 300 GB の規模では、継続が前提になる（作り直しは 1 回あたり数時間・600 GB で、1 台ずつの入替を現実の時間で終えられない）。
  discard-before-copy は容量の問題だけを解き、時間は解かない。

---

## 10. 実装の段階とテスト

各段は独立にマージでき、段 2 までは既定で無効（挙動は今のまま）。

### 段 0: 前提の確認と実測（コードの挙動は変えない）

- V1: 旧 master の再起動・clean 停止が書くキーが全部予約キーか（単体: 空でないコピーを開いて閉じ、WAL の接尾の
  全 op のキーが `is_reserved_key` に入ることを確かめる。入らなければ集合を直す）。
- V2: V1 の後の旧 master に fence の後でユーザーキーの書き込み（reaper の chunk など）が入る頻度（window E2E の
  旧 master で、窓の後の `latest - L` と接尾のキーを記録する）。
- V3: 旧 master の WAL の `(L, latest]` を batch 単位で読む関数 `wal_tail_only_reserved(L)` と、L が batch の
  境界かを返す関数（cutter。`wal_decoder` / `get_updates_since` を使う）。
- V4: 窓の E2E で、旧 master の `latest_sequence_number` が L のまま、または予約キーだけが増えることを記録する。
- V5: replica だけが持つ補助状態（meta CF の label 行、tombstone 件数、耐久カウンタ、`_tomb_live`）が、
  master として作られたコピーを E' の replica として使うとき壊れないか（`apply_wal_batches` と tombstone の
  sweep が、旧 master のコピーの meta 行を epoch の不一致として扱えること）。
- 成果物: 結果を本書の §11 に追記。V1・V3 が期待どおりでなければ、設計を直してから先へ進む。

### 段 1: flared — 後継の記録 v2 と probe（外部に見える変更は追加項目のみ）

- `left_copy_id`・`gen`・`committed_at_ms` を記録に足す（`serialize_continuation` / `parse_continuation` は v1 を読み続ける）。
  operator が `seal` で `left_copy_id` を渡す（窓の `seal` の引数と `windowSeq` の入力）。
- cutter: v1・v2 の往復、v1 を読んだ standby の動作が不変、probe の応答の追加項目。
- operator の単体（Lean）: `WindowProto` の `sealCmd` に `left_copy_id` が載ること、決定が変わらないこと
  （窓の既存の単体が全部通る）。

### 段 2: flared — 再合流（既定は無効 `rocksdb-left-copy-rejoin = off`）

- `decide_left_copy`（純関数）、`storage_rocksdb::left_copy_rejoin`、`handler_reconstruction` の `_try_left_copy_rejoin`、
  stats `rocksdb_left_rejoin`、metric、予約キーの追加。
- **cutter**:
  - 決定表の各行を 1 つずつ（C0〜C18）。入力の全組合せを数えて「continue は全条件が揃う 1 通りだけ」。
  - 載せ替えの原子性: 書く前で落ちる、書いた後・メモリ更新の前で落ちる（`reopen` で E' か E のどちらかだけが読める）。
  - ロックの中の再確認: probe の後・ロックの前に epoch・master_id・incarnation・WAL の接尾を変える seam
    （`FLARE_TEST_REJOIN_HOLD` 系）で C17 が当たる。
  - WAL の接尾: put・delete・merge・range delete・予約キーのみ・batch の境界をまたぐ L・空の接尾。
  - 冪等: 2 回目は `already`。stale な follower の group が落ちる（`apply_refused_stale_follower`）。
  - 無効のとき（既定）は今の経路と byte 単位で同じ（回帰）。
- **flared cutter の fault injection**: `FLARE_TEST_REJOIN_CRASH_AT=before-write|after-write|after-memory`。

### 段 3: operator

- 台帳の `leftCopy`（JSON の往復、古い status の読み込み、CRD のスキーマ。窓の `handoverFence` のスキーマ欠落で
  値が消えた過去の事故があるので、**CRD の schema を同じ変更で足し、読み戻しを試験する**）。
- 窓の後の status 書き込みに同乗（窓の中に API 書き込みを足さない。窓の単体の回帰）。
- 旧 master の stats から `leftCopy.state` を更新、Event `FlareOldMasterRebuilt`、metric。
- 分類: 載せ替えた旧 master のコピーを `continued` の replica と同じに見る単体（`PromotionEvidence` の
  `continuedFor` / `classifyContinued`、`ReplicaRepair` の ledger が drop を数えない、R3 の rebind）。
- chart の値 `oldMasterContinuation: off|on`（flared の ini に写す）。
- Lean 単体: 上のすべて、既存の窓・replica の継続の単体が全部通ること。

### 段 4: kind の E2E（新しい suite `old-master-continuation-*`、failure injection 込み）

共通の検査: クライアントのエラー 0、ACK 済みの欠落 0、いつでも master が 1 つ以下、旧 master と後継の全 key・値・期限の一致、
`rocksdb_staged_switched` と `snapshot_bootstrap` が増えない、旧 master の data dir のピークが
切替前の 1.1 倍以下、再合流の時間と Active までの時間を記録。

| suite | 内容 | 期待 |
|---|---|---|
| `…-pvc` | 窓の切替 → 旧 master の pod を同じ PVC で作り直し（rolling）。書き込みを流し続ける | 再合流 `continued`、作り直しなし |
| `…-pvc-size` | データ量 2 通り（例 1 GB と 5 GB）で再合流の時間を測る | 時間が量に依存しない（作り直しは線形） |
| `…-tmpfs-pod` | tmpfs で pod を消す | 今と同じ（作り直し）、回帰なし |
| `…-tmpfs-container` | tmpfs でコンテナだけ再起動 | 再合流 `continued` |
| `…-write-after-fence` | seam（`FLARE_TEST_OLD_MASTER_WRITE_AFTER_FENCE`）で V1 の後に旧 master の DB にユーザーキーを書く | C13: 作り直し、CRITICAL・Event、ACK の欠落 0 |
| `…-l-mismatch` | 旧 master の WAL の末尾を削る seam（latest < L）／L を batch の途中にする seam | C11 / C12: 作り直し |
| `…-wal-purged` | 後継の WAL を TTL・サイズ・手動で purge（S+1 を失わせる）してから旧 master を起動 | C16: 載せ替え前に作り直し、旧コピーは無変更 |
| `…-crash-in-rejoin` | `FLARE_TEST_REJOIN_CRASH_AT` の 3 点 | 再起動後に E か E' のどちらかで整合、最終的に Active |
| `…-second-switch` | 旧 master の復帰前に同じ partition でもう一度切替 | C5: 作り直し（今と同じ） |
| `…-successor-restart` | 後継を commit 後に kill -9、旧 master が再合流中・再合流前 | 記録は残り、継続できる／できなければ作り直し |
| `…-legacy` | 窓を無効（`HANDOVER_WINDOW` off）にした切替 | C6: 作り直し（今と同じ） |
| `…-copy-replaced` | PVC を空にして作り直し／copy id を変える seam | C8: 作り直し |
| `…-rollback` | seal の失敗で rollback（V1'） | 記録なし、旧 master は master のまま、再合流なし |
| `…-disabled` | 機能を無効 | 今の staged rebuild（回帰） |

### 段 5: 有効化と運用

- 既定を on にする前に、段 4 の suite を全部通し、本番相当の負荷（窓の測定と同じ）で `refused:*` の割合を測る。
- ロールアウトの順序: **flared 先行**（記録 v2 の追加は無害）→ operator（`left_copy_id` を渡す）→ 有効化。
  v1 の記録は拒否されるだけなので、混在の期間も安全。
- alert: `write_after_fence`（ACK 損失の疑い。即時）、`refused` の継続的な増加（再合流が効いていない）。

---

## 11. 確認していないこと・未決事項

確認していない（段 0 で確認する）:

- V1: 起動・停止が書くキーが全部 `is_reserved_key` に入るか。clean-stop の記録・耐久カウンタが入っているかは読んでいない。
- V2: reaper の chunk の途中で V1 が適用されたとき、1 chunk が V1 の後に走るか。
- V5: master として作られたコピーの meta CF・tombstone の状態を E' の replica として扱えるか。
  replica の継続は follower が WAL から作ったコピーを前提にしているため、旧 master のコピーとの差は未検証。
- operator の割り当て（`Main.lean`）が、Proxy の旧 master を座らせる前にそのコピーを forbidden / unknown と
  分類する経路（`lastMasterHistory` が E' の master と違うことを理由にしたもの）を全部は辿っていない。
  載せ替え後のコピーが `rebuilt_from = (M', E', E')` と reason `continued` を持つので replica と同じに
  読めるはずだが、段 3 の単体で縛る。
- 記録の `left_incarnation` と copy id が窓の前の stats から取れること（`rocksdb_copy_id` は stats にあることを確認済み。
  `seal` への配線は段 1）。

reviewer への質問は報告に書いた。主なもの:

1. Q1 flared 主導（推奨）と operator 主導（grant 方式）のどちらにするか。
2. Q2 初版は窓の記録だけを対象にするか、legacy も同じ検査で許すか。
3. Q3 後継の記録 v2（`left_copy_id`・`gen`・`committed_at_ms`）の追加で良いか。
4. Q4 旧 master 用に WAL pin を延ばすか（既定の TTL・サイズに任せるか）。
5. Q5 `left_rejoin_max_ms` の既定（6 h）。
6. Q6 複数 hop は対象外で良いか。
7. Q7 C13 を「接尾が予約キーだけ」にするか、「latest == L の厳密一致」にするか（後者は再起動の補助書き込みで常に外れる）。
8. Q8 discard-before-copy を本 Issue で実装するか、別 Issue に分けるか。
9. Q9 tmpfs のコンテナ再起動（コピーが残る）も対象に含めるか。
