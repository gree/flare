# 外部 standby の follower（F2）: `flared --wal-standby-follow`

node map に載らない flared（VM 上など、クラスタの外）が、各 partition の master に**自分から接続**して WAL を引き、自分の RocksDB に当て続ける。operator はこの follower に接続せず、操作もしない。認証はない（今の 12121 と同じ扱い）。

純関数の規則は `src/lib/wal_standby_policy.h`、IO は `src/lib/wal_standby.cc`、試験は `test/lib/test_wal_standby_policy.cc`（純関数）と `test/lib/test_wal_standby.cc`（RocksDB 上）。契約の根拠は `docs/design-wal-standby-chain.md`（F1）と `src/lib/chain_continuation.h`。

## 1. 方針: fail closed、そして自分では取り直さない（HOLD_COPY）

standby は全損のときの**最後の copy** なので、copy を自分で置き換えない。

- **自動の snapshot は初回の 1 回だけ**: 「初回 seed の latch」が無く、copy が空のときだけ（§4.1）。
- **続けてよいのは F1 の receipt が完全なときだけ**: 計画的な master handover の後、`repl_continuation` の記録が cluster・partition・handover の attempt（hid）・旧 master と新 master の identity・旧最終 LSN S を全部束縛し、follower の cursor がちょうど S で、新 master がその handover を採用済み（completed・durable・successor が S まで保持）で、S より上の最初の batch が S+1 のときだけ、snapshot なしに新 master の S から続ける。束縛が 1 つでも足りなければ続けない。
- **それ以外はすべて HOLD_COPY**: epoch・master_id・incarnation のどれかが変わった、何かを証明できない（欠番・重なり・重複・CRC・知らない応答）、cursor を source がもう持たない（`lsn_purged` / `lsn_ahead`）、記録がない・食い違う、空や別系統の master、計画外 failover、receipt の不整合。copy には**一切触れず**、何も当てず、状態と理由を記録して止まる（§4.1）。取り直しはユーザーの明示操作（`flared --wal-standby-reset`、§4.2）だけ。

止まっている間は新しい書き込みが standby に入らない。そのため hold は即時に critical で知らせる（§8.2）。

- `repl_sync_wal` には**いつも本物の expected_epoch** を付ける。空の epoch（や他の手）で `epoch_mismatch` の先を読むことはしない。
- 当てるのは既存の共通の apply 規則（`op_repl_sync_wal::run_client_follow` → `storage_rocksdb::apply_wal_batches`）だけ。apply の論理は複製していない。
- snapshot は既存の `op_repl_snapshot::run_client` → `swap_in_snapshot`（検証、未完了 sentinel、完了印と cursor を同じ synced batch に書く）。reverse dial では staging に受けて検証してから commit する。

## 2. 起動と設定

```
flared --wal-standby-follow /etc/flare-standby/standby.conf
```

前景で動き、`SIGTERM`/`SIGINT` で止まる（終了コード 0）。設定が使えないとき 2、データディレクトリ・DB・状態ファイルが壊れたとき 3（systemd が再起動し、耐久 cursor から続ける）。それ以外の失敗（接続できない・master が見つからない・遅い）は止まらず、バックオフして再試行する。ログは stderr（`journalctl` で読める）。

```ini
# discovery: `stats nodes` に答えるクライアントポート（どの node でもよい）。
discovery = flare-0.example:12121, flare-1.example:12121
max_batches = 1000            # repl_sync_wal 1 回の上限（必須の上限。1..100000）
max_response_bytes = 4194304  # 同（1024..67108864）
poll_interval_ms = 200        # 追いついているときの間隔
retry_initial_ms = 1000       # 失敗後のバックオフ（倍々、上限 retry_max_ms）
retry_max_ms = 30000
connect_timeout_ms = 3000
read_timeout_ms = 30000
reseed_min_interval_s = 60    # 同じ partition の snapshot の最小間隔
identity_wait_s = 180         # 継続 commit 前の後継（同じ epoch・別のコピー）を待つ秒数の下限（計画切替の drain は数十秒かかる。超えたら取り直し）
unprovable_limit = 3          # 証明できない応答が続く回数の上限（超えたら取り直し）
snapshot_bwlimit_kbps = 0     # 0 = source の既定
status_interval_s = 10
cluster_partitions = 2        # restore だけが使う: 復元先の新しいクラスタの partition 数（省略可、§9。follower は読み捨てる）
sync_writes = true            # 適用した group ごとに DB の WAL を fsync
block_cache_mb = 256
write_buffer_mb = 64
seed_concurrent_wal = auto    # auto | off: snapshot と WAL を同時に受ける（§5.1）。off = 従来の直列 seed。`seed-concurrent-wal` とも書ける
# seed_spool_max_bytes = 0    # WAL spool の上限（0 = 自動: min(空き - snapshot - 余裕, device の 25 %, 256 GiB)。tmpfs では MemAvailable・cgroup の 10 % まで）
# seed_spool_dir = /var/lib/flare-standby/spool   # spool を別の device に置く（絶対パス。既定は data_dir の中）
# seed_spool_max_lag_s = 120  # メモリにある batch が耐久にならないまま超えたら seed を止める（spool_disk_slow）
# seed_reader_max_bps = 67108864   # WAL reader の上限（0 = なし。snapshot と NIC を取り合わないため）

[partition 0]
data_dir = /var/lib/flare-standby/p0

[partition 1]
source = flare-3.example:12121   # 固定の master（discovery を使わない）
data_dir = /var/lib/flare-standby/p1
```

- 未知のキーはエラー（打ち間違いが既定値にならない）。partition ごとに絶対パスの `data_dir`、共有しない。`source` も `discovery` もない partition はエラー。
- **master の見つけ方**: `source` があればそれ。なければ `discovery` の各 endpoint に `stats nodes` を送り、`role=master` かつ `state=active` かつ `partition=N` の node が**ちょうど 1 つ**のときだけそれを使う（0 個か複数＝切替の途中は「今は分からない」で待つ）。node key（`host:port`）は follower から名前解決できる必要がある。master の取り違えは identity の検証が防ぐ（アドレスでは判断しない）。
- 接続の向きは follower → master の 12121 だけ。`node` などの管理コマンドは送らない。

## 3. 状態

data_dir の中:

| ファイル | 内容 |
|---|---|
| `flare.rocksdb/` | 自分の RocksDB（`flared --dump-checkpoint` で読める） |
| `STANDBY_STATE` | 耐久の記録: `phase`（`seeding` / `following`）、追っている source の `epoch` `incarnation` `master_id`、自分の copy の `local_incarnation`、`seed_seq`、`seed_count`。tmp＋fsync＋rename で原子的に書く。`end` 行のない・知らないキー・欠けたキーは信用しない（記録なしと同じ） |
| `STANDBY_STATUS` | 最新の状態の 1 行（§6） |
| `STANDBY_LATCH` | **初回 seed の latch**。最初の snapshot を頼む**前**に tmp＋fsync＋rename で書き、消さない。DB の外（data_dir の直下）。ファイルがあれば（壊れていても）「set」と読む |
| `STANDBY_PROVEN` | **seed が一度でも証明された記録**（`STANDBY_STATE` が `following` になった directory）。`_after_seed_proven` が、何かがそれに頼る前に tmp＋fsync＋rename で書き、消さない。DB の外。ファイルがあれば（壊れていても）「証明済み」と読む。latch は今の版が書く形式 2（`FLARE_STANDBY_LATCH 2`）で、この記録を持つことを示す |
| `STANDBY_HOLD` | HOLD_COPY の記録（reason・kind・開始時刻・止めた時の identity と cursor・source）。再起動しても hold のまま。読めないときも hold |
| `STANDBY_RESET_REQUEST` | ユーザーの初期化の要求（`flared --wal-standby-reset` が書く: partition・要求時刻・要求者・理由）。新しい copy が証明されるまで残る |
| `STANDBY_RESET_LOG` | 完了した初期化の記録（1 行ずつ追記: 要求者・理由・hold の reason と cursor・新しい cursor） |
| `STANDBY_METRICS` | Prometheus text 形式の指標（§8.2）。`metrics_dir` を設定するとそこにも `flare_standby_p<N>.prom` を書く |
| `.flare_restore_pending` | snapshot の swap の最中だけある（`swap_in_snapshot` の sentinel） |

**cursor は DB の中**にある（`__flare_repl_last_lsn`）。適用する変更と**同じ WriteBatch**に書かれる（`apply_wal_batches`）ので、再起動は cursor の続きから始まり、二重に当てることも欠番もない。cursor が進んだ分のデータは必ず入っていて、進んでいない分は入っていない（`test_cursor_survives_restart_and_resume_is_idempotent`）。

**DB を使ってよいのは `STANDBY_STATE` が `following` で、`STANDBY_STATUS` の `phase` が `seeding` / `reseed_wait` でないときだけ**。`seeding` の間の data_dir は「前のコピー」か「受信途中」で、継続も参照もしない。`hold` の間の copy は触られていない（`STANDBY_STATE` は `following` のまま）が、止めた理由が解決するまで使わない。ただし**最後の copy として復元（§9）には使える**（`following` と記録された copy だけ）。

## 4. fail closed のトリガー

follower は 1 回の slice ごとと、起動時・各ループの先頭で判定する。**止める**とはその応答から先を当てないこと（検証済みの前の部分は当たっている）。下の表の「取り直し」の行は、**初回 seed（§4.1）とその再起動後の再開（一度も seed が証明されていない directory）でなければ HOLD_COPY**（copy をそのまま保持して止まる）。判定の reason と、hold の kind（alert の分類、§8.2）は次のとおり。

| トリガー | 判定 | reason |
|---|---|---|
| 記録がない・信用できない | 取り直し | `no_state` |
| 前回の snapshot が証明されていない（`seeding`） | 取り直し | `interrupted_snapshot` |
| 記録が不完全 | 取り直し | `state_incomplete` |
| DB の epoch / master_id / 自分の incarnation が記録と違う、cursor が 0 か seed より前 | 取り直し | `local_epoch_changed` `local_master_id_changed` `local_copy_replaced` `local_identity_missing` `cursor_below_seed` |
| `lsn_purged`（source が cursor の位置をもう持たない） | 取り直し | `lsn_purged` |
| `lsn_ahead`（cursor が source より先） | 取り直し | `lsn_ahead` |
| CRC の不一致・CRC なし | 取り直し | `wire_fault:crc_mismatch` `wire_fault:crc_missing` |
| 欠番（gap） | 取り直し | `wire_fault:gap` |
| 重複（すでに当てた位置の batch） | 取り直し | `wire_fault:duplicate` |
| 重なり（直前の batch の途中から始まる） | 取り直し | `wire_fault:overlap` |
| 数や形が壊れた行、EPOCH 行が 2 回、EPOCH 行に incarnation / master_id がない | 取り直し | `wire_fault:malformed_lsn` ほか |
| EPOCH 行の incarnation / master_id が追っている copy と違う | 識別を読み直して F1 の判定へ | 下 |
| `epoch_mismatch` / `master_id_mismatch` / source が history を名乗れない | 同上 | 下 |
| 知らない応答（知らない `SERVER_ERROR`・知らない行・`apply_refused` など） | **当てずに** `unprovable_limit` 回まで再試行、超えたら取り直し | `unprovable_limit:…` |
| 接続できない・読み途中で切れた | 再試行（取り直しにしない。cursor の続きから） | `transport` |

