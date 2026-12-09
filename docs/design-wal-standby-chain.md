# 外部 standby の chain 契約（F1）: 計画的な切替の後も続けてよい条件

対象: node map に載らない flared（外部 follower）が、各 partition の master から `repl_sync_wal` で WAL を引き、自分の RocksDB に当て続ける構成。operator は follower に接続しない。純関数は `src/lib/chain_continuation.h`、試験は `test/lib/test_chain_continuation.cc`。

## 結論（先に）

**第 1 版（1b441ac8）の時点では、flared が出す証拠が足りず、すべての master 切替で取り直しだった。** この第 2 版（F1）は、足りないものを §4〜§9 で定める: 後継の継続 commit と**同じ batch** に書く継続の記録、それを読む non-applying の probe（`repl_continuation`）、follower 側の原子的な切替、故障ごとの決定表、P1〜P6 の再証明。継続するのは、記録が完全で、follower の位置が旧 master の最終 LSN と**ちょうど**一致し、後継が追いついた印があるときだけ。それ以外は今までと同じく取り直し（fail closed）。

**取り直しの意味（STANDBY-RESEED-POLICY, `docs/WAL_STANDBY_FOLLOW.md` §1・§4.1・§4.2）:** 外部 follower は最後の copy なので、この文書の決定表で「取り直し」と書いた行は、自動の snapshot ではなく **HOLD_COPY**（copy に触れず・何も当てず・理由を記録して止まり、ユーザーの `flared --wal-standby-reset` だけが取り直す）になる。自動の snapshot は初回（DB の外の latch が無く copy が空）だけ。継続の receipt には、決定表の束縛に加えて **cluster・handover の attempt（hid）・S（`seq` ≠ 0）** が要る（`receipt_incomplete`）。クラスタ内の replica の取り直しはこの方針の対象外（従来どおり）。

## 1. 外部 follower が観測できるもの・できないもの（第 1 版の時点。§4 の probe で「読める」に変わるものは §4 に書く）

読めるのは、master の 12121 への `repl_sync_wal`（応答の最初の行 `EPOCH <epoch> <latest> <incarnation> <master_id>`、続く WAL batch）と `stats`（`rocksdb_source_epoch`、`rocksdb_source_epoch_reason` など）だけ。

| 項目 | 読める？ | 根拠 |
|---|---|---|
| 現在の master の epoch E'、incarnation、master_id | 読める | EPOCH 行（`op_repl_sync_wal.cc`） |
| epoch が `continued` で作られたこと | 読める（label のみ） | `stats` の `rocksdb_source_epoch_reason`。継続 commit だけが `continued` を書く（`history_commit`）。後継の次の epoch 変更まで残る |
| 後継の継続 commit の batch | WAL には入る。**ただし中身は予約キーだけ** | 後継の commit は epoch・reason・master_id（と cursor）を 1 つの `WriteBatch`（sync 書き込み）で書く。予約キーなので、既存の decoder は番号だけ進めて捨てる（`wal_decoder::_record`）。follower が自前で batch を読めば見える |
| 旧 epoch E（離れた履歴） | **読めない** | 後継は from_epoch を commit に書かない（replica だけが `__flare_repl_continued` に残す） |
| 継続位置 S（「n2 の seq S から続く」） | **読めない** | S は pending の記録にだけある。commit で pending は消える。後継には `continued` の記録も残らない（commit で Delete） |
| 旧 master の最終 LSN（E の空間） | **読めない** | 旧 master は V1 で replica になり、継続 commit で epoch が E' に変わる。follower が E のまま読みに行くと `epoch_mismatch`。しかも E の LSN と後継の S は別の空間で、対応は記録されていない |
| 後継が旧 master の最終 LSN まで追いついたこと（論理内容のダイジェスト D の一致） | **読めない** | D の比較は operator のバリアの中だけ（設計 §4-2）。結果はどこにも書かれない |
| 計画的な handover が正常に完了したこと（V2 で commit、abort / rollback でない） | **読めない** | 完了は operator の内部状態。flared は commit batch 以外に完了印を持たない |
| hid・arm された map の版（binding） | **読めない** | 後継の commit で pending ごと消える |
| 旧 master の incarnation | **読めない** | 同上（pending の `incarnation` は後継自身のもの） |

