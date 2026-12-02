# 外部 standby の chain 契約（F1）: 計画的な切替の後も続けてよい条件

対象: node map に載らない flared（外部 follower）が、各 partition の master から `repl_sync_wal` で WAL を引き、自分の RocksDB に当て続ける構成。operator は follower に接続しない。純関数は `src/lib/chain_continuation.h`、試験は `test/lib/test_chain_continuation.cc`。

## 結論（先に）

**今の flared が出す証拠だけでは、外部 follower は安全に続けられない。** 判定（純関数と決定表）は実装したが、継続の経路を通すのに要る「継続の記録」を、後継がまだ書いていない。足りないものは末尾「足りないもの」に書く。それまでは、すべての master 切替で fail closed（取り直し）になる。これは安全側の既定で、今の挙動（切替で chain が切れる）と同じ。

## 1. 外部 follower が観測できるもの・できないもの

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
| 3 | epoch 同じ、incarnation か master_id が違う（コピー交換・別の lineage） | 取り直し | same_epoch_other_copy |
| 4 | identity 同じ、cursor が purged / ahead | 取り直し | cursor_unservable |
| 5 | identity 同じ、cursor ok | 同じ chain を続ける | same_identity |
| 6 | epoch が変わった、記録なし、reason が `continued` | 取り直し（証拠不足） | no_evidence |
| 7 | epoch が変わった、記録なし、reason が `continued` 以外（計画外 failover・crash・rebuild・reseed・new・bulk・seed） | 取り直し | not_continued |
| 8 | 記録あり、reason が `continued` 以外 | 取り直し | not_continued |
| 9 | 記録が永続的でない | 取り直し | not_durable |
| 10 | handover が完了していない（abort / rollback / 途中） | 取り直し | not_completed |
| 11 | binding の不一致（from_epoch・旧 master_id・旧 incarnation・to_epoch・master_id・incarnation、空、to==from。2 回先の epoch の記録もここ） | 取り直し | binding_mismatch |
| 12 | 旧 master の最終 LSN が記録にない | 取り直し | old_last_unknown |
| 13 | follower の位置 < 旧最終 LSN（追いついていない。取りこぼした分は新 master から引けない） | 取り直し | behind_old_last |
| 14 | follower の位置 > 旧最終 LSN | 取り直し | ahead_of_old_last |
| 15 | 後継が追いついた印がない | 取り直し | successor_not_caught_up |
| 16 | S より上の最初の batch をまだ読んでいない | 待つ | next_unknown |
| 17 | その batch が S+1 より後から始まる（欠番） | 取り直し | gap |
| 18 | その batch が S 以下から始まる（重複・重なり） | 取り直し | overlap |
| 19 | 上のすべてを満たす | 後継の S から続ける | continued |

「待つ」は上限付きの再試行にする（上限はふるまいを持つ F2 が決める）。上限を超えたら取り直し。

試験（cutter）: 各行を 1 つずつ確かめる試験と、12 個の入力ビットの全組合せ（約 4 千通り）を、契約の条件の積との一致で確かめる試験。後者は「継続するのは全条件が揃う 1 通りだけ」「identity が完全に読めないときは必ず待つ」を含む。

## 4. 足りないもの（証拠は十分ではない）

外部 follower が (a)(b)(c) を確かめるには、後継が継続 commit の**同じ batch** に「継続の記録」を書く必要がある（予約キー 1 つ。WAL に入るので follower が読め、永続キーなので `stats` からも読める）。

```
__flare_repl_continuation = "v1 <hid> <from_epoch> <to_epoch> <seq S> <left_master_id> <left_incarnation> <master_id> <incarnation> <old_last_lsn> <caught_up> completed"
```

必要な変更（F1 では実装していない。operator と flared の両方に及ぶため、小さく分けられない）:

1. 後継の `history_commit` が上の記録を commit batch に足す。今は S・E・旧 master_id を pending から使っているが、旧 master_id と旧 incarnation は後継は知らない。`history promote_prepare` か `arm` で operator が渡す必要がある。
2. **旧 master の最終 LSN（old_last_lsn）と「後継が追いついた」の結果**を operator が渡す。operator はバリア（L1・W・D の比較）の中でこの値を持っている。後継へ渡す引数に足し、D が一致したときだけ `caught_up=1` にする。
3. 記録は reserved key として `is_reserved_key` に入れ、`stats`（`rocksdb_continuation`）に出す。既存の decoder が捨てるのは変えない。follower は自前で batch を読む。
4. 記録は後継の次の epoch 変更（次の handover・failover）まで残す。次の変更で上書きされると、遅れた follower は binding の不一致（行 11）で取り直しになる。これは仕様。
5. これは flared の write と operator の prepare 手順を変えるため、history continuation の既存の安全性（P1〜P6、`docs/safety-evidence.json`）を再確認する必要がある。

注意: 旧 master の最終 LSN は旧 master の sequence 空間の値。外部 follower の位置と一致させるには、follower が旧 master の WAL を最後まで追いついていること（旧 master が V1 で書き込みを止めた後の最終位置まで）が前提で、追いつけていなければ行 13 で取り直しになる。長く遅れた follower は、切替のたびに取り直しになりうる。バリアの間に外部 follower の追従を待つ手順は作らない（operator は follower に接続しない）。

この記録が入るまで、F2（replayer）は行 6〜7 の通り、epoch が変わったらいつも取り直す実装で正しい（判定関数をそのまま使える）。