「batch の連続」は follower の呼ぶ `op_repl_sync_wal` の strict mode が見る（`wal_standby::check_batch_sequence`）。最初の batch は cursor+1 を含む batch（cursor 以下から始まってよい。共通の apply 規則が適用済みの分を飛ばす）で、cursor+1 より先から始まれば gap、cursor 以下で終われば duplicate。次からは直前の batch の終わりのすぐ次から始まらなければならない。strict は follower だけが付ける（クラスタ内の follower の挙動は変えていない: `test_not_strict_keeps_the_in_cluster_behaviour`）。

**identity が変わったとき**は `stats` で source の識別（epoch・incarnation・master_id・epoch の reason）を読み直す。epoch が変わっていて reason が `continued` のときだけ、non-applying の probe `repl_continuation <自分の epoch>` で継続の記録（後継が継続 commit と同じ batch に書いたもの）を読み、F1 の `decide_chain`（`chain_continuation.h`）に渡す（`wal_standby::evidence_source`、実装は `probe_evidence_source`）。reason が `continued` でなければ probe はせず取り直し（`not_continued`）。probe を知らない旧 flared・記録なし・読めない記録は `no_evidence`。識別を読めないときは `unobservable` で `unprovable_limit` 回まで待ち、超えたら取り直し。epoch が同じで incarnation か master_id が違うとき（継続 commit 前の後継に繋いだとき、またはコピーが入れ替わったとき）も `same_epoch_other_copy` で待ち（何も当てない）、`unprovable_limit` 回に加えて `identity_wait_s` 秒（既定 180。計画切替では旧 master の drain が終わって後継が継続 commit するまで数十秒かかる）を超えたら取り直し。継続してよいのは、記録が完全で、follower の cursor が旧 master の最終 LSN にちょうど一致し、後継が追いついた印（caught_up）があり、S より上の最初の batch が S+1 から始まるときだけ（決定表と故障ごとの扱いは `docs/design-wal-standby-chain.md` §3・§8）。継続するときは 1 つの synced batch（epoch・master_id・cursor := S・follower 側の記録）で切り替え、続けて `STANDBY_STATE` を書き直す。途中で落ちても、DB の記録で証明できるときだけ state を追いつかせ、そうでなければ取り直し。`STANDBY_STATUS` の `continued_count` が増え、`snapshots` は増えない。

表の「取り直し」は**自動では行わない**。`reseed_min_interval_s` はユーザーの初期化や初回 seed の再試行の間隔（snapshot の連打で master を傷めない）。

| hold の kind | 含まれる reason | 意味 |
|---|---|---|
| `unplanned_failover` | `not_continued` `no_evidence` | 計画的でない切替（failover・再起動・作り直し）で epoch が変わり、継続の記録がない。**同じ CR のまま全 pod を空で作り直した master もここ**（cluster_id は同じ UID）。 |
| `planned_switch_not_continued` | `not_continued` `no_evidence` | 計画的な切替で旧 master の tail を最後まで読み（TAIL_END、コピーはちょうど S）、そのあと新 master の履歴が継続でなかった。failover ではない（コピーは S まで整っている）。原因の調べ方は `unplanned_failover` と同じ（後継だけで継続できない構成かを operator のログで見る）。 |
| `receipt_mismatch` | `receipt_incomplete` `binding_mismatch` `not_durable` `not_completed` `old_last_unknown` `behind_old_last` `ahead_of_old_last` `successor_not_caught_up` `gap` `overlap` `continue_refused:*` | 計画的な handover の receipt が完全でない・食い違う。 |
| `source_identity` | `same_epoch_other_copy` `unobservable` `follower_identity` `wait_limit:*` | source が名乗る identity が読めない・copy が入れ替わった。 |
| `cursor_unservable` | `lsn_purged` `lsn_ahead` | source が cursor の位置を持たない。 |
| `wire_fault` | `wire_fault:*` `unprovable_limit:*` | CRC・欠番・重複・知らない応答が続いた。 |
| `local_record` | `no_state` `interrupted_snapshot` `state_incomplete` `local_*` `cursor_below_seed` `request_not_allowed:*` `hold_record_unreadable` | 手元の記録・DB が証明できない（初回 seed の中断を含む）。 |

### 4.1 初回 seed の latch

「standby が空」は DB の大きさだけでは判定しない（空の DB は、全損の後・手で消した後・seed の途中でも見える）。DB の外の `STANDBY_LATCH` で区別する。

| latch | copy | 結果 |
|---|---|---|
| 無い | 空（cursor 0 かつ key 0） | **自動で初回 seed**（最初の snapshot を頼む前に latch を書く） |
| 無い | 空でない | HOLD（記録が無いのに copy がある） |
| ある（壊れていても） | 空でも空でなくても | HOLD。空は初回ではない |
| 無いが `STANDBY_STATE` が `seeding`/`following`（latch より前の版の directory） | — | latch を書いて set として扱う |

初回 seed が始まったら latch が立つ。**一度も seed が証明されていない directory**（`STANDBY_PROVEN` が無く、`STANDBY_STATE` が `following` になったことがない）では、中断（クラッシュ・再起動。帯域を変えるための再起動を含む）の後の取り直しの判定（`interrupted_snapshot` など）は HOLD にせず、**自動で seed をやり直す**（reason `first_seed_resume`、NOTICE で置き換えた判定を log する）。守る copy がまだ無いので、HOLD で守るものが無い。同じプロセスの中での再試行（source が busy・転送の失敗）も続ける。

**一度でも seed が証明された後は変わらない**: その後の取り直しの判定（再起動が後の取り直しの途中だった場合の `interrupted_snapshot` を含む）は、ユーザーの初期化が無い限り HOLD。次は HOLD のまま（fail closed）:

| directory の記録 | 扱い |
|---|---|
| 形式 2 の latch で `origin first_seed`（この directory 自身の初回 seed が書いた印）、`STANDBY_PROVEN` 無し（読めたうえで無い。ENOENT だけが「無い」）、`STANDBY_STATE` が `following` でない | 一度も証明されていない: 自動で再開 |
| `STANDBY_PROVEN` がある（壊れていても）／読めない（ENOENT 以外の失敗: EACCES・EIO など）／`STANDBY_STATE` が `following`（記録の直前のクラッシュ。起動時に記録を書く） | 証明済み: HOLD |
| 形式 1 の latch（この変更より前の版）／`origin backfill` の latch（state が先にあり、起動時に latch を補ったもの）／`origin` の無い・知らない latch／読めない latch／別 partition の latch | 不明: HOLD。古い版の directory が証明済みだったかを示すものが無く、安全と示せないので自動で再開しない（その directory の初回 seed の中断はユーザーの初期化で取り直す） |
| latch が無く `STANDBY_STATE` がある（latch より前の版、または latch を失った）。起動時に補った latch（`origin backfill`）も、後の再起動で同じ扱い | seed 済み: HOLD |

ユーザーの初期化（`STANDBY_RESET_REQUEST`）は耐久で、新しい copy が証明されるまで残るので、初期化の取り直しの途中の再起動は今まで通り `user_reset` で続く。

### 4.2 HOLD_COPY と初期化（取り直し）

hold の間 follower は: copy に触れない（DB を書かない・swap しない・staging を入れない）、何も当てない、`STANDBY_HOLD` に reason・kind・止めた時の epoch / master_id / cursor / source を耐久に書き、`STANDBY_STATUS` を `phase=hold hold=1 hold_reason=… hold_kind=…` にし、critical で log する（`HOLD_COPY (...)`）。master の接続は採用し続けるが使わない。再起動しても hold のまま。

**初期化はユーザーの明示操作だけ**:

```
flared --wal-standby-reset CONFIG_FILE PARTITION REASON [--force]
```

- partition 単位。REASON は必須（無いと終了コード 2。記録に残る）。
- hold していない partition は `--force` が無いと断る（終了コード 3）。copy を正常に追えているものを置き換える操作なので、意図して付ける。
- `STANDBY_RESET_REQUEST` を data_dir に書くだけ（follower が動いていても止まっていても、次の周回／起動で拾う）。follower は新しい snapshot を取って copy を置き換え、**証明できたら**要求と hold を消し、`STANDBY_RESET_LOG` に 1 行追記し、`reset_count` を増やす。途中で落ちても要求は残るので、再起動後にやり直す。
- 取り直しは master の現在の copy で置き換わる。置き換わる前の copy は残らない（退避の世代は持たない）。**先に、手元の copy でしか取り出せないものが無いか確かめる**（RUNBOOK の手順）。



## 5. snapshot の境界

1. master を見つけ、`stats` で識別（epoch・incarnation・master_id）を読む。読めなければ待つ。
2. 初めてなら `STANDBY_LATCH` を書き（§4.1）、続けて `STANDBY_STATE` を `seeding` で書く（**DB に触る前**。ここから証明されるまでは、再起動しても続けず、自動の取り直しもせず hold する）。
3. `repl_snapshot` を受け、`swap_in_snapshot` が検証・swap・完了印（cursor・epoch・incarnation）を 1 回の synced batch で書く。途中で落ちると sentinel が残り、次の open が半端な DB を捨てる。
4. swap の後、DB の epoch と master_id が 1. で読んだものと同じか、cursor が 0 でないか、もう一度 `stats` を読んで識別が 1. と同じか（snapshot の間に master が変わっていないか）を確かめる。1 つでも違えば受け入れない（記録は `seeding` のまま）。
5. 通ったら `STANDBY_STATE` を `following`（source の識別、自分の incarnation、seed_seq）で書く。

3. と 5. の間で落ちた場合は、記録が `seeding` のままなので次の起動で hold になる（latch が立っているので自動では seed しない。ユーザーの初期化を待つ。無駄だが安全）。ユーザーの初期化の seed も同じ境界で、5. の後に hold と要求を消す。

### 5.1 snapshot と WAL を同時に受ける（concurrent seed、docs/design-concurrent-seed.md）

snapshot の転送が長いと、master の WAL は転送の間に TTL・サイズ上限で消え、commit の直後の最初の `repl_sync_wal` が `lsn_purged` になる
（hold。12/17 の障害）。新しい master（`rocksdb-snapshot-attach-pin`）に対しては、standby は snapshot の**あいだに WAL も読んで** spool に置く。