## 2. 契約

外部 follower が新 master から続けるのは、次の (a)(b)(c) がすべて成り立つときだけ。それ以外は止めて `repl_snapshot` で取り直す（fail closed）。

- (a) 計画的な handover が正常に完了した: 継続の記録が `completed`、epoch の reason が `continued`。
- (b) 継続の記録が永続的で（WAL batch か永続キーから読む。メモリや grace 期間の状態は不可）、binding が検証できる: 記録の from_epoch・旧 master_id・旧 incarnation が follower の chain と一致し、to_epoch・master_id・incarnation が今の master と一致する。
- (c) 後継が旧 master の最終 LSN まで追いついた（記録の `successor_caught_up`）うえで、follower の適用済み位置が記録の旧最終 LSN とちょうど一致し、後継の WAL の「S より上の最初の batch」が S+1 から始まる。

## 3. 決定表

上から順に評価し、最初に当たる行が結果。

| # | 条件 | 結果 | reason |
|---|---|---|---|
| 1 | follower の epoch / incarnation / master_id のどれかが空 | 取り直し | follower_identity |
| 2 | master の identity を完全に読めていない | 待つ（コピーは残す） | unobservable |
| 3 | epoch 同じ、incarnation か master_id が違う（継続 commit 前の後継、コピー交換・別の lineage） | 待つ（上限を超えたら取り直し） | same_epoch_other_copy |
| 4 | identity 同じ、cursor が purged / ahead | 取り直し | cursor_unservable |
| 5 | identity 同じ、cursor ok | 同じ chain を続ける | same_identity |
| 6 | epoch が変わった、記録なし、reason が `continued` | 取り直し（証拠不足） | no_evidence |
| 7 | epoch が変わった、記録なし、reason が `continued` 以外（計画外 failover・crash・rebuild・reseed・new・bulk・seed） | 取り直し | not_continued |
| 8 | 記録あり、reason が `continued` 以外 | 取り直し | not_continued |
| 9 | 記録が永続的でない | 取り直し | not_durable |
| 10 | handover が完了していない（abort / rollback / 途中） | 取り直し | not_completed |
| 11 | binding の不一致（hid の partition、from_epoch・旧 master_id・旧 incarnation・to_epoch・master_id・incarnation、空、to==from。2 回先の epoch の記録もここ） | 取り直し | binding_mismatch |
| 12 | 旧 master の最終 LSN が記録にない | 取り直し | old_last_unknown |
| 13 | follower の位置 < 旧最終 LSN（追いついていない。取りこぼした分は新 master から引けない） | 取り直し | behind_old_last |
| 14 | follower の位置 > 旧最終 LSN | 取り直し | ahead_of_old_last |
| 15 | 後継が追いついた印がない | 取り直し | successor_not_caught_up |
| 16 | S より上の最初の batch をまだ読んでいない | 待つ | next_unknown |
| 17 | その batch が S+1 より後から始まる（欠番） | 取り直し | gap |
| 18 | その batch が S 以下から始まる（重複・重なり） | 取り直し | overlap |
| 19 | 上のすべてを満たす | 後継の S から続ける | continued |

「待つ」は上限付きの再試行にする（上限はふるまいを持つ F2 が決める）。上限を超えたら取り直し。

行 3 を待つにする理由: 計画的な handover では、operator は後継を master にした map（V2）を準備済みの replica に先に送り、後継はその後に継続の epoch を commit する。その間に V2 を適用済みの Pod から master を聞いた follower（再起動直後の discovery など）は、まだ旧 epoch のままの後継に、後継自身のコピーの識別で答えられる。ここで取り直すと、継続できたはずの follower が snapshot を取り直す（E2E wal-standby-follow T8 で観測）。待つ間は何も当てないので fail closed は変わらない。後継が commit すれば epoch が変わり、行 6 以降で判定される。本当にコピーが入れ替わった source はそのまま同じに読めるので、上限で取り直しになる。

