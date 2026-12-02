# 外部 standby の follower（F2）: `flared --wal-standby-follow`

node map に載らない flared（VM 上など、クラスタの外）が、各 partition の master に**自分から接続**して WAL を引き、自分の RocksDB に当て続ける。operator はこの follower に接続せず、操作もしない。認証はない（今の 12121 と同じ扱い）。

純関数の規則は `src/lib/wal_standby_policy.h`、IO は `src/lib/wal_standby.cc`、試験は `test/lib/test_wal_standby_policy.cc`（純関数）と `test/lib/test_wal_standby.cc`（RocksDB 上）。契約の根拠は `docs/design-wal-standby-chain.md`（F1）と `src/lib/chain_continuation.h`。

## 1. 方針: fail closed

epoch・master_id・incarnation のどれかが変わったとき、または何かを**証明できない**ときは、当てるのを止めて `repl_snapshot` で取り直す。F1 の継続（切替の後も同じ chain を続ける）はまだ使わない。

- `repl_sync_wal` には**いつも本物の expected_epoch** を付ける。空の epoch（や他の手）で `epoch_mismatch` の先を読むことはしない。`epoch_mismatch` は取り直し。
- 当てるのは既存の共通の apply 規則（`op_repl_sync_wal::run_client_follow` → `storage_rocksdb::apply_wal_batches`）だけ。apply の論理は複製していない。
- 取り直しは既存の `op_repl_snapshot::run_client` → `swap_in_snapshot`（検証、未完了 sentinel、完了印と cursor を同じ synced batch に書く）。

## 2. 起動と設定