1. standby は `repl_snapshot` に `seed <token>` を付けて申し出る。master が `SNAPSHOT <cp_seq> <master_id> <nfiles> seed <token> <total_bytes>` と答えたとき（これが能力）だけ
   WAL reader を始める。答えが無ければ（古い master）**従来の直列 seed**で、ログに `seed: master has no concurrent WAL` と出る。`seed_concurrent_wal = off` でも直列。
   master が `SERVER_ERROR busy space`（同時 seed の serve が入る空きがない）と断ったときは、その source（`master_id`・`epoch`）を記録し、**次の試行は token を付けない直列 seed**にする（pull・reverse dial とも。
   log `the concurrent seed is given up: the source has no room for it`、`seed_aborted=source_no_space`）。seed が proven になるか、source の `master_id`・`epoch` が変わると解除する。記録はプロセス内だけで、
   再起動後は一度だけ申し出る。単なる `busy` では今までどおり token を付けて待つ。
2. reader は `cp_seq` から WAL を読み、WAL archive の segment（`wal_archive`）として `<data_dir>/seed-spool-<attempt>/` に書く（16 MiB か 10 秒ごとに 1 segment、fsync）。
   pull では standby 自身の別の接続、reverse dial では **master が dial した制御接続**を使う（partition ごとの mutex で、1 回に 1 つの request/response。`stats` の probe は最大 1 slice 待つ）。
3. 最初の FILE が来た時点で**容量の事前確認**: `free ≥ total_bytes + spool_min + 余裕`（`spool_min = max(1 GiB, 2 × WAL 速度 × (転送見込み + 600 s))`）。足りなければ `no_space` で止める（何も書かない）。
4. reader が失敗したら（`seed_wal_lost`・`source_changed`・`source_retired`・`spool_disk_slow` など）、**転送中でも**その場で seed を止める。commit はされず、live の copy・cursor・`STANDBY_STATE` はそのまま。
5. 転送が済み、staging の識別（epoch・master_id）が reader のものと同じ（S4）で、最後の `stats` が最初と同じなら commit。**reader は動かしたまま**。同じ書き込み（`following`）で `STANDBY_STATE` に `spool <attempt>` が入る。
6. 以後 spool を live の copy に**replay**する（`apply_wal_batches`、cursor を耐久にしてから segment を消す）。reader の head との差が 4 MiB か 2 秒分になったら reader を止め、残りを replay し、`spool` の行を消して通常の follower に渡す
   （master には数秒前の位置だけを聞く）。status は `phase=following`・`seed_stage=spool-replay`・`spool_replay_bytes`。
7. commit の後 reader が終わっても（source が消えた・位置が purge された・切替）、耐久の segment までは適用し、そのあとは通常の follower が cursor から続けて判断する（`lsn_purged` なら従来どおり hold）。
   replay 自体の失敗（segment の CRC 不一致・gap・apply 拒否）は copy が検証済みの prefix までを持ったまま **HOLD_COPY**（理由 `seed_spool_replay:<reason>`、種類 `seed_spool_replay`）。

**再起動**: 記録に `spool <attempt>` があるまま再起動すると、その spool の耐久 segment を先に適用し（master が purge 済みでもよい）、reader を再開して追いつき、記録から `spool` を消して follower に渡す。
spool が無ければ cursor から follower が続ける。読めない segment は適用しない（CRC・識別・gap）。`spool` の行は書かれていないときは行ごと無い: 古い版が書いた `STANDBY_STATE` はそのまま読め、
following の standby を新しい版に**上げても取り直さない**（snapshot なし・hold なし。単体試験と E2E `wal-standby-upgrade`）。取り直し（seeding の中断）の始めに、記録が指さない `seed-spool-*` は全部消す。

**metrics / STATUS**（spool があるか、concurrent seed が 1 回でも終わったときだけ出る）: `spool_bytes`・`spool_full_seconds`（reader が満杯で聞かなかった時間）・`reader_lag_seconds`・`spool_replay_bytes`・`seed_aborted=<reason>:<n>,...`。
Prometheus: `flare_standby_seed_spool_bytes`、`flare_standby_seed_spool_full_seconds`、`flare_standby_seed_reader_lag_seconds`、`flare_standby_seed_spool_replay_bytes`、`flare_standby_seed_aborted_total{reason}`。
reason: `seam_gap` `seam_overlap` `crc_mismatch` `bad_batch` `source_changed` `epoch_mismatch` `source_without_identity` `wire_fault` `seed_wal_lost` `lsn_ahead` `seed_unknown` `source_retired` `source_lost` `unknown_reply`
`spool_io` `spool_disk_slow` `spool_dirty` `checkpoint_identity` `no_space` `source_no_space` `transfer_failed` `staged_verify` `commit_failed` `superseded`。

試験用の seam（環境変数。未設定なら何もしない）: `FLARE_TEST_SEED_SPOOL_SLOW_FILE`（spool の segment 書き込みごとに、ファイルの ms だけ待つ）、`FLARE_TEST_SEED_REPLAY_BARRIER_FILE`（ファイルがある間、replay を待つ）。

## 6. stats とログ

`status_interval_s` ごとに partition ごとに 1 行を `log_notice` し、同じ行を `data_dir/STANDBY_STATUS` に書く（tmp＋fsync＋rename）。

```
standby partition=0 phase=following source=h:12121 epoch=… incarnation=… master_id=… cursor=123456 source_latest=123470
  lag_lsn=14 lag_seconds=0 contact_age_seconds=0 snapshots=2 snapshot_bytes=104857600 snapshot_last_ms=4200
  snapshot_last_unix=… failclosed_count=1 failclosed_reason=lsn_purged failclosed_unix=… last_error=-
```

- `cursor` 適用済みの位置、`source_latest` 最後に応答が来たときの source の位置、`lag_lsn` はその差、`lag_seconds` は追いついていない時間（0＝追いついている）、`contact_age_seconds` は最後の応答からの時間（-1＝まだない）。
- `snapshots` `snapshot_bytes` `snapshot_last_ms` はこのプロセスが取った snapshot（bytes は取った後のコピーの大きさ）。
- `failclosed_*` は最後に止めた理由と時刻、回数。

- `hold` `hold_reason` `hold_kind` `hold_since_unix`: HOLD_COPY（§4.2）。`latch`: 初回 seed の latch があるか。`reset_pending` `reset_count` `reset_unix` `reset_reason`: ユーザーの初期化。
- `progress_age_seconds`: cursor が最後に進んでからの秒数（-1 = このプロセスではまだ）。`rpo_estimate_seconds`: copy が最後に source の位置に追いついていた（確認できた）時からの秒数（-1 = このプロセスではまだ）。LSN は時間ではないので、`lag_lsn` は補助、RPO の見積りはこちら。hold の間は接触が無いので伸び続ける。

`phase`: `starting` `seeding` `following` `retry` `reseed_wait` `hold` `stopped`。

**seed の進み具合**（行の最後に付く。seed が無いときは `seed_stage=none` と 0）:

```
… seed_stage=transfer seed_received_bytes=1048576000 seed_total_bytes=2097152000 seed_started_unix=1760000000
  seed_stage_started_unix=1760000000 seed_percent=50 seed_rate_mb_s=10.0 seed_eta_seconds=100
```

- `seed_stage`: seed の段階。`transfer`（checkpoint のファイルを staging へ受信している）→ `verify`（staging のコピーを開いて identity を確かめ、source をもう一度 probe する）→ `restore`（commit: staging のコピーを live にする）→ `count`（取り込んだコピーの curr_items の全件走査。大きなコピーでは数分かかる）→ `follow-catchup`（コピーは証明済み。WAL の続きを適用して source の位置に追いつくまで）→ `none`。短い段階（`verify` など）は status の書き出し間隔（`status_interval_s`）より短いと行には現れない。pull 方式（`mode = dial` でない）でも同じ段階（`restore` は swap）。
- `seed_received_bytes` / `seed_total_bytes`: 転送で受信した bytes（約 1 秒ごとに更新）と、snapshot の header に master が書いた checkpoint の大きさ（header に無い旧 master は 0 = 不明。`seed_percent` は -1、`seed_eta_seconds` も -1）。転送が失敗・中断したら 0 に戻り、`seed_stage` は `none`。
- `seed_started_unix` / `seed_stage_started_unix`: seed の開始と、いまの段階の開始（unix 秒）。
- `seed_percent`（整数 %）、`seed_rate_mb_s`（直近 60 秒の MB/s）、`seed_eta_seconds`（その速さで転送が終わるまでの秒。-1 = 不明）は人が読むための派生値で、`transfer` の間だけ入る。standby が見るのは送られてくる stream だけで、master の CRC の読み（何も送らない間）は見えないので、速さは CRC の停止を含む窓での stream の速さ、ETA は受信の残りだけから出した目安（master の残りの CRC の読みは含まない）。全体の進みは master の `checked + sent`（`2 × total` 中）を見る。metrics には出さない（Prometheus の `rate()` で出す。§8）。

`failclosed` の行はクラスタには見えない（node map にも promotion の候補にも replica repair の状態にもならない）。master 側から見えるのは `repl_sync_wal` / `repl_snapshot` / `stats` の接続だけ。

## 7. インストールと systemd

standby の host（Ubuntu 22.04 以降、amd64）には deb パッケージ `flare-standby` で入れる。rc の tag ごとに CI（`.github/workflows/standby-deb.yaml`）が作り、その tag の GitHub release に `.deb` と `.sha256` を付ける（tag `v0.1.0-rc81` → `flare-standby_0.1.0-rc81_amd64.deb`。パッケージの版は `0.1.0~rc81` で、ファイル名には `~` を使わない。GitHub は release の asset 名の `~` を `.` に変えるので、`.sha256` の中の名前と合わなくなるため）。

```
curl -fLO https://github.com/gree/flare/releases/download/v0.1.0-rc81/flare-standby_0.1.0-rc81_amd64.deb
curl -fLO https://github.com/gree/flare/releases/download/v0.1.0-rc81/flare-standby_0.1.0-rc81_amd64.deb.sha256
sha256sum -c flare-standby_0.1.0-rc81_amd64.deb.sha256
sudo apt install ./flare-standby_0.1.0-rc81_amd64.deb
sudo cp /usr/share/flare-standby/standby.conf.example /etc/flare-standby/standby.conf   # 編集する
sudo systemctl enable --now flare-standby
```

- 中身: `/usr/lib/flare-standby/flared`（glibc 以外を全部静的リンクした 1 バイナリ。RocksDB 8.9.1。`Dockerfile.flare-standby-jammy`）、`/usr/bin/flare-standby`（同じものへの link。`flare-standby --wal-standby-restore …` のように使える）、systemd unit、設定例、system user `flare-standby`。既存の kvs-flare（`/usr/bin/flared`）とは重ならない。
- 設定 `/etc/flare-standby/standby.conf` を置くまで unit は起動しない（`ConditionPathExists`）。状態は `/var/lib/flare-standby`（`StateDirectory`、user `flare-standby` の 0700）。それ以外の場所の `data_dir`（partition ごとに別の disk など）は `flare-standby` の所有にする。
- 更新は新しい `.deb` を `apt install` する（停止・再起動は systemd が行う。再起動は耐久 cursor の続きから）。削除（`apt remove`、purge も）でもデータと設定は消さない。
- partition ごとに process を分ける構成は §7.3。