試験（cutter）: 各行を 1 つずつ確かめる試験と、12 個の入力ビットの全組合せ（約 4 千通り）を、契約の条件の積との一致で確かめる試験。後者は「継続するのは全条件が揃う 1 通りだけ」「identity が完全に読めないときは必ず待つ」を含む。


## 4. protocol: non-applying probe `repl_continuation`

reviewer の要件: 継続の証拠を読むために、(A) 遷移の証拠だけを返す non-applying probe か、(B) `epoch_mismatch` 応答に証拠を付ける、のどちらかを足す。`expected_epoch` を空にして通常の WAL を読む抜け道は作らない。

**選択: (A) probe。** 理由: (B) は `epoch_mismatch <epoch>` を読むクラスタ内の follower と archive の parser に触る。`repl_sync_wal` の「不一致なら WAL を 1 つも返さない」という契約も崩す。probe は別の op なので、応答を小さく固定でき（WAL も key もデータも返さない）、単体で試験できる。

```
request:  repl_continuation <from_epoch>\r\n          (from_epoch は follower が今従っている epoch。空・"-" は SERVER_ERROR bad_epoch)
reply:    EPOCH <epoch> <latest> <incarnation> <master_id>\r\n      (repl_sync_wal と同じ形)
          CONTINUATION none <why>\r\n
        | CONTINUATION v1 <hid> <from_epoch> <to_epoch> <seq> <left_master_id> <left_incarnation> <master_id> <incarnation> <old_last_lsn> <caught_up> <leader_epoch> <map_version> completed\r\n
          NEXT <base>\r\n | NEXT none\r\n        (CONTINUATION v1 のときだけ)
          END\r\n
```

server の規則（`storage_rocksdb::continuation_view`）:

- **読み取り専用**。read lock だけを取り、書かない。WAL の batch、key、value は 1 つも返さない。external follower の registry（admit / clamp / lag の記録）にも入れない。接続は `stats` と同じ扱い（読むのは識別子だけで、`stats` がすでに出しているもの）。
- 記録は DB の永続キー `__flare_repl_continuation` を **Get して**読む（メモリや grace 期間の状態からは作らない）。読めた記録だけが `durable` で、応答に載るのはそれだけ。
- 次のどれかなら `CONTINUATION none <why>`: 記録がない（`absent`）、読めない・parse できない（`unreadable`）、`from_epoch` が要求と違う（`other_from_epoch`）、`to_epoch` / `master_id` / `incarnation` が**今のこの copy の識別**と違う（`stale`: 後の epoch 変更・再構築・コピー入れ替えの後の古い記録）、`completed` でない。
- `NEXT` は `get_updates_since(S, max_batches=1, applied_through=S)` の最初の batch の base（S より上の最初の batch。strict follow が最初に見るものと同じ）。まだなければ `none`。
- 応答の前後で識別（epoch・incarnation・master_id）を読み直し、違えば `SERVER_ERROR identity_changed`（`repl_sync_wal` と同じ規則）。
- この probe を知らない flared（F1 より前）は `ERROR` を返す。follower はそれを「証拠なし」と読んで取り直す。

follower が probe から読めるようになるもの（§1 の表の「読めない」が変わる）: 継続位置 S、旧 epoch E、旧 master_id・旧 incarnation、旧 master の最終 LSN、後継の caught_up、hid・leader_epoch・arm された map の版（binding）、S より上の最初の batch の base。「計画的な handover が完了した」は、記録が存在し `completed` で、epoch の reason が `continued` で、binding が follower の chain に一致することで足りる（abort / rollback は記録を作らない: §6）。

## 5. 継続の記録

```
__flare_repl_continuation = "v1 <hid> <from_epoch> <to_epoch> <seq S> <left_master_id> <left_incarnation> <master_id> <incarnation> <old_last_lsn> <caught_up> <leader_epoch> <map_version> completed"
```