```
flared --wal-standby-follow /etc/flare/standby.conf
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
unprovable_limit = 3          # 証明できない応答が続く回数の上限（超えたら取り直し）
snapshot_bwlimit_kbps = 0     # 0 = source の既定
status_interval_s = 10
sync_writes = true            # 適用した group ごとに DB の WAL を fsync
block_cache_mb = 256
write_buffer_mb = 64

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
| `.flare_restore_pending` | snapshot の swap の最中だけある（`swap_in_snapshot` の sentinel） |

**cursor は DB の中**にある（`__flare_repl_last_lsn`）。適用する変更と**同じ WriteBatch**に書かれる（`apply_wal_batches`）ので、再起動は cursor の続きから始まり、二重に当てることも欠番もない。cursor が進んだ分のデータは必ず入っていて、進んでいない分は入っていない（`test_cursor_survives_restart_and_resume_is_idempotent`）。

**DB を使ってよいのは `STANDBY_STATE` が `following` で、`STANDBY_STATUS` の `phase` が `seeding` / `reseed_wait` でないときだけ**。`seeding` の間の data_dir は「前のコピー」か「受信途中」で、継続も参照もしない。

## 4. fail closed のトリガー

follower は 1 回の slice ごとと、起動時・各ループの先頭で判定する。**止める**とはその応答から先を当てないこと（検証済みの前の部分は当たっている）で、**取り直し**とは `STANDBY_STATE` を `seeding` にして snapshot を取ること。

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

**identity が変わったとき**は `stats` で source の識別（epoch・incarnation・master_id・epoch の reason）を読み直し、F1 の `decide_chain`（`chain_continuation.h`）に渡す。継続の記録（evidence）を渡す口は `wal_standby::evidence_source` で、今ある実装 `no_evidence_source` は常に「ない」と答えるので、答えは取り直し（`no_evidence` / `not_continued` / `same_epoch_other_copy`）になる。識別を読めないときは `unobservable` で `unprovable_limit` 回まで待ち、超えたら取り直し。evidence が完全で F1 が「続けてよい」と言っても、follower は後継の S から再開する経路を持たないので**取り直し**（`continuation_not_supported`）。F1 の継続を使うときは、この 1 行と evidence の実装を差し替える。

取り直しの間隔は `reseed_min_interval_s` 以上空ける（snapshot の連打で master を傷めない）。

## 5. snapshot の境界

1. master を見つけ、`stats` で識別（epoch・incarnation・master_id）を読む。読めなければ待つ。
2. `STANDBY_STATE` を `seeding` で書く（**DB に触る前**。ここから証明されるまでは、再起動しても続けず取り直す）。
3. `repl_snapshot` を受け、`swap_in_snapshot` が検証・swap・完了印（cursor・epoch・incarnation）を 1 回の synced batch で書く。途中で落ちると sentinel が残り、次の open が半端な DB を捨てる。
4. swap の後、DB の epoch と master_id が 1. で読んだものと同じか、cursor が 0 でないか、もう一度 `stats` を読んで識別が 1. と同じか（snapshot の間に master が変わっていないか）を確かめる。1 つでも違えば受け入れない（記録は `seeding` のまま）。
5. 通ったら `STANDBY_STATE` を `following`（source の識別、自分の incarnation、seed_seq）で書く。

3. と 5. の間で落ちた場合は、記録が `seeding` のままなので次の起動で取り直しになる（無駄だが安全）。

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

`phase`: `starting` `seeding` `following` `retry` `reseed_wait` `stopped`。

`failclosed` の行はクラスタには見えない（node map にも promotion の候補にも replica repair の状態にもならない）。master 側から見えるのは `repl_sync_wal` / `repl_snapshot` / `stats` の接続だけ。

## 7. systemd

```ini
[Service]
ExecStart=/usr/local/bin/flared --wal-standby-follow /etc/flare/standby.conf
Restart=on-failure
RestartSec=5
KillSignal=SIGTERM
TimeoutStopSec=60
```

停止中の snapshot は次のファイルの境で止まる（swap は始まらない）。再起動は耐久 cursor の続きから（`following` のまま止まっていたとき）か、取り直し（`seeding` のとき）。

## 8. Restore from the standby（F4）

元のクラスタのどの copy も失われたとき、standby の data_dir から**新しい** operator 管理のクラスタを作り直す。standby の中身は「follower が適用した位置（`STANDBY_STATUS` の `cursor`）まで」で、それより後に元のクラスタが ACK した書き込みは入っていない（非同期の複製）。

### 8.1 方式の比較と選択

| 方式 | 内容 | 判断 |
|---|---|---|
| **A. 単発の push（採用）** `flared --wal-standby-restore` | follower を止めた data_dir を開き、新クラスタの client ポートへ既存の `repl_snapshot_push` の client 側をそのまま走らせる | 新クラスタ側は既存の受け口（master への REDIRECT、fresh 判定、検証、swap、replica への fan-out）だけを使う。新しい wire も operator の変更もない。standby の DB は読むだけ（checkpoint を作って消す）。partition ごとに再実行できる |
| B. standby の data_dir で通常の flared を起動 | node map のある flared として push の source にする | 新クラスタの node でも何でもない flared に cluster の identity・node map・`cluster-replication` の設定を持たせることになる。standby の DB の上でサーバが書き込める状態になる。不採用 |
| C. ファイルを PVC に戻す（backupBootstrap / restore hook） | EBS の snapshot や data_dir を各 pod の PVC に置く | 全 replica に手でコピーする必要があり、履歴の採用（`plan-restore-adoption.md`）の承認も要る。push は master に 1 回送れば replica へ fan-out される。A が使えないときの代替 |

A で足りなかったのは「follower の per-partition な data_dir から push を始める口」だけだった（push の client は `storage` と接続だけを必要とし、cluster を使わない）。これを `flared --wal-standby-restore` として追加した（`wal_standby::main_restore`、規則は `check_restore` / `validate_restore_partitions`）。

### 8.2 手順

1. **follower を止める**（`systemctl stop`）。止まらないうちは RocksDB の LOCK で open が失敗し（終了コード 4）、push は始まらない。`STANDBY_STATUS` の最後の `cursor` を控える（この位置までが復元できる範囲）。
2. **新しいクラスタを作る**。partition 数は standby の `[partition N]` の数に**一致**させる（N は 0..n-1。push は partition N を新クラスタの partition N へ送る）。replica 数は自由。`spec.clusterReplication.enabled` は `false` のまま。`flare.gree.net/first-build-approved=<新しい FlareCluster の UID>` を付ける（[RUNBOOK](RUNBOOK.md#node-map-lost) の初回構築の承認）。全 partition に Active な master ができ、`curr_items` が 0 であるのを待つ。
3. **push する**。新クラスタの client ポートに届く host から:
   ```
   flared --wal-standby-restore /etc/flare/standby.conf flare-0.new.example:12121
   ```
   設定は follower と同じファイル（`data_dir` と partition 番号だけを使う）。どの node でもよい（master でなければ REDIRECT を追う）。まず Phase 1 で**選んだ全 partition を検査し、1 つでも不可なら何も push せずに終わる**: 記録（state file）と swap の sentinel、**実 DB を開いて**記録と照合（epoch / master_id / incarnation / cursor）、さらに**宛先の各 partition の master の `curr_items` が 0** であること（`stats nodes` で master を探し `stats` を読む）。DB は Phase 2 まで開いたまま（検査した identity をそのまま push する）。全部合格してから Phase 2 で 1 つずつ push し、標準出力に 1 行ずつ出す:
   ```
   restore partition=0 result=pushed cursor=123456 epoch=… master_id=… destination=…:12121
   ```
   push するのは follower が `following` と記録した copy だけ。`seeding` の途中・記録なし・記録と食い違う copy・swap の途中（`.flare_restore_pending`）は終了コード 3 で、何も送らない。
   終了コード: 0 全 partition を push、2 設定・引数、3 copy が使えない、4 DB を開けない、5 push が失敗（宛先が断った・転送が失敗。一部の partition は push 済みのことがある）、6 宛先が到達できない・空の新クラスタでない（何も push していない）。
4. **確かめる**。各 master の `stats` の `curr_items` が standby の copy（`flared --dump-checkpoint <data_dir>/flare.rocksdb` の key 数）と一致、replica も同じ数、standby の dump と新クラスタの `dump`（key と value）が一致。新クラスタへの set が成功し replica に複製される。
5. **client を切り替える**。切替の後に元のクラスタが戻らないようにしてから（戻ると 2 つの履歴ができる）、接続先を新クラスタへ。
6. standby を新クラスタの standby にしたいときは、古い data_dir を捨て、`discovery` を新クラスタへ変えて follower を新しい（空の）data_dir で起動する（新クラスタの history は元の master_id を引き継ぐが、follower は identity が変わったと見て取り直す）。

### 8.3 失敗したとき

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
- 受け側が swap の後に tail の適用で失敗しても、swap 済みの copy は消えない（通常の push と同じ）。終了コード 5 の後は上のとおり新クラスタを作り直す。
- standby の data_dir は push しても変わらない（読み取りと checkpoint のみ）。復元をやり直す前に follower を再起動してはいけない（元のクラスタがないので取り直しが続くだけだが、記録が書き換わる）。

E2E は `wal-standby-restore`（`flare_operator/FlareOperator/E2E/Tests/WalStandbyRestore.lean`）。

## 9. まだないもの

- F1 の継続の記録は flared がまだ書かない。それまで、計画的な切替も含めて master が変わるたびに取り直しになる。
- サーバ側の資源の上限（follower 1 本、snapshot の同時実行・帯域）と master 側の metrics・警報は `flare-wal-standby-boundary` / F5 の範囲。この follower は client の `max_batches` / `max_bytes` と `snapshot_bwlimit_kbps` で自分を絞るだけで、それを信用しない前提の上限は master 側にまだない。snapshot を取る間 master は WAL の削除を止め（pin）、snapshot は 1 本ずつなので、in-cluster の replica の再構築と競合すると `busy` で待つ。
- source の位置が 0（空の master）のときは cursor が 0 のままなので seed が受け入れられず、取り直しを繰り返す（`reseed_min_interval_s` の間隔で）。実際の partition では起きない。
- kind の E2E は `wal-standby-follow`（`flare_operator/FlareOperator/E2E/Tests/WalStandbyFollow.lean`）。CI の dispatch は coder。