unit の中身（`packaging/flare-standby/flare-standby.service`）:

```ini
[Service]
User=flare-standby
StateDirectory=flare-standby
ExecStart=/usr/lib/flare-standby/flared --wal-standby-follow /etc/flare-standby/standby.conf
Restart=on-failure
RestartSec=5
KillSignal=SIGTERM
TimeoutStopSec=60
```

停止中の snapshot は次のファイルの境で止まる（swap は始まらない）。再起動は耐久 cursor の続きから（`following` のまま止まっていたとき）か、取り直し（`seeding` のとき）。

### 5.2 concurrent seed の 2 つのスイッチ、混在版、巻き戻し（docs/design-concurrent-seed.md §8）

| master | receiver（standby） | 結果 |
|---|---|---|
| 古い | 古い | 従来どおり |
| 古い | 新しい | offer は無視され、**直列 seed**（`seed: master has no concurrent WAL`）。転送が WAL の寿命より長ければ従来どおり `lsn_purged` |
| 新しい | 古い | token が無いので master は**転送全体の pin** を持つ（従来どおり）。`flare_node_snapshot_serve_pin_seconds` が転送の長さになる |
| 新しい | 新しい | 同時受信（pin は attach window だけ） |

順序の制約は無い（どの組でも安全）。スイッチは 2 つ:

- **master 側** — CR `spec.rocksdb` / chart `cluster.rocksdb`（operator が `extra.conf` に書く。動的で pod は作り直されない）:
  `snapshotAttachPin`（`rocksdb-snapshot-attach-pin`、既定 true）、`snapshotServeSlotsInCluster` / `snapshotServeSlotsExternal`（`rocksdb-snapshot-serve-slots-in-cluster|external`、1..16、既定 1）、
  `seedAttachTimeoutMs`（`seed-attach-timeout-ms`、1..600000、既定 120000）。書かなければ行は出ない。**この key を知らない古い flared は未知の key を拒否する**ので、全 pod が新しい版になってから書く。
- **receiver 側** — standby の `standby.conf` の `seed_concurrent_wal = auto|off`（既定 auto。off = 直列 seed）。CR ではなく standby 自身の設定。
- **巻き戻し**: master の `snapshotAttachPin: false`（reload で効く。次の serve から全員が転送全体の pin に戻る）。standby 単位では `seed_concurrent_wal = off` にして再起動。どちらもデータは失わず、古い失敗（`lsn_purged`）に戻るだけ。

master の指標と警報（chart `monitoring.prometheusRule.concurrentSeed.enabled`）: `flare_node_snapshot_serve_pin_seconds`、`flare_node_snapshot_serve_slot_busy_total{class}`、`flare_node_seed_attach_timeout_total`。
receiver の指標は §5.1（`flare_standby_seed_spool_bytes`、`..._spool_full_seconds`、`..._reader_lag_seconds`、`..._aborted_total{reason}`）。理由の表と対処は docs/RUNBOOK.md の `standby-seed-spool` と `standby-seed-switches`。
kind E2E の混在版は `wal-standby-seed-old-master`（古い master × 新しい standby）と `wal-standby-seed-old-standby`（新しい master × 古い standby）。

### 7.1 standby を FlareCluster の CR で登録する

master が standby を受け付けるには、flared の `external-follower-peers`（standby の IPv4 アドレス、port なし、カンマ区切り）を設定する。operator が `extra.conf` を所有する cluster（CR に `spec.rocksdb` がある cluster。chart の既定は `maxTotalThreadQueue` などで該当）では、このファイルを手で書き換えても operator に上書きされる。**CR の `spec.externalFollower` に書く**。operator が `external-follower-*` の行を `extra.conf` に書き、全 pod に SIGHUP を送る。これらは動的な設定なので、変更で pod は作り直されない。

```yaml
apiVersion: flare.gree.net/v1alpha1
kind: FlareCluster
spec:
  externalFollower:
    peers: ["10.0.0.5", "10.0.1.7"]   # IPv4 のみ。port・CIDR・host 名は CRD が断る
    maxFollowers: 1                    # external-follower-max-followers（0 = 無制限、flared の既定は 1）
    snapshotBwlimitKbps: 51200         # external-follower-snapshot-bwlimit（KB/s、0 = 上乗せなし）
    # 任意:
    # walMaxBatches: 100               # external-follower-wal-max-batches（0 = 上限なし）
    # walMaxBytes: 1048576             # external-follower-wal-max-bytes（0 = 上限なし）
    # snapshotMaxConcurrent: 1         # external-follower-snapshot-max-concurrent（0 = 上乗せなし）
```

chart では同じ項目を `cluster.externalFollower`（`peers` は文字列のリスト）に書く。chart は IPv4 でない peer の render を失敗させる。既定は何も書かない（`extra.conf` に行を出さず、これまでと同じ動作）。

- 書いた項目だけが `extra.conf` の行になる（`peers` は `external-follower-peers = 10.0.0.5,10.0.1.7`）。範囲は flared と同じ（数値は 0 以上、`int` の範囲内）。CRD を通らない spec（古い CRD）でも、operator は検証に落ちたブロックを丸ごと無視し、`extra.conf` に書かない。
- **止めるときは `peers: []`**（行は `external-follower-peers = ` になり、flared は誰も受け付けない）。ブロックごと消すと行が無くなるだけで、flared の reload は「書かれていない key」を無視するため、動いている master のメモリ上の peers は残る（次の再起動で消える）。数値の上限も同じで、消しても元の値には戻らない。戻すときは値を書く。
- standby の host が増えたら `peers` に足す。master の `:9150/metrics` に、その peer の系列が（未接続でも）`ever_contacted 0` で出れば、flared が CR の値を受け取っている。警報（§8）は chart の `monitoring.prometheusRule.externalFollower.enabled=true` で入る。
- kind E2E は `wal-standby-caps`（T0 が `extra.conf` の行と per-peer 系列、T10 が CR の変更で pod が作り直されないこと）。

### 7.2 逆向きの接続（reverse dial）: master が standby へ接続する

standby が cluster の外にあり、cluster 内の DNS 名（node key）も pod の IP も知らないとき、`discovery` で master を探す方式（pull）は使えない。reverse dial は接続の向きだけを逆にする。**partition master の flared が、登録された standby の宛先へ TCP で接続し**、その接続の上で standby が今までどおり `repl_sync_wal` / `repl_snapshot` / `stats` / `repl_continuation` の**クライアント**になる。取り込み・検証・fail closed・取り直し・F1 の継続・restore は pull と同じコードで、master 側も受け付けた接続と同じ処理（上限・metrics・警報も同じ）で応える。k8s から standby への片方向の経路だけで成り立つ。認証と暗号化はない（12121 と同じくネットワークで守る）。

CR（`spec.externalFollower`）:

```yaml
spec:
  externalFollower:
    peers: ["192.0.2.10"]        # 既存: 許可と上限の対象（standby の送信元アドレス）
    dial:                         # 新規: master から接続する宛先（host は peers にも必要）
      - host: 192.0.2.10
        port: 12131
    dialIntervalSeconds: 5        # 切れた後の再接続の間隔（失敗は倍々、上限 60 秒）
```

operator は `extra.conf` に `external-follower-dial = 192.0.2.10:12131`、`external-follower-dial-interval-ms = 5000`、`external-follower-cluster-id = <この FlareCluster の UID>` を書く（動的、SIGHUP、pod は作り直されない）。`dial` の host が `peers` に無い spec は CRD と operator が断る（dial の接続も外部 follower として数え、上限・metrics・警報の対象にするため）。止めるときは `dial: []`（行は `external-follower-dial = ` になる）。ブロックごと消すと行が無くなり、flared の reload は dial の 3 つの key を「書かれていなければ dial なし」として扱うので、接続は止まる。

standby の設定（`mode = dial`）:

```ini
mode = dial                  # dial | pull（既定 pull）
listen = 0.0.0.0:12131       # IPv4 のみ（* は全て）
cluster_id = <FlareCluster の UID>   # 必須: 別の cluster の master を断る
allow_from = 10.0.0.0/8      # 必須: 受け付ける送信元（IPv4 の CIDR。認証ではなく、誤った相手を早く切るため）
commit_lock_timeout_ms = 30000       # 任意: snapshot の commit を待つ hello の上限
snapshot_connect_wait_ms = 30000     # 任意: 取り直しで master の snapshot 接続を待つ上限
retire_drain_timeout_ms = 30000      # 任意: 新しい master の hello を、旧 master の tail を読み切るまで保留する上限（1000..600000）
[partition 0]
data_dir = /data/flare-standby/p0
```

`mode = dial` では `discovery` と partition の `source` は使えない（設定の誤りとして起動を断る）。`listen` `cluster_id` `allow_from` は `mode = dial` の key で、pull では書けない。正しさは identity の検証（epoch・incarnation・master_id・cursor）だけで保証し、接続元では判断しない。

動き:
- **dial するのは、その時点で active な partition master の flared だけ。** 就任（map の適用）で dial を始める。CR から宛先を消した・別の partition の master になった・プロセスが止まるときは、接続と進行中の snapshot を閉じる。**計画的な切替の降格では制御接続を閉じず、retiring に入る**（次の「tail drain」）。
- 最初の 1 行（hello）: `repl_dial <partition> <cluster_id> <epoch> <incarnation> <master_id>`。standby は自分の設定にない partition・`cluster_id` の違い・`allow_from` の外を閉じる。採用したら `repl_dial_ok <session_gen>` を返す。**partition ごとの有効な制御接続は 1 本**。新しい hello は、同じ master の再接続も後継 master もそれまでの接続に取って代わる。standby が既に離れた identity の hello（降格に気づいていない旧 master の再接続）は採らず、今の接続を追い出さない。
- **snapshot の束縛:** 取り直しは `repl_snapshot_request <partition> <session_gen> <attempt_id>`（制御接続）で頼み、master が **2 本目の接続**を張って `repl_dial_snapshot <partition> <cluster_id> <epoch> <incarnation> <master_id> <session_gen> <attempt_id>` で始める。standby は、設定・今の session の identity・session_gen・今進行中の attempt が全部一致し、その attempt にまだ接続が付いていないときだけ受け取る（1 attempt に 1 本）。旧 master の遅れた snapshot、新しい hello の後に届いた snapshot、retry で重複した snapshot は受理時に弾かれる。
- **fencing（session の切替と swap の直列化）:** partition ごとの fencing lock と token `(session_gen, attempt_id)`。hello の採用は lock を取って token を進め、進行中の attempt を無効にする（その 1 箇所だけで行う）。swap は staging（lock なし。受信・検証・identity の確認・最終照合）と commit（lock の下: token の検査 → 未完了の印・ディレクトリの入れ替え・完了印と cursor と identity の synced batch・`STANDBY_STATE`）に分かれる。commit が先に始まっていれば hello の採用は commit の終わりまで待ち（`commit_lock_timeout_ms` を超えたらその接続を閉じる。master が再接続する）、hello が先なら commit は token の検査で何も変えずに抜ける。
- `STANDBY_STATUS` に `mode=dial last_hello_unix=… connected_from=…` が付く。