| 項目 | 意味 | 由来 |
|---|---|---|
| hid | handover の id（`p<partition>-a<attempt>-<demote ms>`）。follower は `p<自分の partition>-` で始まることを確かめる（別の partition の記録を混ぜない） | operator → pending |
| from_epoch / to_epoch | 離れた履歴 E と継いだ履歴 E' | 後継の `promote_prepare`（既存） |
| seq S | 後継自身の sequence。follower はここから続ける | 同上（既存） |
| left_master_id / left_incarnation | 旧 master の lineage と物理 copy | operator が旧 master の最終の stats から渡す。後継は left_master_id を自分の master_id と照合する |
| master_id / incarnation | 後継の commit 後の lineage と copy | pending（既存） |
| old_last_lsn | 旧 master が V1 で書き込みを止めた後の最終 LSN（旧 master の sequence 空間） | operator が fence の後に読んだ値（§6） |
| caught_up | commit の**排他区間の中で**、後継の WAL follow の cursor が old_last_lsn にちょうど等しかったか（1 / 0）。digest や operator の主張では決めない | 後継 |
| leader_epoch | handover を駆動した operator の lease の世代（`transitions`） | operator → pending |
| map_version | この記録が arm された V2 の版 | arm（既存の `armed_version`） |

- **書くのは後継の `history_commit` だけ。epoch・reason・master_id（と cursor）と同じ `WriteBatch`（sync）に `Put` する**。別の書き込みでは書かない。したがって「記録がある ⇔ その継続 commit が永続化された」（原子的）。commit が失敗・拒否（`refused:deadline` など）なら記録も epoch も変わらない。
- 記録が書かれるのは、operator が §6 の項目をすべて渡したときだけ。渡さない（古い operator）ときは、今までどおりの継続 commit（replica の継続）で、記録は書かない。外部 follower は取り直しになる（`no_evidence`）。
- pending の形式は `v1 ... <armed_version>` に `<old_last_lsn> <left_master_id> <left_incarnation> <leader_epoch>` を足した形にする。旧形式（12 項目）も読める（記録を書かない pending として扱う）。
- 記録は後継の次の epoch 変更まで残る。次の継続 commit は上書きし、それ以外の epoch 変更（failover、再構築）では記録の `to_epoch` が現在の epoch と一致しなくなるので、probe は `stale` と答える（記録を消す書き込みは足さない）。checkpoint に載って別の copy に渡っても、incarnation が違うので使われない。
- 記録は予約キー（`is_reserved_key`）。既存の decoder は番号だけ進めて捨てる（変えない）。`stats` に `rocksdb_continuation`（記録の 1 行、なければ `-`）を出す。

## 6. fence と「追いついた」の確定

reviewer の要件: 旧 master を最終 LSN で fence してから old_last_lsn / caught_up を確定する。digest 一致だけで追いついたとしない。

1. **fence は V1（demote）**: 旧 master は V1 の map で Down になり、書き込みを受けない（既存。L1 と W による）。V1 の適用後に旧 master の `rocksdb_latest_sequence_number` を読んだ値が L。operator は prepare の中で旧 master の stats を、replica の読み取りの前後（`oBefore` / `oAfter`）で読み、**L・boot id・incarnation・master_id が前後で同じ**であることを要求する（既存の L の比較に incarnation を足す）。違えば継続しない（既存の fallback）。
2. **後継の prepare の後でもう一度**旧 master を読み（`oAfter2`）、L・boot・incarnation が同じことを要求する。動いていたら discard して継続しない（replica も取り直しになる。今までは prepare の後は見ていなかった）。
3. operator は L・旧 master の master_id と incarnation・leader_epoch（lease の `transitions`。0 や読めないときは継続しない）を `promote_prepare` に渡す。後継は pending に保存する。
4. 後継は prepare 時に left_master_id が自分の master_id と同じこと、cursor が L にちょうど等しいことを見る。**違っても prepare は拒否しない**（クラスタ内の replica の継続を、外部 follower のための条件で止めない: reviewer の要件 5）。違うなら pending に `caught_up` を立てないだけ。
5. commit のとき、排他区間の中で cursor を読み直し、`caught_up = (pending が caught_up) && (cursor == L) && (自分の master_id == left_master_id)` を決めて、継続の記録に書く。commit は arm された V2 の map でしか起きない（既存）。V2 は後継が L まで追いつく前には出ない（operator は `excluded` で後継の cursor == L を要求する。既存）。

caught_up が 0 の記録も書く（継続 commit 自体は有効で、replica は継続する）。外部 follower は `successor_not_caught_up` で取り直す。

