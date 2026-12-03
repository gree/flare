# 外部 standby の follower（F2）: `flared --wal-standby-follow`

node map に載らない flared（VM 上など、クラスタの外）が、各 partition の master に**自分から接続**して WAL を引き、自分の RocksDB に当て続ける。operator はこの follower に接続せず、操作もしない。認証はない（今の 12121 と同じ扱い）。

純関数の規則は `src/lib/wal_standby_policy.h`、IO は `src/lib/wal_standby.cc`、試験は `test/lib/test_wal_standby_policy.cc`（純関数）と `test/lib/test_wal_standby.cc`（RocksDB 上）。契約の根拠は `docs/design-wal-standby-chain.md`（F1）と `src/lib/chain_continuation.h`。

## 1. 方針: fail closed

epoch・master_id・incarnation のどれかが変わったとき、または何かを**証明できない**ときは、当てるのを止めて `repl_snapshot` で取り直す。計画的な master handover の後は、F1 の継続（`repl_continuation` の証拠が全部揃うときだけ、snapshot を取らずに新 master の S から続ける）を使う。それ以外は取り直し。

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

**identity が変わったとき**は `stats` で source の識別（epoch・incarnation・master_id・epoch の reason）を読み直す。epoch が変わっていて reason が `continued` のときだけ、non-applying の probe `repl_continuation <自分の epoch>` で継続の記録（後継が継続 commit と同じ batch に書いたもの）を読み、F1 の `decide_chain`（`chain_continuation.h`）に渡す（`wal_standby::evidence_source`、実装は `probe_evidence_source`）。reason が `continued` でなければ probe はせず取り直し（`not_continued`）。probe を知らない旧 flared・記録なし・読めない記録は `no_evidence`。識別を読めないときは `unobservable` で `unprovable_limit` 回まで待ち、超えたら取り直し。epoch が同じで incarnation か master_id が違うとき（継続 commit 前の後継に繋いだとき、またはコピーが入れ替わったとき）も `same_epoch_other_copy` で同じ回数まで待ち（何も当てない）、超えたら取り直し。継続してよいのは、記録が完全で、follower の cursor が旧 master の最終 LSN にちょうど一致し、後継が追いついた印（caught_up）があり、S より上の最初の batch が S+1 から始まるときだけ（決定表と故障ごとの扱いは `docs/design-wal-standby-chain.md` §3・§8）。継続するときは 1 つの synced batch（epoch・master_id・cursor := S・follower 側の記録）で切り替え、続けて `STANDBY_STATE` を書き直す。途中で落ちても、DB の記録で証明できるときだけ state を追いつかせ、そうでなければ取り直し。`STANDBY_STATUS` の `continued_count` が増え、`snapshots` は増えない。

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

## 8. 監視と警報

外部 follower の状態は **master の flared が持つ記録だけ**から見る。operator は follower に接続しない。follower 側（EC2 など）の再起動は、その host の service manager（systemd の `Restart=` など）か watchdog の仕事で、警報は人に知らせるだけ。

### metrics

master の `:9150/metrics`（`stats` の `external_follower.<peer>.*` の写し）。**per-peer の系列は「いま partition master である node」だけが出す**。replica と、降格した旧 master は出さない（stats の `external_follower.<peer>.*` も同じ）。master かどうかは node 単位の gauge `flare_node_external_follower_master`（0/1）で分かる。ラベルは `partition`（この node の partition。不明なら `-1`）と `follower`（follower のアドレス）。`external-follower-peers` に書いた peer だけが記録されるので、系列の数は `peers の数 × 指標数` で上から決まる（同時に有効なのは `external-follower-max-followers` まで。無接続になった peer の系列は master の再起動まで残る）。**master になった node は、設定した peer の系列を、一度も接続していなくても全員分出す**（未接続は `ever_contacted` が 0）。外部 follower を設定していない node には出ない。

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

**RPO** は、source（master）の最新の位置から follower の適用済みの位置を引いたもの、つまり `flare_node_external_follower_lag_lsn` そのもの（最後に要求が来た時点の値。無接続の間は `last_contact_age_seconds` だけ古くなるので、両方を見る）。LSN は WAL の通し番号で、byte ではない。

### 警報

chart の `PrometheusRule` に入る。既定では出ない。外部 follower を設定した（master が `external-follower-peers` で起動する）cluster だけ `monitoring.prometheusRule.externalFollower.enabled=true` にする（`monitoring.prometheusRule.enabled` も必要）。全ての警報は `flare_node_external_follower_master == 1`（`and ignoring(partition, follower)`）で現在 master の node に限るので、replica や降格した旧 master からは鳴らない。しきい値は同じ `externalFollower` の下（`lagLsn` `lagFor` `noContactSeconds` `noContactFor` `neverContactedSeconds` `neverContactedFor` `eventWindow`）。