#### tail drain: 降格した旧 master が tail を standby に渡し切る

計画的な切替では、クラスタ内の後継は旧 master の最終 LSN S まで追いついてから昇格するが、standby はその待ちに入っていない（切替を外部ホストに依存させないため）。切替の時点で standby は S より少し手前（C < S）で、C+1..S は**旧 master の WAL にしかない**（新 master の WAL は S+1 から自分の番号で始まり、旧番号との対応はどこにも記録されていない）。F1 の継続は cursor == S を条件にするので、tail が渡らないと、master が動くたびに standby は継続できない（HOLD_COPY で止まる）。tail drain は、旧 master が持っている WAL をそのまま読ませる。

旧 master:
1. 降格（node map の適用。write 区間を排他で取った中）で、dial の制御接続を閉じずに **retiring** に入る。受け付け済みの書き込みはすべて WAL に入り、新しい書き込みは受けないので、**S はこの時点の最新 sequence で固定**される（`rocksdb_latest_sequence_number`）。S が読めなければ（storage がない）retiring に入らず、v3 どおり閉じる。
2. standby は同じ接続の `repl_sync_wal` で S まで読む。応答は S を超える batch を**送らない**（降格後にこの node が後継の書き込みを自分の番号で適用しても、S を超える分は含めない）、EPOCH 行の位置も S に丸める。応答が S までを覆ったら、END の前に **`TAIL_END <S>`** を送る（retiring の接続だけ。クラスタ内の follower には出ない）。
3. standby は S を**永続的に適用**（cursor が S ちょうど、WAL を sync）してから **`repl_retired_ack <S>`** を返す。旧 master は ACK（S と TAIL_END の後であること）を受けて閉じる。ACK の前に閉じた場合、standby の位置が S なら継続の判定へ、S 未満なら HOLD_COPY（取り直さない）。
4. retiring は、**最初に当たったもの**で終わる（`external_follower_retire.<standby>.*` の理由）:

   | 理由 | 条件 | 設定 |
   | --- | --- | --- |
   | `acked` | standby が S を永続適用して ACK した（唯一の正常な終わり） | |
   | `deadline` | 経過が上限を超えた | `external-follower-retire-drain-ms`（既定 30000、1000..600000） |
   | `pin_bytes` | pin が保持した WAL が、retiring 開始時より増えた量が上限を超えた | `external-follower-retire-pin-bytes`（既定 268435456、0 = 無制限） |
   | `lsn_gap` | 降格の時点で standby の位置が S から離れすぎている（standby が最後に要求した位置との差）。tail は渡さず閉じる | `external-follower-retire-max-lsn`（既定 2000000、0 = 無制限） |
   | `conn_error` | 接続が切れた・送信が終わらなかった（standby の死・読まない） | |
   | `other` | プロセスの停止（SIGTERM の drain の最初）・CR から宛先を消した・別の partition・位置が読めない・新しい retiring に置き換わった・rollback で解いた | |

   どれも上限に当たれば**tail を渡さずに閉じ**、standby は取り直さずに HOLD する（best effort）。pod が読み切り前に消える（preStop は standby を待たない、強制削除、node 障害）場合も同じ。
5. **切替・書き込み・preStop は retiring を待たない。** retiring は旧 master の中の別スレッドの接続で、handover の段の確認項目に入らない。送信は全て deadline 付き（残り時間で `set_write_deadline`／読みの deadline、上限では別スレッドが接続を shutdown する）。standby が読まない（TCP の窓が詰まる）場合も deadline で切る。WAL の保持（`disable_file_deletions` の pin）は retiring ごとに 1 つで、**全ての出口（ACK・接続エラー・上限・プロセス終了・rollback・新しい retiring・開始できなかったとき）で外す**。retiring 中の `repl_snapshot_request` は `retiring` で断る。

standby（`mode = dial`）:
- 別の master の hello（identity が違う）が来たとき、今の session が生きていて、読み切っておらず、取り直しの attempt が進行中でなければ、**`repl_dial_wait` を返して接続を保留**する（閉じない。新 master も別の接続を張らない）。今の session を TAIL_END まで読み、S を永続適用して ACK したら session を終え、保留中の hello を採用する（`repl_dial_ok <session_gen>`）。そのあと F1 の継続判定（cursor == S、receipt が完全）で継続するか HOLD する。
- 保留の上限は `retire_drain_timeout_ms`（既定 30000）。超えたら今の session を捨てて新しい hello を採用する（その後の判定は F1 の receipt。足りなければ HOLD_COPY）。保留の間に今の session が切れたら（旧 master の死）すぐ採用し、保留中の接続を新 master が閉じたら（rollback）捨てる。standby の停止では閉じる。
- 保留は fencing を変えない: 旧 session の適用は今の token の下で行い、新 hello の採用（token を進める）は ACK の後（または上限）。採用の後に届いた旧 session の書き込みは token 不一致で捨てる。旧 session を読み切る間、snapshot の commit は起きない（retiring の旧 master は snapshot を断り、新 session はまだ採用していない）。
- standby が「離れた」と記録する identity は、standby の copy がまだその履歴の上にあるときは拒否しない（rollback の後の旧 master の dial を採る）。

rollback（handover が V2 の前に取り消されて、旧 master が再び master になる）: retiring は handover の識別（降格した map の version と、その時の WAL pin の hid）に束縛する。再び master になった map が**同じ履歴で、別の hid ではなく、降格した map より新しい**ときだけ retiring を解く（別の handover・古い map・別の履歴の map は retiring を変えない）。
- tail の開始前: 何もしない（retiring に入っていない）。
- tail の途中・TAIL_END の後で ACK の前: retiring を解き、同じ接続で通常の follow に戻る（S は未固定のまま。standby の ACK は `not_retiring` で断られ、standby は同じ session を続ける。保留中の新 hello は、新 master が master でなくなって閉じる）。
- ACK の後: 旧 master は閉じ、再び master になれば同じ identity で dial し直す。standby は同じ identity（決定表 5）を S から続ける。保留していた hello は新 master が閉じて捨てる。
- 新 hello を採用した後: 新 master は継続の commit をしていないので、standby は新 master の識別で待ち（決定表 3）になり何も適用しない。旧 master が dial し直せば、同じ identity で続ける。

観測:
- master（旧 master も。master でなくても出る）: `flare_node_external_follower_retiring{follower}`（retiring の間 1）、`…_retire_started_total`、`…_retire_acked_total`、`…_retire_deadline_total`、`…_retire_pin_bytes_total`、`…_retire_lsn_gap_total`、`…_retire_conn_error_total`、`…_retire_other_total`、**`…_retire_limit_exceeded_total`**（deadline + pin_bytes + lsn_gap: 上限に当たって tail を渡せなかった数）、`…_retire_last_ms`（最後の retiring の所要 ms）。警報 **`FlareExternalFollowerRetireLimit`**（critical、`eventWindow` の間に `limit_exceeded` が増えた。master 条件なし）。
- standby: `STANDBY_STATUS`（dial のとき）に `retire_drained` `retire_drained_unix` `retire_last_s` `retire_holds` `retire_hold_timeouts` `retire_holding`、`STANDBY_METRICS` に `flare_standby_retire_drained_total` `…_retire_holds_total` `…_retire_hold_timeouts_total` `…_retire_holding`。log: `reverse dial: partition N: the hello from … is held until the old master's tail is read` / `the old master's tail is read to S=… and applied durably` / `the old master's tail was not read to its end within … ms`（保留の上限）。旧 master の log: `demoted — retiring: …` / `retired — the standby has S=… durably` / `retiring ended without the standby's ack (…)`。

kind E2E: `wal-standby-dial` T2（負荷あり、継続 1・取り直し 0・`retire_drained` +1）、`wal-standby-retire`（R0 基準の切替、R1 standby の遮断、R2 standby の SIGKILL、R3 旧 master の強制削除）、`wal-standby-dial-roll-p1/-p2`・`wal-standby-dial-cordon-p2`（継続・tail drain・HOLD の数を報告し、**HOLD 0・取り直し 0** を判定）。

metrics（master、dial の宛先だけ）: `flare_node_external_follower_dial_connected{follower}`（採用されている間 1）、`flare_node_external_follower_dial_failures_total{follower}`（採用に至らなかった dial）。それ以外の per-peer の metrics と警報は pull と同じで、`follower` ラベルは dial の宛先。dial が張れないときは要求が来ないので `FlareExternalFollowerNeverContacted` / `NoContact` が覆う。

kind E2E: `wal-standby-dial`（`flare_operator/FlareOperator/E2E/Tests/WalStandbyDial.lean`）。standby の pod は cluster の DNS も headless Service も持たない。テスト用の seam（本番では設定しない）: master の `FLARE_TEST_DIAL_CLOSE_DELAY_FILE`・`FLARE_TEST_DIAL_SNAPSHOT_DELAY_FILE`・`FLARE_TEST_DIAL_SNAPSHOT_DUP`、standby の `FLARE_TEST_STANDBY_COMMIT_BARRIER_FILE`（1 語目が `before_lock` か `in_lock` の間、commit をその点で止める）。

### 7.3 partition ごとに process を分ける（disk 性能が足りないとき）

1 つの process は全 partition を 1 つずつの RocksDB に書く。1 つの disk（や 1 つの process の CPU）が全 partition の書き込みに足りないときは、**partition ごとに process を分け、`data_dir` を別の disk に置く**。disk を分けるだけなら 1 つの process のまま `[partition N]` の `data_dir` を別の disk に置けばよく、process まで分けるのは、1 つの process が追いつかないとき（apply と fsync が 1 つの process に集まる）である。

**disk の配置**（例: 2 partition、2 つの disk を `/mnt/disk0` `/mnt/disk1` に mount）:

| 何 | どこ |
| --- | --- |
| partition 0 の copy（RocksDB と `STANDBY_*`） | `/mnt/disk0/flare-standby/p0`（process 0 の `data_dir`） |
| partition 1 の copy | `/mnt/disk1/flare-standby/p1`（process 1 の `data_dir`） |
| 設定 | `/etc/flare-standby/0.conf` `/etc/flare-standby/1.conf`（process ごとに 1 つ） |