## 7. follower の動き

1. 通常は今まで（F2）どおり、本物の expected_epoch で `repl_sync_wal` を引く。
2. identity が変わった信号（`epoch_mismatch` など）が来たら、`stats` で識別と reason を読み（既存）、epoch が変わっていて reason が `continued` のときだけ probe（`repl_continuation <自分の epoch>`）を引く。reason が `continued` でなければ probe はしない（行 7: `not_continued`）。
2a. probe の記録の旧最終 LSN（L）より follower の cursor が小さいとき（切替が、旧 chain の最後の batch を引く前の poll 間隔の中に来た）、**判断の前に旧 chain の末尾を旧 master から引く**。相手は、この chain で最後に whole な slice を返した source（計画的な切替では旧 master。drain の間は生きている）。要求は今までと同じ strict follow で、state の本物の epoch・incarnation・master_id を付ける（旧 master は別の履歴を拒否する）。回数は 8 slice までで、各 slice が進む間だけ続ける。接続できない・進まない・strict の検査に落ちたときはそこでやめ、そのまま 3. で判断する（cursor < L なら `behind_old_last` で取り直し、L を越えたなら `ahead_of_old_last` で取り直し）。新しい規則は増えない: 3. の判断は cursor == L のときだけ継続を許す。
3. 純関数 `decide_chain`（§3）に、follower の chain、master の識別、probe から作った evidence（`durable` = probe が DB の記録として返したもの）と、NEXT を渡す。`待つ` は `unprovable_limit` 回まで。超えたら取り直し。
4. `chain_continue_successor` のときだけ、**1 つの synced WriteBatch**（`storage_rocksdb::standby_continue_chain`）で次を書く:
   - epoch := E'、epoch reason := `continued`、master_id := 新、cursor := S、
   - follower 側の継続の記録 `__flare_repl_continuation`（受け取った記録に、切替前の cursor（= old_last_lsn）と follower 自身の incarnation を足したもの）。
   書く前に、排他区間の中で DB の epoch・master_id・cursor・incarnation が follower の chain と記録に一致することを**もう一度**確かめる（そうでなければ何も書かず取り直し）。cursor は適用した変更と同じ batch に書かれる既存の性質（`apply_wal_batches`）と同じ位置にある。
5. 続けて `STANDBY_STATE` を新しい識別（epoch、source の incarnation と master_id、`seed_seq := S`）で書き直す（tmp + fsync + rename）。`seed_seq` を S にするのは、`cursor_below_seed` の検査が旧空間の seed に対して新空間の S を比べて誤って取り直さないため。
6. 4. と 5. の間で落ちたとき: 起動時に DB の epoch が state と違い、DB の follower 側の記録が「state の epoch から DB の epoch への継続」を名乗り、source の識別が一致するなら、state を書き直して続ける（`reconcile_state`、純関数）。それ以外は今までどおり `local_epoch_changed` で取り直し。
7. 切替の後の最初の slice は strict で、cursor S の次の batch（S+1 を含む）から始まらなければ、`gap` / `overlap` / `duplicate` で取り直し（既存の規則）。probe の NEXT は、その前にもう一度同じことを見る。

`STANDBY_STATUS` に `continued_count` `continued_unix` `continued_hid` を足す。計画的な handover の E2E は、`snapshots` が増えず `continued_count` が増えることで「取り直していない」を示す。

## 8. 故障ごとの決定表（fail closed）

どの行も「継続するのは §3 の行 19 だけ」の中で扱われる。左の列の右に、flared が実際に出すもの（証拠）を書く。