| 警報 | 条件 | 対処 |
| --- | --- | --- |
| `FlareExternalFollowerLagging` | この任期に接触した follower（`ever_contacted == 1`）の lag が `lagLsn` を `lagFor` の間超え続ける | follower が遅い（帯域・disk・apply）。follower 側の `STANDBY_STATUS` の `lag_seconds` と `last_error` を見る。遅れが WAL の保持を超えると `lsn_purged`（下記）になる |
| `FlareExternalFollowerNoContact` | 一度は接続した follower が、最後の接続から `noContactSeconds` を超えて `noContactFor` 続く | follower が止まった・経路が切れた。follower の host で service manager の状態と log を確認し再起動する（`Restart=on-failure` なら通常は自動で戻る）。master 側では何もしない |
| `FlareExternalFollowerNeverContacted` | 設定した peer が、master の就任から `neverContactedSeconds` を超えても一度も接触せず（snapshot を送っている間は接触扱い）、`neverContactedFor` 続く（`ever_contacted == 0`） | 初回から follower が起動していない・経路が違う・peers のアドレスが違う。master の就任（切替・再起動）直後に follower がまだ戻っていないときも出る（`neverContactedSeconds` が猶予）。follower の host の service manager と log、`external-follower-peers` のアドレスを確認する |
| `FlareExternalFollowerReseeded` | `eventWindow` の間に snapshot の完了が増えた | 取り直し（re-seed）。**自動**で、手動の操作は要らない。頻発するなら master の切替か遅れが続いている |
| `FlareExternalFollowerLsnPurged` | `eventWindow` の間に `lsn_purged` が増えた | follower が master の保持する WAL より遅れた。follower は fail closed で止まり、自分で取り直す。繰り返すなら遅れの原因を直す |
| `FlareExternalFollowerRefused` | `eventWindow` の間に `wal_refused` が増えた | `external-follower-max-followers` を超える peer がつないだ。想定外の follower なら peers の設定を、想定内なら上限を見直す |

注意:
- master が替わる・再起動すると、新しい master の未接触の時計は就任時刻から 0 で始まる（長く動いた replica が昇格しても、すぐには鳴らない）。counter は node ごとなので、新しい master の系列として現れる（`increase` は系列の出現・再起動を扱える）。降格した旧 master の系列は消える。取り直しは新しい master から再び起きる。
- snapshot を送っている間（10 分を超えても）は接触扱いで、`last_contact_age_seconds` は 0、`ever_contacted` は 1。終了後は終了時刻から数える。
- 一度も接続していない follower も master なら系列は出る（`ever_contacted` 0、age は就任から）。`NoContact` は一度接続した follower の停止、`NeverContacted` は未接続を受け持つので、同じ停止で二重には鳴らない。
- master の flared が再起動すると記録は空から作り直され（就任として扱う）、設定した peer 全員が `ever_contacted` 0 に戻る。follower が再接続するまで古い「正常」な値は残らず、`neverContactedSeconds` を過ぎても戻らなければ `NeverContacted` になる。
- follower の停止が前提の保守では、警報を silence する。

## 9. まだないもの

- F1 の継続の記録は flared がまだ書かない。それまで、計画的な切替も含めて master が変わるたびに取り直しになる。
- master 側の metrics・警報は §8。snapshot を取る間 master は WAL の削除を止め（pin）、snapshot は 1 本ずつなので、in-cluster の replica の再構築と競合すると `busy` で待つ。
- source の位置が 0（空の master）のときは cursor が 0 のままなので seed が受け入れられず、取り直しを繰り返す（`reseed_min_interval_s` の間隔で）。実際の partition では起きない。
- kind の E2E は `wal-standby-follow`（`flare_operator/FlareOperator/E2E/Tests/WalStandbyFollow.lean`）。CI の dispatch は coder。
- 外部 follower に対するサーバ側の上限（`external-follower-*`）の kind E2E は `wal-standby-caps`（`flare_operator/FlareOperator/E2E/Tests/WalStandbyCaps.lean`、shard `wal-follow`）。応答上限・max-followers 超過の拒否・snapshot 帯域（実測）・per-follower stats・クラスタ内 replica への無影響を本物の follower で示す。CI の dispatch は coder。