- `data_dir` は process ごとに別のディレクトリで、**別の process の `data_dir` を共有しない**（RocksDB の LOCK で後から起動した方が止まる）。ディレクトリは `flare-standby` user の所有にする（`sudo install -d -o flare-standby -g flare-standby -m 0700 /mnt/disk0/flare-standby/p0`）。`STANDBY_STATE` `STANDBY_LATCH` `STANDBY_HOLD` なども `data_dir` の中なので、process ごとに独立している。
- 設定ファイルには **その process が追う partition の `[partition N]` だけ**を書く。他の key（`discovery` や `mode = dial` と `listen` など）は process ごとに書く。`mode = dial` のときは `listen` の port を **process ごとに変える**（例: 12131 と 12132）。`metrics_dir` を共有してもよい（`flare_standby_p<N>.prom` は partition 番号で別のファイル）。
- 復元（§9）は各設定ファイルに `cluster_partitions = <新しいクラスタの partition 数>` を書いておけば、process ごとの設定から partition ごとに実行できる。

**systemd の template unit** `flare-standby@N.service`（`packaging/flare-standby/flare-standby@.service`。deb が入れる）。`N` は設定ファイルの名前で、partition 番号に合わせる:

```ini
[Unit]
ConditionPathExists=/etc/flare-standby/%i.conf

[Service]
User=flare-standby
StateDirectory=flare-standby
ExecStart=/usr/lib/flare-standby/flared --wal-standby-follow /etc/flare-standby/%i.conf
Restart=on-failure
```

```
sudo systemctl disable --now flare-standby        # 1 つの process の構成から移るとき。data_dir は消えない
sudo systemctl enable --now flare-standby@0 flare-standby@1
journalctl -u flare-standby@1
```

`flare-standby.service`（`standby.conf` を読む 1 process 構成）はそのまま使える。同じ `data_dir` を `flare-standby` と `flare-standby@N` の両方が開かないこと（1 つの partition を 2 つの process が追うことになる）。

**master 側の記録・上限・metrics は process ごとに分かれる**。reverse dial（§7.2）では master は宛先（`host:port`）ごとに記録する。`external-follower-dial` に process の数だけ宛先を書く（`192.0.2.10:12131,192.0.2.10:12132`。CR は `dial` に host と port を並べる。`peers` は host のまま）。

- 宛先ごとに、記録（`stats` の `external_follower.<host:port>.*`）・metrics のラベル `follower="192.0.2.10:12131"`・`external-follower-max-followers` の枠・tail drain の記録（`external_follower_retire.<host:port>.*`）が別になる。同じ host の 2 つの process は 2 つの follower として数える（`max-followers` はその分だけ要る）。pull（standby から接続）の peer は今までどおりアドレスで数える（port は standby の送信元で毎回違うため）。
- **master は自分の partition を追わない process にも接続する**（`dial` は全宛先に張る）。その process は hello に `repl_dial_refused unknown_partition` と答えて接続を閉じる。master はそれを standby の失敗とは数えず（`dial_failures` を増やさない）、その宛先の系列を**その master からは出さない**（追っていない process が「一度も接触しない follower」として `FlareExternalFollowerNeverContacted` を出さないため）。再接続は dial の間隔（失敗は倍々、上限 60 秒）で続き、master の就任（切替・再起動）のたびにもう一度確かめる。process が止まっている（接続できない）ときは今までどおり `dial_failures` が増え、追うはずの partition の master には `ever_contacted 0` の系列が残って警報になる。
- 1 つの process の構成（1 つの宛先が全 partition を追う）は変わらない。変わるのは、dial の宛先の系列のラベルと `stats` のキーが `192.0.2.10` から `192.0.2.10:12131` になることだけ（dial の宛先だけ。pull の peer は変わらない）。ラベルで集計している dashboard は `follower` の値を読み替える。警報の式は `follower` のラベルを値で指定していないので変更は要らない。

## 8. 監視と警報

### 8.1 master 側

外部 follower の状態は **master の flared が持つ記録だけ**から見る。operator は follower に接続しない。follower 側（EC2 など）の再起動は、その host の service manager（systemd の `Restart=` など）か watchdog の仕事で、警報は人に知らせるだけ。

#### metrics

master の `:9150/metrics`（`stats` の `external_follower.<peer>.*` の写し）。**per-peer の系列は「いま partition master である node」だけが出す**。replica と、降格した旧 master は出さない（stats の `external_follower.<peer>.*` も同じ）。master かどうかは node 単位の gauge `flare_node_external_follower_master`（0/1）で分かる。ラベルは `partition`（この node の partition。不明なら `-1`）と `follower`（pull の follower はアドレス、reverse dial の宛先は `host:port`。§7.3）。`external-follower-peers` に書いた peer だけが記録されるので、系列の数は `peers の数 × 指標数` で上から決まる（同時に有効なのは `external-follower-max-followers` まで。無接続になった peer の系列は master の再起動まで残る）。**master になった node は、設定した peer の系列を、一度も接続していなくても全員分出す**（未接続は `ever_contacted` が 0）。外部 follower を設定していない node には出ない。

| metric | 種類 | 意味 |
| --- | --- | --- |
| `flare_node_external_follower_master` | gauge | この node がいま partition master なら 1、そうでなければ 0（node 単位、ラベルなし）。per-peer の系列と警報は 1 の node に限る |
| `flare_node_external_follower_snapshot_active` | gauge | 外部 follower に snapshot を送っている最中なら 1（node 単位） |
| `flare_node_external_followers` | gauge | 出している外部 follower の数（master なら `external-follower-peers` に設定した peer 全員。未接続も含む。master でなければ 0） |
| `flare_node_external_follower_cursor_lsn` | gauge | follower が最後に要求した位置（適用済みの位置） |
| `flare_node_external_follower_source_lsn` | gauge | そのとき master が持っていた最新の位置 |
| `flare_node_external_follower_lag_lsn` | gauge | `source_lsn - cursor_lsn`（LSN 単位）。就任時に `cursor_lsn`・`source_lsn` とも 0 に戻すので、この任期に follower が要求するまでは 0（前の任期の遅れは出さない） |
| `flare_node_external_follower_last_contact_age_seconds` | gauge | 最後の接触（`repl_sync_wal`、snapshot の開始と終了）からの秒数。**この master 任期中に一度も来ていない peer は、就任（master になった時刻）からの秒数**（0 ではない）。**snapshot を送っている間は 0**。就任や flared の再起動で、接続済みだった peer もここから数え直す |
| `flare_node_external_follower_ever_contacted` | gauge | この master 任期中（就任後）に一度でも接触（snapshot の開始を含む）したら 1、まだなら 0 |
| `flare_node_external_follower_wal_requests_total` | counter | `repl_sync_wal` の要求数 |
| `flare_node_external_follower_wal_refused_total` | counter | `external-follower-max-followers` で断った数 |
| `flare_node_external_follower_lsn_purged_total` | counter | `lsn_purged` を返した数（master の WAL から外れた） |
| `flare_node_external_follower_snapshots_total` / `_failed_total` / `_refused_total` | counter | snapshot の完了・失敗・断った数 |
| `flare_node_external_follower_snapshot_bytes_total` / `_seconds_total` | counter | 送った bytes と所要秒の合計 |
| `flare_node_external_follower_snapshot_last_seconds` | gauge | 最後の snapshot の所要秒 |
| `flare_node_external_follower_snapshot_sent_bytes` | gauge | **いま送っている snapshot** がこれまでに送った bytes（約 1 秒ごとに更新）。送っていなければ 0。転送ごとに 0 から始まり、終わると 0 に戻る（`_snapshot_bytes_total` は終わったときに加わるだけで、意味は変わらない） |
| `flare_node_external_follower_snapshot_checked_bytes` | gauge | **いま送っている snapshot** の CRC の読み（file ごとに送る前に全体を 1 回読む。何も送らない）がこれまでに読んだ bytes（約 1 秒ごとに更新）。`_sent_bytes` は CRC の読みの間は動かない。serve は各 file を 2 回読む（CRC → 送信、同じ帯域の上限）ので、仕事量は `checked + sent`、全体は `2 × total`。転送ごとに 0 から始まり、終わると 0 に戻る |
| `flare_node_external_follower_snapshot_total_bytes` | gauge | いま送っている snapshot（checkpoint）の大きさ（offer の時点で分かる値。送っていなければ 0） |
| `flare_node_external_follower_snapshot_started_seconds` | gauge | いま送っている snapshot の開始時刻（unix 秒。送っていなければ 0） |
| `flare_node_external_follower_dial_connected` | gauge | reverse dial（§7.2）の宛先だけ。standby が接続を採用している間 1 |
| `flare_node_external_follower_dial_failures_total` | counter | reverse dial の宛先だけ。採用に至らなかった dial（接続できない・standby が採らない） |
| `flare_node_external_follower_retiring` / `_retire_*_total` / `_retire_last_ms` | gauge / counter | tail drain（§7.2）。**降格した旧 master も出す**（上の「master だけ」の例外。ラベルは `follower` のみ）。`_retire_limit_exceeded_total` は上限（時間・pin した WAL・LSN 差）で tail を渡せなかった数 |

**RPO** は、source（master）の最新の位置から follower の適用済みの位置を引いたもの、つまり `flare_node_external_follower_lag_lsn` そのもの（最後に要求が来た時点の値。無接続の間は `last_contact_age_seconds` だけ古くなるので、両方を見る）。LSN は WAL の通し番号で、byte ではない。

#### 警報

chart の `PrometheusRule` に入る。既定では出ない。外部 follower を設定した（master が `external-follower-peers` で起動する）cluster だけ `monitoring.prometheusRule.externalFollower.enabled=true` にする（`monitoring.prometheusRule.enabled` も必要）。全ての警報は `flare_node_external_follower_master == 1`（`and ignoring(partition, follower)`）で現在 master の node に限るので、replica や降格した旧 master からは鳴らない。しきい値は同じ `externalFollower` の下（`lagLsn` `lagFor` `noContactSeconds` `noContactFor` `neverContactedSeconds` `neverContactedFor` `eventWindow`）。

| 警報 | 条件 | 対処 |
| --- | --- | --- |
| `FlareExternalFollowerLagging` | この任期に接触した follower（`ever_contacted == 1`）の lag が `lagLsn` を `lagFor` の間超え続ける | follower が遅い（帯域・disk・apply）。follower 側の `STANDBY_STATUS` の `lag_seconds` と `last_error` を見る。遅れが WAL の保持を超えると `lsn_purged`（下記）になる |
| `FlareExternalFollowerNoContact` | 一度は接続した follower が、最後の接続から `noContactSeconds` を超えて `noContactFor` 続く | follower が止まった・経路が切れた。follower の host で service manager の状態と log を確認し再起動する（`Restart=on-failure` なら通常は自動で戻る）。master 側では何もしない |
| `FlareExternalFollowerNeverContacted` | 設定した peer が、master の就任から `neverContactedSeconds` を超えても一度も接触せず（snapshot を送っている間は接触扱い）、`neverContactedFor` 続く（`ever_contacted == 0`） | 初回から follower が起動していない・経路が違う・peers のアドレスが違う。master の就任（切替・再起動）直後に follower がまだ戻っていないときも出る（`neverContactedSeconds` が猶予）。follower の host の service manager と log、`external-follower-peers` のアドレスを確認する |
| `FlareExternalFollowerReseeded` | `eventWindow` の間に snapshot の完了が増えた | 取り直し（re-seed）。**自動**で、手動の操作は要らない。頻発するなら master の切替か遅れが続いている |
| `FlareExternalFollowerLsnPurged` | `eventWindow` の間に `lsn_purged` が増えた | follower が master の保持する WAL より遅れた。follower は fail closed で止まり、自分で取り直す。繰り返すなら遅れの原因を直す |
| `FlareExternalFollowerRefused` | `eventWindow` の間に `wal_refused` が増えた | `external-follower-max-followers` を超える peer がつないだ。想定外の follower なら peers の設定を、想定内なら上限を見直す |
| `FlareExternalFollowerRetireLimit`（critical） | `eventWindow` の間に `retire_limit_exceeded` が増えた（master 条件なし: 出すのは降格した旧 master） | 計画的な切替で、旧 master が tail を standby に渡し切れなかった（30 秒・pin した WAL・LSN 差のどれかの上限）。standby は継続できず HOLD する（`FlareStandbyHoldCopy`）。standby の遅れ・経路・停止を直し、RUNBOOK の standby-hold の手順でユーザーが初期化する |