| 故障 | 後継・master 側に残るもの | follower の判断 | reason |
|---|---|---|---|
| 計画的 handover が完了、follower が旧 master を L まで引いていた | 継続の記録（caught_up=1）、reason `continued` | **継続**（取り直さない） | `continued` |
| 旧 master が L まで引かせる前に止まった・follower が遅い（cursor < L。§7 2a で旧 master から末尾を引いても L に届かない） | 同上 | 取り直し（取りこぼした分は新 master から引けない） | `behind_old_last` |
| follower が L より先（別の chain の位置・壊れた cursor） | 同上 | 取り直し | `ahead_of_old_last` |
| handover の abort / rollback（V2 の前） | pending を捨てる。epoch・記録は変わらない | 同じ identity が続く（切替なし）。切替が起きていれば reason が `continued` でなく記録もない | `same_identity` / `not_continued` |
| 計画外の failover・crash の後の昇格 | epoch は進む、reason は `continued` でない。記録は古い（`stale`） | 取り直し | `not_continued` |
| 後継の commit の前の crash | pending だけ（epoch・記録は変わらない）。再起動後に期限で捨てる | 切替は起きていない。起きたなら上の行 | — |
| 後継の commit の後の crash・再起動 | 記録は commit と同じ sync batch なので残る | probe は同じ記録を返す。継続できる | `continued` |
| 後継の再構築・copy 入れ替え（incarnation が変わる） | 記録の incarnation が現在と違う → probe は `stale` | 取り直し | `no_evidence` |
| follower が 2 回先の epoch に追いつく（間の継続を読んでいない） | 記録の from_epoch が follower の epoch と違う → probe は `other_from_epoch` | 取り直し | `no_evidence` |
| 別の partition の記録・別の lineage（hid の partition、master_id、incarnation が違う） | — | 取り直し | `binding_mismatch` |
| identity を読めない（stats / probe が切れた、probe の応答が途中で切れた・識別が応答中に変わった） | — | 待つ（コピーは残す）、上限を超えたら取り直し | `unobservable` / `wait_limit` |
| probe を知らない旧 flared、記録なし、記録が読めない・形が違う | `ERROR` / `none` | 取り直し | `no_evidence` |
| caught_up=0、old_last_lsn が不明、完了でない記録 | 記録の内容 | 取り直し | `successor_not_caught_up` / `old_last_unknown` / `not_completed` |
| S より上の最初の batch が S+1 でない（欠番・重なり・重複） | NEXT と、その後の strict な stream | 取り直し | `gap` / `overlap` |
| 切替の batch の書き込みが拒否された（DB の識別が検査に合わない） | 何も書かない | 取り直し | `continue_refused` |
| follower の再起動（切替の前、batch の後、state の後） | 前: 同じ判断をやり直す。batch と state の間: §7-6。後: 通常 | 同上 | — |
| follower の local copy が信用できない | — | 継続の前に `check_local` が取り直し | 既存の `local_*` |

重複適用・欠番がないことの根拠: cursor は適用した変更と同じ batch にあり（既存）、切替の batch は cursor を S にするだけで変更を適用しない。S 以下の batch は共通の apply 規則が飛ばす。S+1 からの batch は strict が連続性を見る。別の chain の混在は、識別（epoch・incarnation・master_id）が `repl_sync_wal` の応答ごとに追っている copy と一致することで防ぐ（既存）。

**外部 follower の失敗は、昇格候補や replica repair の状態と混同しない**（reviewer の要件 5）。理由は 3 つ:
1. 外部 follower の取り直しの理由は、follower 側の `STANDBY_STATUS` と log にしか出ない。node map、promotion の根拠（R3）、replica repair の ledger、`repl_follow_state` には何も書かない。
2. probe は読み取り専用で、master 側に状態を作らない。外部 follower の registry（`external_follower.*`）も動かさない（probe は WAL の要求ではない）。
3. 後継の継続の記録は caught_up=0 でも commit を妨げない。外部 follower のための条件（cursor が L、left_master_id、leader_epoch）が揃わなくても、prepare は拒否しない。replica の継続の可否は今までと同じ条件だけで決まる。

## 9. history continuation の安全性 P1〜P6 の再証明

対象の既存の設計: `docs/design-handover-history-continuation.md` §5。Lean のモデルは `flare_operator/FlareOperator/StateMachine/HistoryContinuation.lean`（判定の純関数だけで、P1〜P6 を述べる定理はない）。定理がない部分は、ここで論じる。Lean には、この版で増えた引数の形（`promote_prepare` の command、`fence` の判定）を足して unit test で固定する。