注意:
- master が替わる・再起動すると、新しい master の未接触の時計は就任時刻から 0 で始まる（長く動いた replica が昇格しても、すぐには鳴らない）。counter は node ごとなので、新しい master の系列として現れる（`increase` は系列の出現・再起動を扱える）。降格した旧 master の系列は消える。取り直しは新しい master から再び起きる。
- snapshot を送っている間（10 分を超えても）は接触扱いで、`last_contact_age_seconds` は 0、`ever_contacted` は 1。終了後は終了時刻から数える。
- 一度も接続していない follower も master なら系列は出る（`ever_contacted` 0、age は就任から）。`NoContact` は一度接続した follower の停止、`NeverContacted` は未接続を受け持つので、同じ停止で二重には鳴らない。
- master の flared が再起動すると記録は空から作り直され（就任として扱う）、設定した peer 全員が `ever_contacted` 0 に戻る。follower が再接続するまで古い「正常」な値は残らず、`neverContactedSeconds` を過ぎても戻らなければ `NeverContacted` になる。
- follower の停止が前提の保守では、警報を silence する。

### 8.2 standby 側（hold・RPO）

standby は自分の port を持たないので、指標は **`STANDBY_METRICS`**（`status_interval_s` ごと、各 data_dir）と、設定 `metrics_dir = /var/lib/node_exporter/textfile` の `flare_standby_p<N>.prom` に Prometheus text 形式で書く。host の node_exporter（`--collector.textfile.directory`）か同等の agent が読む。standby の host の指標は master 側の `flare_node_external_follower_*` とは別の系列で、partition ごとに `partition` ラベルが付く。

| metric | 意味 |
|---|---|
| `flare_standby_hold` | HOLD_COPY の間 1 |
| `flare_standby_hold_seconds` | hold が始まってからの秒数（hold でなければ 0） |
| `flare_standby_hold_info{kind,reason}` | hold の間だけ出る（値 1）。`kind` は §4 の分類 |
| `flare_standby_latch` | 初回 seed の latch が立っていれば 1 |
| `flare_standby_reset_pending` / `flare_standby_resets_total` | ユーザーの初期化が未完了なら 1 / このプロセスで完了した数 |
| `flare_standby_cursor_lsn` `_source_lsn` `_lag_lsn` | 適用済みの位置・最後の接触の時の source の位置・その差（LSN。時間ではない） |
| `flare_standby_last_contact_age_seconds` | 最後の応答からの秒数（-1 = まだ無い） |
| `flare_standby_last_progress_age_seconds` | cursor が最後に進んでからの秒数（-1 = このプロセスではまだ） |
| `flare_standby_rpo_estimate_seconds` | **RPO の推定**: copy が最後に source の位置にいたことが確認できてからの秒数（-1 = このプロセスではまだ） |
| `flare_standby_snapshots_total` `_continued_total` `_failclosed_total` | snapshot・継続・止めた回数 |
| `flare_standby_seed_received_bytes` / `_seed_total_bytes` | seed の転送で受信した bytes / snapshot の大きさ（header に無ければ 0）。seed が無いとき 0 |
| `flare_standby_seed_started_seconds` / `_seed_stage_started_seconds` | seed の開始 / いまの段階の開始（unix 秒、0 = なし） |
| `flare_standby_seed_stage{stage}` | 段階ごとに 0/1（`none` `transfer` `verify` `restore` `count` `follow-catchup`）。いまの段階だけ 1 |

chart の PrometheusRule は master 側の指標だけを扱い、standby の host の指標は chart の対象外なので、**standby の host の Prometheus 用の例**を示す（しきい値は実負荷の heartbeat と許容 RPO から決める。ここは例）。

```yaml
groups:
  - name: flare-standby
    rules:
      # copy が止まっている（取り直しはユーザーの初期化だけ）: 単発でも即時
      - alert: FlareStandbyHoldCopy
        expr: flare_standby_hold == 1
        for: 0m
        labels: {severity: critical}
        annotations:
          summary: "standby partition {{ $labels.partition }} is held (copy kept, nothing applied)"
          runbook: docs/RUNBOOK.md#standby-hold
      # receipt の不整合 / 計画外 failover / 空・別系統の master は hold の kind で分けて知らせる
      - alert: FlareStandbyReceiptMismatch
        expr: flare_standby_hold_info{kind="receipt_mismatch"} == 1
        for: 0m
        labels: {severity: critical}
        annotations: {summary: "standby partition {{ $labels.partition }}: a planned handover's receipt is not complete ({{ $labels.reason }})"}
      - alert: FlareStandbyUnplannedFailover
        expr: flare_standby_hold_info{kind=~"unplanned_failover|planned_switch_not_continued|source_identity"} == 1
        for: 0m
        labels: {severity: critical}
        annotations: {summary: "standby partition {{ $labels.partition }}: the source changed without a continuation ({{ $labels.reason }})"}
      # 初期化が終わらない
      - alert: FlareStandbyResetStuck
        expr: flare_standby_reset_pending == 1
        for: 30m
        labels: {severity: critical}
      # 予期しない source の消失: 接触が途絶えて RPO 予算（ここでは 10 分）を超えた
      - alert: FlareStandbySourceGone
        expr: flare_standby_last_contact_age_seconds > 600
        for: 1m
        labels: {severity: critical}
      - alert: FlareStandbyRpoBudgetExceeded
        expr: flare_standby_rpo_estimate_seconds > 600
        for: 1m
        labels: {severity: critical}
      # 通常の遅れ: RPO 予算の半分で warning（LSN の差は時間ではないので補助）
      - alert: FlareStandbyLagging
        expr: flare_standby_rpo_estimate_seconds > 300
        for: 5m
        labels: {severity: warning}
      - alert: FlareStandbyNoProgress
        expr: flare_standby_lag_lsn > 0 and flare_standby_last_progress_age_seconds > 300
        for: 5m
        labels: {severity: warning}
```

hold は復旧（ユーザーの初期化で新しい copy が証明される）すると `flare_standby_hold` が 0 に戻り、自動で解消する。v4（旧 master の tail 渡し切り）の drain 上限超過は、その実装で `hold_info{kind="receipt_mismatch"}` に入る（別 Issue）。

## 9. Restore from the standby（F4）

元のクラスタのどの copy も失われたとき、standby の data_dir から**新しい** operator 管理のクラスタを作り直す。standby の中身は「follower が適用した位置（`STANDBY_STATUS` の `cursor`）まで」で、それより後に元のクラスタが ACK した書き込みは入っていない（非同期の複製）。

### 9.1 方式の比較と選択

| 方式 | 内容 | 判断 |
|---|---|---|
| **A. 単発の push（採用）** `flared --wal-standby-restore` | follower を止めた data_dir を開き、新クラスタの client ポートへ既存の `repl_snapshot_push` の client 側をそのまま走らせる | 新クラスタ側は既存の受け口（master への REDIRECT、fresh 判定、検証、swap、replica への fan-out）だけを使う。新しい wire も operator の変更もない。standby の DB は読むだけ（checkpoint を作って消す）。partition ごとに再実行できる |
| B. standby の data_dir で通常の flared を起動 | node map のある flared として push の source にする | 新クラスタの node でも何でもない flared に cluster の identity・node map・`cluster-replication` の設定を持たせることになる。standby の DB の上でサーバが書き込める状態になる。不採用 |
| C. ファイルを PVC に戻す（backupBootstrap / restore hook） | EBS の snapshot や data_dir を各 pod の PVC に置く | 全 replica に手でコピーする必要があり、履歴の採用（`plan-restore-adoption.md`）の承認も要る。push は master に 1 回送れば replica へ fan-out される。A が使えないときの代替 |

A で足りなかったのは「follower の per-partition な data_dir から push を始める口」だけだった（push の client は `storage` と接続だけを必要とし、cluster を使わない）。これを `flared --wal-standby-restore` として追加した（`wal_standby::main_restore`、規則は `check_restore` / `validate_restore_partitions`）。

### 9.2 手順