- **P1（中身の一致）** 外部 follower が継続するとき、follower の copy の内容は H での旧 master の内容と一致する。
  - follower は、ある snapshot（epoch E・旧 master の incarnation・master_id の source）から、strict な連続した適用（欠番・重なり・重複で止まる）で L' まで引いている。cursor は適用と同じ batch に書かれる。したがって内容は「source の LSN L' までの内容」。
  - 継続の条件 (c) は L' == old_last_lsn（ちょうど）。old_last_lsn は旧 master が fence された（V1）後の最終 LSN で、前後の読みで動いていない（§6-1, 2）。ゆえに follower の内容 = H での旧 master の内容。
  - 後継の内容は caught_up=1（commit 時の cursor == L）で、既存の P1（replica と同じ根拠: 旧 master が書かない H から V2、cursor が L）により H での旧 master と一致する。したがって follower の内容 = 後継の S での内容。
  - digest は使わない。operator の digest の一致は、この証明に必要ない（in-cluster の replica 側の根拠は変えていない）。
  - 弱める条件: follower が L より前（behind）か先（ahead）なら継続しない。
- **P2（遅れて届く旧 epoch の書き込み）** 継続の後、旧 epoch の書き込みを follower は適用しない。
  - follower への書き込みは `repl_sync_wal` の WAL だけ。切替の batch で epoch が E' になり、以後の要求は E' を expected_epoch に付ける。旧 master（E）がまだ答えても、識別（incarnation・master_id、epoch）が追っている copy と違うので適用しない（`set_expected_source`、既存）。
  - 切替の前に届いていた旧 epoch の WAL は、cursor が L のとき適用済み。L を超えるものは旧 master が書いていない（P1 の fence）。
- **P3（S 以降の継続）** 後継の WAL の S+1 以降が E' の全変更になる。
  - 後継は H から V2 まで書き込みを受けない（既存）。S より上の最初の batch が S+1 から始まることを、probe の NEXT（行 17, 18）と切替後の strict な stream の 2 回で確かめる。S+1 以降の予約キーだけの batch（arm、継続 commit、wal_pin）は decoder が番号だけ進めて捨てる（既存）。
- **P4（切替の原子性）** 後継: epoch・reason・master_id・cursor・継続の記録は同じ sync batch（§5）。follower: epoch・reason・master_id・cursor・follower 側の記録は同じ sync batch（§7-4）。どちらも meta CF に触れない。batch と `STANDBY_STATE` の間で落ちても、DB は旧か新のどちらかで起動し、state が遅れている場合は §7-6 で証明できるときだけ追いつく。証明できなければ取り直し。
- **P5（取り違えない）** 記録は hid、from/to epoch、旧新の master_id・incarnation、S、old_last_lsn を持つ。follower は §3 行 11 の binding をすべて確かめ、hid の partition も確かめる。probe は要求の from_epoch と現在の識別に束縛された記録しか返さない。冪等: 同じ記録を 2 回受けても、2 回目は DB の epoch が既に E' なので切替の batch は書かず、通常の slice になる。
- **P6（二重 master にならない）** 変えない。follower は node map に入らず、node コマンドを送らず、master の状態を変える書き込みをしない。probe は read lock だけ。後継の commit に足したのは 1 つの予約キーの `Put` だけで、promotion の関門・lease・arm の条件は変えない。operator の変更は prepare の中の読み取り 1 回と、`promote_prepare` の引数だけ。

## 10. 決めたこと・選択肢（レポートに挙げる）

| 論点 | 選択肢 | 選んだもの | 理由 |
|---|---|---|---|
| 証拠の読み方 | (A) non-applying probe / (B) `epoch_mismatch` に証拠を付ける | A | §4。in-cluster の parser と「不一致なら WAL を返さない」契約に触らない |
| caught_up の決め方 | operator の主張 / digest / 後継が cursor == L で決める | 後継が排他区間で決める | reviewer: digest 一致だけで追いついたとしない。operator が渡すのは L だけ |
| 外部 follower の条件が欠けたとき | prepare を拒否する / caught_up=0 の記録を書く | 記録を書く（caught_up=0） | replica の継続を外部 follower のための条件で止めない（要件 5） |
| NEXT の出どころ | follower が WAL を読む / probe が返す | probe が返し、切替後の strict stream でも見る | probe は WAL を返さない契約。2 重に確かめる |
| 古い記録の掃除 | epoch 変更のたびに消す / 現在の識別に束縛して無視 | 束縛して無視 | 書き込み経路を増やさない。epoch は毎回新しく、再利用されない |
| state ファイルの遅れ | 常に取り直し / 証明できるときだけ追いつく | 証明できるときだけ | batch の後の crash で全取り直しにならない（取り直しは重い） |
| 旧 flared（probe 未対応） | 継続に落とす / 取り直し | 取り直し | fail closed |
| 後継だけが継続する handover（残りの replica がない、2 台構成） | 今の `continuationPrepare` のまま（`prepared` が空なら継続しない）/ 後継だけでも継続を commit する | 今のまま（変えない）。kind E2E は 3 台にする | 後継だけの継続 commit は in-cluster の handover の状態機械（committingReplicas の空）を変える。F1 の範囲外。外部 follower は 2 台構成の計画的 handover では取り直しになる（安全側）。変えるなら別 Issue（推奨: 後継だけの継続を許す） |
| 旧 master の fence の読み | V1 の後に 1 回 / 前後 2 回 + 後継 prepare の後にもう 1 回 | 3 回（`fenceStable`） | L・boot・incarnation・master_id が 3 回とも同じでなければ、証拠なしの prepare（または discard）。動いた旧 master の L を記録に書かない |

## 11. 旧 master の tail の渡し切り（reverse dial、tail drain）

前提の §1: 旧 master の LSN（E の空間）と後継の S は別の空間で、対応は記録されていない。そのため、standby の位置 C が S より手前なら C+1..S は旧 master の WAL にしかなく、決定表 13（`behind_old_last`）は取り直し（HOLD_COPY では保持して止まる）になる。pull では standby が旧 master（proxy になっても到達できる）から S まで読んで条件 (c) を満たしたが、reverse dial では降格した旧 master が接続を閉じるので、その tail に届かない。

- **旧 master は降格で接続を閉じず retiring に入る。** S は、降格の map を適用する write 区間（排他）の中で読む最新 sequence（受け付け済みの書き込みはすべて WAL にある。新しい書き込みは W で待つか新 master に行く）。以後の応答は S を超える batch を送らない（降格後に後継の書き込みを自分の番号で適用しても S の履歴に混ぜない）。standby の位置が S に達したら `TAIL_END <S>`、standby が S を永続適用して `repl_retired_ack <S>`、旧 master が閉じる。
- **standby は新 master の hello を保留する**（`repl_dial_wait`）。旧 session を S まで読み切って ACK したら採用し、そのあと §3 の決定表と receipt（cluster、handover attempt、from/to identity、S、cursor の S までの連続到達、新 master の採用完了）で継続か HOLD。保留の上限（既定 30 秒）を超えたら旧 session を捨てて採用し、判定は同じ。**この保留は決定表を変えない**: 位置 C と S の関係、receipt の完全さで決まる点は §3 のまま。tail の読み切りは、行 13 を行 19 に変える手段にすぎない。
- **best effort:** 30 秒・pin した WAL（256 MiB）・LSN 差（200 万）のどれか、standby の停止・遮断、旧 master の pod の消失（preStop は待たない・強制削除・node 障害）で tail は渡らず、standby は HOLD（取り直さない）。データは壊れず、止まっている間は前の copy を持つ。切替・書き込み・preStop は retiring を待たない。
- **rollback（R3）:** retiring は降格した map と WAL pin の hid に束縛し、同じ履歴・別の hid でない・新しい map の再昇格だけが retiring を解く。tail の途中なら同じ接続で通常の follow に戻り、ACK の後なら旧 master は同じ identity で dial し直し、standby は決定表 5（`same_identity`）で S から続ける。standby が copy の履歴の上にいる identity は「離れた」として拒否しない。
- **fencing:** partition ごとの token は、新 hello の採用（ACK の後、または保留の上限）の 1 箇所でだけ進む。旧 session の適用は採用の前の token の下、採用の後に届く旧 session の書き込みは token 不一致で捨てる。保留の間に snapshot の commit は起きない。