1. **follower を止める**（`sudo systemctl stop flare-standby`）。止まらないうちは RocksDB の LOCK で open が失敗し（終了コード 4）、push は始まらない。`STANDBY_STATUS` の最後の `cursor` を控える（この位置までが復元できる範囲）。
2. **新しいクラスタを作る**。partition 数は standby の `[partition N]` の数に**一致**させる（N は 0..n-1。push は partition N を新クラスタの partition N へ送る）。**一部の partition だけをこの host から復元するとき**（partition ごとに process や host を分けた構成、§7.3）は、設定に `cluster_partitions = <新しいクラスタの partition 数>` を書く。`[partition N]` は 0..cluster_partitions-1 の中のどの部分集合でもよく、残りの partition は別の host（別の設定）から同じ手順で復元する。書かないときは今までどおり 0..n-1 が全部そろっていなければならない（欠けていれば exit 2、メッセージが `cluster_partitions` を示す）。`cluster_partitions` が新クラスタの partition 数と違えば宛先が `partition_count_mismatch` で断り、何も push されない（Phase 1 の dry-run で分かる）。replica 数は自由。`spec.clusterReplication.enabled` は `false` のまま。`flare.gree.net/first-build-approved=<新しい FlareCluster の UID>` を付ける（[RUNBOOK](RUNBOOK.md#node-map-lost) の初回構築の承認）。全 partition に Active な master ができ、`curr_items` が 0 であるのを待つ。
3. **push する**。新クラスタの client ポートに届く host から:
   ```
   sudo -u flare-standby flare-standby --wal-standby-restore /etc/flare-standby/standby.conf flare-0.new.example:12121
   ```
   設定は follower と同じファイル（`data_dir` と partition 番号だけを使う）。どの node でもよい（master でなければ REDIRECT を追う）。まず Phase 1 で**選んだ全 partition を検査し、1 つでも不可なら何も push せずに終わる**: 記録（state file）と swap の sentinel、**実 DB を開いて**記録と照合（epoch / master_id / incarnation / cursor）、さらに**宛先の各 partition の master の `curr_items` が 0** であること（`stats nodes` で master を探し `stats` を読む）。DB は Phase 2 まで開いたまま（検査した identity をそのまま push する）。全部合格してから Phase 2 で 1 つずつ push し、標準出力に 1 行ずつ出す:
   ```
   restore partition=0 result=pushed cursor=123456 epoch=… master_id=… destination=…:12121
   ```
   push するのは follower が `following` と記録した copy だけ。`seeding` の途中・記録なし・記録と食い違う copy・swap の途中（`.flare_restore_pending`）は終了コード 3 で、何も送らない。
   終了コード: 0 全 partition を push、2 設定・引数、3 copy が使えない、4 DB を開けない、5 push が失敗（宛先が断った・転送が失敗。一部の partition は push 済みのことがある）、6 宛先が到達できない・空の新クラスタでない（何も push していない）。
4. **確かめる**。各 master の `stats` の `curr_items` が standby の copy（`flared --dump-checkpoint <data_dir>/flare.rocksdb` の key 数）と一致、replica も同じ数、standby の dump と新クラスタの `dump`（key と value）が一致。新クラスタへの set が成功し replica に複製される。
5. **client を切り替える**。切替の後に元のクラスタが戻らないようにしてから（戻ると 2 つの履歴ができる）、接続先を新クラスタへ。
6. standby を新クラスタの standby にしたいときは、古い data_dir を（全ファイルごと: `STANDBY_LATCH` も）捨て、`discovery` を新クラスタへ変えて follower を新しい（空の）data_dir で起動する。latch の無い空の directory なので**初回 seed が自動で行われる**。古い data_dir を残したまま向き先だけ変えると、identity が変わったので hold する（copy は触られない。意図して取り直すなら `flared --wal-standby-reset`）。

### 9.3 失敗したとき

- **Phase 1 で止まったとき（終了コード 3 / 4 / 6）は何も push されていない**。原因（標準エラーの 1 行）を直して全体を再実行する。
- **Phase 2 の途中で push が失敗したとき（終了コード 5）**は、一部の partition が push 済みで新クラスタは空でない。契約: (1) 標準出力の `restore partition=N result=pushed` の行が push 済みの partition、`result=<失敗の理由>` の行が失敗した partition、`result=not_attempted` が未着手。標準エラーの `INCOMPLETE: pushed partitions [...]; not pushed [...]` に同じ一覧が出る。(2) 未完了の partition だけを `... HOST:PORT PARTITION` で 1 つずつ再実行できる（その partition の宛先がまだ空であること）。(3) push 済みの partition を再 push すると宛先が `restore_destination_not_empty` で断り（`result=declined`）、宛先は変わらない。失敗した partition が swap の途中まで進んだ可能性があるとき（転送の途中で切れた）は、その partition の宛先の状態が分からないので、**新クラスタを作り直す**（FlareCluster を消して PVC ごと作る）。
- **宛先の保護**: restore の push 要求には `restore=1` の印が付く。受け側は印付きの要求に通常の freshness（`curr_items <= 4096`）ではなく**厳密な空判定**を使う: live key が 0、tombstone が 0（数えられなければ空でない）、かつその DB が**一度も client の書き込み（set / remove / incr / truncate）を受けていない**（DB の作成時に `__flare_user_write_state=pristine` を書き、最初の書き込みの前に `written` にする。このキーのない DB——この版より前に作られた DB、swap で入れた copy——は空とみなさない）。満たさなければ `SERVER_ERROR restore_destination_not_empty` で断り、何も変えない。受け側は承認の返事に `OK restore=1` と印を返す。**印を無視する古い受け側は `OK` だけを返すので、client は何も送らずに断る**（fail closed）。通常の push（cluster 内の master → 新 node、印なし）の挙動は変わらない。
- **転送中の保護（restore の予約）**: 空判定を通っただけでは、転送の間に新クラスタへ client の書き込みが入り、swap で消える窓が残る。そこで受け側は印付き（`restore=1`、dryrun でない）の要求を受けると、**先に** first-write marker（`__flare_user_write_state`）を `pristine` から `restore_reserved:<要求 id>`（受け側が作る uuid）へ compare-and-swap し、永続化してから、空判定（live 0・tombstone 0）をして `OK restore=1` を返す。CAS は `_note_user_write`（初回の client 書き込みの記録）と同じ mutex の下で行うので、初回書き込みと予約は直列になり、どちらが先でも「書き込まれた DB は予約できない」「予約された DB は書き込めない」のどちらかになる。二重の予約（別の restore が保持中）と、すでに書き込みのある DB は `restore_destination_not_empty` で断る。dryrun は予約しない。
  - 予約中は、`_note_user_write` を通る全経路（set / add / replace / append / prepend / cas / incr / decr / delete / touch / flush_all / truncate）の client 書き込みを、書き込む前に `SERVER_ERROR restore_in_progress` で拒否する（ACK しないので、後で消える ACK 済みの書き込みはない）。marker は `written` にならない。`stats` の `rocksdb_restore_reserved` が 1 の間が予約中。
  - `swap_in_snapshot` は、全体 lock を取った直後（何かを変える前）に、予約がこの要求のものとして残っていることを確かめる。違えば何も変えずに中止する。swap が成功すると、新しい copy の marker（送り元の DB にあるもの。`restore_reserved:*` が入っていたら `written`）になり、予約は消える。
  - **失敗時**: 転送の失敗・接続断・空判定の不合格・swap 前の中止では、受け側が**同じ要求の予約だけ**を `pristine` に戻す（別の要求の予約は戻さない）。swap の後の失敗（WAL tail。restore は tail を送らない）では swap 済みなので予約はもうない。
  - **process が落ちたとき**: 起動（open）時に `restore_reserved:*` が残っていれば、live key 0・tombstone 0 なら `pristine` に戻し（予約中は書き込みを拒否していたので空のはず）、空でなければ（または読めなければ）`written` にする（fail closed。以後の restore は断られる）。
  - **再試行**: 同じ CLI を（必要なら partition を指定して）もう一度実行する。毎回新しい予約から始まる。予約が残って見える間（`rocksdb_restore_reserved` = 1）は、その要求が進行中か、落ちた process の予約が open でまだ解決されていないかのどちらかで、後者は node の再起動で解決される。
  - relay（master → slave の fan-out）の受け側は `restore=1` を受けないので予約を使わない。slave は client の書き込みを直接受けず、master が受けた書き込みの転送だけを受ける（master が拒否した書き込みは slave に来ない）。
- `SERVER_ERROR partition_count_mismatch`: 新クラスタの partition 数が違う。`snapshot_push_disabled`: 新クラスタ側の `cluster-replication-snapshot-push = false`。
- push の間 standby の WAL は pin される（push 中に DB の WAL を消さない）。standby の data_dir には checkpoint が一時的にできる（終われば消える）ので、その分の空きが要る。
- **WAL tail は送らない**（`set_skip_wal_tail`）。restore の source（standby）は checkpoint の後に書かれないので、checkpoint だけで完結する。通常の push は checkpoint の後の WAL（tail）も送るが、standby の tail は `open()` 自身の書き込み（メタデータ CF への tombstone の種付けなど）を含む batch で、その batch は standby の column family ID を指す。受け側は swap のときにメタデータ CF を drop して作り直す（ID が変わる）ので、その batch を適用できず `Invalid column family specified in write batch` で push が失敗した（E2E 46873623753）。通常の push（master → 新 node）の挙動は変えていない。
- 受け側は swap の後、WAL tail の終わり（`WEND`）を受けるまで copy を途中の状態として扱う（restore は tail を送らないので、すぐに `WEND` が来る）。その前に接続が切れると、通常の push と同じく swap 済みの copy を捨てる（fail closed）。捨てた後の DB は空でも restore の空判定を通らないことがあるので、終了コード 5 の後は上のとおり新クラスタを作り直す。
- standby の data_dir は push しても変わらない（読み取りと checkpoint のみ）。復元をやり直す前に follower を再起動してはいけない（元のクラスタがないので取り直しが続くだけだが、記録が書き換わる）。

E2E は `wal-standby-restore`（`flare_operator/FlareOperator/E2E/Tests/WalStandbyRestore.lean`）。

## 10. まだないもの

- master 側の metrics・警報は §8。snapshot を取る間 master は WAL の削除を止め（pin）、snapshot は 1 本ずつなので、in-cluster の replica の再構築と競合すると `busy` で待つ。
- source の位置が 0（空の master）のときは cursor が 0 のままなので seed が受け入れられず、seed を繰り返す（初回 seed の再試行、またはユーザーの初期化の再試行。`reseed_min_interval_s` の間隔で）。実際の partition では起きない。
- v4（計画的な切替で旧 master の tail を渡し切る）は別の作業で、未実装。負荷の下の計画的な切替で旧 master の tail に届かないときは、今は receipt が揃わず **hold** になる（自動では取り直さない）。
- HOLD_COPY の kind E2E は `wal-standby-hold`（`flare_operator/FlareOperator/E2E/Tests/WalStandbyHold.lean`、shard `wal-follow-hold`）: 初回 seed の latch、初回 seed の中断後の再起動、計画外 failover（master の強制削除＋delete-override 注釈）、同じ CR で全 copy を失って空の master になる場合、ユーザーの初期化。他の standby suite（`wal-standby-follow` `wal-standby-dial` `wal-standby-dial-roll-*`）は、取り直しが必要な場面で hold を確かめてからユーザーの初期化を行う（計画的な切替は tail drain で継続し、roll・cordon の suite は HOLD 0 を判定する）。tail drain の kind E2E は `wal-standby-retire`（shard `wal-follow-retire`）。CI の dispatch は coder。
- partition ごとに process と `data_dir` を分けた follow と、process ごとの設定からの一部 partition ずつの restore（§7.3、§9）の kind E2E は `wal-standby-split`（`flare_operator/FlareOperator/E2E/Tests/WalStandbySplit.lean`、shard `wal-follow`）。master 側の宛先ごとの記録・上限・metrics と、自分の partition を追わない process の扱いは cutter（`test_external_follower` `test_standby_retire`）。dial の E2E は 1 つの宛先（`wal-standby-dial`）のまま。CI の dispatch は coder。
- kind の E2E は `wal-standby-follow`（`flare_operator/FlareOperator/E2E/Tests/WalStandbyFollow.lean`）。CI の dispatch は coder。
- 外部 follower に対するサーバ側の上限（`external-follower-*`）の kind E2E は `wal-standby-caps`（`flare_operator/FlareOperator/E2E/Tests/WalStandbyCaps.lean`、shard `wal-follow`）。応答上限・max-followers 超過の拒否・snapshot 帯域（実測）・per-follower stats・クラスタ内 replica への無影響を本物の follower で示す。CI の dispatch は coder。
