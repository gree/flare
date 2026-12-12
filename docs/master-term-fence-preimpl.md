# master term fence (P7) 実装前の検証 V-T1〜V-T13（コード確認・結果・設計への影響）

> **改訂 5（範囲訂正、2026-12-13）**: 昇格に fence 証拠を要求する前提（§3 V-T13 のゲート、F2・F3・F10、D5・D7〜D9、§4 の「証拠が無ければ止める」）は**撤回**。昇格は規則 12 のまま。V-T ごとの有効／不要の再分類と P-1〜P-8 の新しい扱いは `design-master-term-fence.md` §I-6。本書の事実の確認（file:line）自体は有効。V-T13 の参照モデルの試験は休眠（接続しない）。

> **状態**: 実装前の検証記録。**本番の挙動は変えない**（このコミットが足すのは本書と、事実を固定する単体試験だけ。どの試験も実装に接続していない）。
> **対象設計**: `docs/design-master-term-fence.md`（rev 4、`d6b0c04e`、reviewer 承認済み）。ユーザー決定（2026-12-12）: 到達できない旧 master がいて終了も証明できないときは、届く slave を**昇格しない**。partition は停止し、旧 master に届くようになってから fence して切替（または旧 master のまま復帰）。人の fence-attest は非常時の経路として残す。
> **基準コード**: `d6b0c04e` のツリー（flared は `src/`、operator は `flare_operator/FlareOperator/`）。
> **確認の方法**: コードの読み取り（file:line を併記）と、固定する単体試験（§7）。**クラスタを使う実測（V-T5・V-T6・V-T10 の時間）と kubelet の実挙動（V-T13 の B2）は、この Pod にクラスタが無いため行っていない**。何を測るかと、どの段で測るかを §6 に置いた。

## 0. 結論（設計に影響する発見）

| # | 発見 | 設計への影響 |
|---|---|---|
| F1 | **V-T2 の前提は成り立たない**。`is_reserved_key` は `__flare_` 接頭辞でなく**完全一致の一覧**（`storage_rocksdb.cc:110-121`）。旧 binary は未知の `__flare_repl_master_term` を**利用者のキー**として見せ・数え・dump する | §6.2 の downgrade 文と E2E `term-downgrade` を書き換える。記録は `flare_repl_meta` 列族（`storage_rocksdb.cc:108`、旧 binary が既に知っている）に置く案を推奨（§2 V-T2） |
| F2 | **V-T13**: 「nonce_H の incarnation の終了」は、(B2) flared が boot_nonce を `/dev/termination-log` に書き、kubelet が報告する `terminated.message` に**その nonce が現れる**こと、または (B3) 同じ pod UID の**kubelet 自身の DELETE** を node guard が記録した（`status.handoverStops` の一般化）ことでだけ成立させる。NotReady・pod の消失・同名 pod の UID 違い・phase だけでは成立させない。E2(a) も**同じ pod UID**の応答に限る（A5 の破れ対策） | §3.7.3 E2、§3.8、§5.1 の `from` に `podUid` を足す。仕様は §3 |
| F3 | **V-T6**: 窓の設計自身が「窓内の API 書き込みは本番相当で +0.2〜0.5 s、100 ms 級に届かない」と見積もっている（`design-handover-window-100ms.md:339-345, 420-421`）。**CAS#2 を窓に足す（Q-T16 の既定）と、本番相当では窓の中止が常態になる** | 設計判断が要る（§2 V-T6、§8 D5）。**実装段 S3 の前に reviewer・ユーザーの判断**を求める |
| F4 | **V-T3**: `_shift_node_role` は role の**差分があったときだけ**呼ばれる（`cluster.cc:1664`）。`refused` は map から役割が外れるまで**固定**（`cluster.cc:2947-2976`）。設計の `undecided(no_fresh_ack)`（次の map で再判定）は**今の機構では再判定されない** | 再判定は **map を適用するたびに、role の差分と無関係に**走らせる（§2 V-T3）。`authority_state` は `_promotion_refused` と別の状態にして、書込関所の bool に畳む |
| F5 | **V-T1**: C++ の flarei の `node add` は**余分な語を拒否**する（`op_node_add.cc:108-114`）。設計 §3.6 の「`node add` の末尾に nonce」は使えない | nonce は stats だけで公開する。初回の登録 map には ack が付かない（flared は登録の応答を適用するまで listen しない、`flared.cc:344-361`）ので、最初の map は必ず `undecided` |
| F6 | **V-T12**: quiesce の部品は既にある（`reconstruct_node` が `_mutex_write_section` の write lock を取る、`cluster.cc:1402-1407`）。ただし窓の `fence_install` は**世代の永続**であって書込関所ではない（`storage_rocksdb_handover.cc:177-215`）。窓で書込を止めているのは **V1（降格 map）の適用 + `fence_report`**（`op_history.cc:279-365`） | 「E1 は窓の fence install と共有」を「E1 は窓では V1 + `fence_report`」に直す。待ちの上限（timed lock）は今の tree に無く新規 |
| F7 | **V-T8**: 台帳の CAS は resourceVersion でなく、**フィールドの内容に対する JSON-patch の `test`**（`status.handovers`・`nodeMoves`・`handoverStops`）が主で、`status.handoverFence.gen` の test を同じ patch に入れている（`Bridge.lean:722-746`）。CRD に**フィールドの宣言が必要**（pruning、`helm/.../crds.yaml:395-509`） | 設計の A1 は「同じ object への 1 回の原子的な patch」と読み替えれば成り立つ。`status.masterTerms` と `status.podStops` を CRD に足す。leader 世代は一意性に**必須でない**（§2 V-T8） |
| F8 | **V-T11**: `flarectl` は tree に存在しない。break-glass の既存の型は **CR 注釈 + 受付 webhook の SubjectAccessReview と HMAC の receipt**（`Operator/Fence.lean`） | E3 はこの型に載せる（注釈だけでは通さない） |
| F9 | **V-T4**: `_promotion_refused` の読み取りは read 1 回・write 1 回で追加のロックは無い。ただし **prepare 側の master の経路（`cluster.cc:2294`）は `_promotion_refused` を見ない** | 関所の bool は `p` と `p_prepare` の両方の master 判定に効かせるか、prepare を範囲外と明記する（§2 V-T4） |
| F10 | **現行の自動 failover は、ユーザー決定が禁じる証拠で昇格している**: pod 不在・NotReady の連続 6 tick・operator から届かない 3 回の失敗だけで slave を昇格する（§4） | 実装段 S3 で、これらの経路を台帳の列（CAS#1 → 証拠 → CAS#2）に通す。**挙動が変わる箇所の一覧が §4** |

## 1. V-T 一覧（結果・設計への影響）

| V-T | 結果 | 設計への影響 | 節 |
|---|---|---|---|
| V-T1 | **確認（条件付きで可）**。text の node 行は `thread_type` で読み終わり、残りを読まない。binary の index には node の経路が無い。operator の text 解析も余分な語を無視する。**C++ flarei の `node add` は余分な語を拒否する** | `node add` に nonce を足さない（F5）。`cluster::node` の `serialize()` は変えない。term 系の新しい要求は**新しい op 名**（`op_history` は引数の個数が完全一致） | §2 |
| V-T2 | **前提が誤り**（F1） | 記録の置き場所を変える（`flare_repl_meta` 列族を推奨）。`term-downgrade` の期待を改める | §2 |
| V-T3 | **要設計修正**（F4）。`_shift_node_role` の全経路は列挙済み（map 差分・boot shift・boot shift の再試行）。DB の外に role を持つ経路は無い | map 適用ごとの再判定を足す。降格の batch は `new_role == role_proxy` の早期 return（`cluster.cc:2980`）より前に置く | §2 |
| V-T4 | **確認**（read 1 回・write 1 回、追加のロック無し）。ただし prepare 側 master の経路は未適用 | 関所の扱いを決める（F9） | §2 |
| V-T5 | **静的な見積りのみ（実測未了）**。operator の周期は既定 5 s（handover 中は 200 ms）。stats は `kubectl exec` か Pod IP への直読 | 再開時間は「tick の待ち（最大 5 s）+ CAS 2 回 + 証拠 + map」。実測の計画は §6 | §2, §6 |
| V-T6 | **窓の予算に収まらない見込み**（F3）。実測未了 | **判断が要る**（Q-T16 の既定を見直す）。代案 B を §8 D5 に置く | §2, §8 |
| V-T7 | **確認（条件付きで可）**。未知の op は `op_error`。`repl_sync_wal` の要求の末尾の語は無視され、`EPOCH` 行の末尾の語も旧 client は読まない。**新しい行を足す案は未確認** | handshake の拡張は**末尾の語だけ**。新しい行は足さない（E2E で確認してから） | §2 |
| V-T8 | **確認（読み替えが必要）**（F7） | 台帳の CAS を `status.handovers` と同じ型で作る。CRD の宣言を足す | §2 |
| V-T9 | **確認（hint は G に不要）**。hint を外した構成が既定 | 初期の段では `repl_term_query` を**実装しない**。後続の issue に分ける | §2 |
| V-T10 | **静的な見積りのみ（実測未了）**。E2(b) の遅延は B2 なら kubelet の status 同期の周期（秒級）に依存 | 実測の計画は §6 | §2, §6 |
| V-T11 | **要設計修正**（F8）。`held_term` の降格での `-` は §2 V-T3 の経路と同じ | E3 は webhook の receipt 型に載せる | §2 |
| V-T12 | **部品あり・要追加**（F6） | E1 の窓での形と、timed lock の追加 | §2 |
| V-T13 | **ゲートの仕様を確定**（§3）。参照モデルと否定の試験を追加（実行済み、1545 件 ok）。kubelet の実挙動（B2）は kind E2E で確認が要る | §3 のとおり設計を改める | §3 |

## 2. V-T ごとの根拠

### V-T1: 行末の追加項（text / binary / operator）

- flared: `cluster::node::parse` は `NODE <name> <port> <role> <state> <partition> <balance> <thread_type>` を読み、`thread_type` の後を**読まない**（`cluster.cc:183-251`）。`parse` の呼び出しは `op_node_sync.cc:144`（operator → flared の map）と `op_node_add.cc:173`（登録の応答）。どちらも 1 行ずつ `parse`。
- binary: `src/flarei/op_parser_binary_index.cc` は ctor/dtor だけで `_determine_op` が無い（`:33-45`）。`src/flared/op_parser_binary_node.cc` に node 系の op は無い。**node の map は text の経路だけ**。
- operator（Lean）: `parseFlareCommand` は `node add <name> <port> :: _`、`node sync <v> :: _` と**残りを捨てる**（`Flare/Protocol.lean:63-84`）。TCP は text の行（`TcpServer.lean:80` の `readLine`）。operator → flared の送信は `Server/TcpClient.lean:140-189`、`Protocol.lean:103-107`（`serializeNode`）。
- **C++ flarei は拒否する**: `op_node_add::_parse_text_server_parameters` は「no extra parameter allowed」で余分な語を `-1` にする（`op_node_add.cc:108-114`）。K8s の flared は operator に登録するが、同じ image が flarei にも向きうる。
- flared は**登録の応答を適用するまで listen しない**（`flared.cc:344-361`）。したがって登録の時点で operator は stats を読めず、**最初の map（登録の応答）には有効な ack が付かない**。その map の role の適用は storage 接続後の `run_boot_shift`（`flared.cc:454`）で行われる。
- `cluster::node` は boost の `serialize()` で index の `flare.xml` に保存される（`cluster.h:115-137`）。メンバを足すのは自由だが、**`serialize()` に足すと保存形式が変わる**。足さない。
- `op_history` は引数の個数が完全一致（`op_history.cc:62-72`、`fence_install` は 2、`open` は 14、…）。既存の op に引数を足すと旧 flared は解析失敗にする。
- 未知の第 1 語は `op_error`（`flared/op_parser_text_node.cc:181`）。

**影響**: (1) `node add` に nonce を足さない。公開は stats の `boot_nonce` と `pod_uid` を**同じ応答**で（§3）。(2) term / ack は Master 行の末尾の任意項だけ。(3) `repl_term_fence` は新しい op 名。(4) 最初の map は常に `undecided`（設計の §3.6 の「`node add` の末尾の任意項」を削る）。**固定した試験**: C++ `test_node_line_trailing_items_are_not_read`、Lean `V-T1`（`node add` / `node sync` の末尾の語）。

### V-T2: 旧 binary と予約キー

- `is_reserved_key` は 19 個の定数との**完全一致**（`storage_rocksdb.cc:110-121`）。接頭辞の判定は無い。同じファイルの他の箇所（`:532, 1220, 1950, 2112, 2318, 2431, 2522, 2721, 5004, 5266, 5348, 6074, 6552, 6929, 7062`）は全部この関数を通る。
- 旧 binary が `__flare_repl_master_term` を持つ DB を開くと、このキーは利用者のキーとして扱われる: `get` に答える（`:2318`）、反復・dump・件数に入る（`:532, 1220, 5266, 5348`）、WAL の変更抽出が数える（`:7062` は予約でないので素通し）、`truncate` で消される（`:2721`）、値は entry の header として読まれる（`:6074-6086` で `value.size() >= header_size` なら解釈される。`expire` が過去に見えれば reap の対象）。
- 逆向きの不具合: 新 binary が予約に加えた後、利用者がそのキーに `set` すると拒否される（`:2112`）。実在の利用は無いと見込むが、**挙動の変更**として E2E に入れる。
- 既に旧 binary が知っている別の置き場所がある: **`flare_repl_meta` 列族**（`storage_rocksdb.cc:108, 1432, 1808-1846`、SAF-10b 以降）。WAL の変更抽出は他の列族を**数えず通過**する（`:7062` の直前 `cf_id != 0` で return）、利用者の反復は既定の列族だけを読む。RocksDB の `WriteBatch` は列族をまたいで原子的。
- なお、未知の列族を持つ DB を開けない旧 binary（SAF-10b より前）は**今でも**この DB を開けない（durable-count の E10a と同じ性質）。列族に置くことで新しい downgrade の危険は増えない。

**影響**: 設計 §3.1 の「予約キー + `is_reserved_key` に加える」を、**`flare_repl_meta` 列族のキー**（role の遷移と同じ synced WriteBatch に入れる）に改める案を推奨する。予約キーのままにするなら、旧 binary でその DB を開く downgrade を**禁止**し、`term-downgrade` は「拒否されること」を期待にする。どちらかを reviewer が選ぶ（§8 D1）。**固定した試験**: C++ `test_reserved_keys_are_an_exact_list_not_a_prefix`（term のキーを足すと最初の assert が変わる。変えるのが実装の仕事）。

### V-T3: role の適用の全経路

- `_shift_node_role`（`cluster.cc:2933`）の呼び出しは 2 つだけ: (1) map の差分（`_reconstruct_node` 内、`cluster.cc:1664`。差分の積み上げは `:1627-1631`）、(2) boot shift（`_run_boot_shift_locked`、`cluster.cc:1829-1853`。呼び出しは `flared.cc:454` の初回と、`cluster.cc:1675-1678` の map ごとの再試行）。index 側の `set_node_role`（`cluster.cc:1169-1326`）は flared の role を変えない。
- **role は DB の外に永続されない**: flared の `_node_map` はメモリのみ（`cluster.cc:93` で version 0 から。`_save` は index の経路 `:764-1139` だけ）。
- 計画的 handover の窓（V1・V2）も `node sync` → `reconstruct_node` の**同じ経路**（`op_node_sync.cc:164-172`、`handover_map_gate` は `cluster.cc:2785`）。`history_on_promotion` は `_shift_node_role` の中（`cluster.cc:3046`）。
- **F4 の根拠**: (a) `_shift_node_role` は role / partition の差分があるときだけ呼ばれる。(b) 昇格の拒否は `_promotion_refused = true` にして **0 を返す**（`:2955-2976`）ので boot shift の pending は解除される。(c) 拒否の解除は `new_role != role_master` になったとき**だけ**（`:2947-2950`）。したがって「ack が合わなかったので次の map を待つ」は今の機構では起きない: 同じ role の次の map は差分が無く、`_shift_node_role` は呼ばれない。
- `new_role == role_proxy` の早期 return は `cluster.cc:2980`。降格で `held_term` を `-` に戻し F を上げる batch は、**この return より前**で、Slave / Proxy のどちらへの降格にも効くように置く。

**影響**: (1) 設計 R2〜R5 の評価は `_reconstruct_node` の**map 適用ごと**に、自分の partition の Master 行について走らせる（差分に依存しない）。(2) `authority_state` は `_promotion_refused`（固定の拒否）と別の状態にして、map の適用の最後に**1 つの bool**（書込関所が読む）へ畳む。(3) 永続の batch は `_shift_node_role` の role の有効化より前（設計 §3.4 のとおり）。(4) 試験は §7 の表の通り、まず純粋関数 `term_decide(F, held, T, ack_ok, ...)` の網羅表（cutter）。

### V-T4: 書込関所の bool の読み取り

- `pre_proxy_read`: `p.master.node_key == this->_node_key && this->_promotion_refused`（`cluster.cc:2128`）。`_determine_partition` の後で、この読み取り自体はロックを取らない。
- `pre_proxy_write`: `write_section_enter()`（`:2263`）の後の `cluster.cc:2286`。write section は rwlock の共有ロックで、bool の読みは追加のロックを生まない。`_promotion_refused` は `volatile bool`（`cluster.h:217`）。
- 他の読み手: `op_stats.cc:333`（stats の表示）だけ。
- **F9**: `cluster.cc:2294` の `(local_proxy_request && is_prepare && p_prepare.master.node_key == this->_node_key)` は、`p.master` が自分でなければ `_promotion_refused` を**見ずに**通る（rebalance 中の prepare の master）。term の関所を `p` だけに効かせると、prepare 側の master は対象外になる。

**影響**: 関所は `p` の master 判定に畳む（追加の費用ゼロ）。prepare 側の master（新しい partition の構築中、同時に 1 つだけ。`Reconciler.lean:322-332`）を P7 の範囲に含めるかを決める。**含めない**場合は設計に明記し、含める場合は `:2294` の分岐にも同じ bool を効かせる（同じ 1 回の読み取り）。

### V-T5 / V-T10: 再開時間と stats の読み取り間隔（静的な見積り。実測未了）

- operator の周期は既定 5 s（`Main.lean:5609` の `interval * 1000`）。handover が動いている間は 200 ms、`leftActiveRef` や `handoverWakeRef` で起こされる（`Main.lean:5605-5620`）。
- stats の読み取りは `Bridge.queryPodStats`（`Bridge.lean:837-844`）。まず Pod IP への直読（`directAdminRead`）、できなければ `kubectl exec ... /dev/tcp/localhost/12121`。1 回の読み取りは 3 s で打ち切る。
- 既存の「NotReady 連続 6 tick で dead」（`Main.lean:2164`）は、今の自動 failover の下限が約 30 s であることを意味する。**再起動した master の再開は NotReady を待たない**（nonce の変化で検出）ので、追加の費用は「次の tick までの待ち（最大 5 s）+ CAS#1 + E2(a) の stats 読み取り + CAS#2 + map の送達」。窓の設計の見積り（API 書き込み 1 回が本番相当で 0.2〜0.5 s、`design-handover-window-100ms.md:420`）を使えば、**CAS 2 回で +0.4〜1 s、tick の待ちで最大 +5 s**。
- E2(b)（B2 の `terminated.message`）の遅延は kubelet の status 同期（既定 10 s 周期の目安、**未測定**）に支配される。E2(a)（同じ pod UID の nonce の変化）は stats の読み取りだけなので、通常の再起動（container の再起動）では E2(a) が先に成立する。

**影響**: 再開時間は秒〜十数秒。設計 §3.7.5 の「CAS 2 回と map 1 往復の分だけ遅れる」は、**tick の待ち**を含めて書き直す。実測の計画（測定点と期待値）は §6。

### V-T6: 窓（100 ms）への CAS#2 の追加

- 窓の設計の結論: 窓内に API 書き込みが 1 回でも残ると本番相当では 100 ms 級に届かない（+0.2〜0.5 s）（`design-handover-window-100ms.md:339-345, 372-381, 742-746`）。窓の中の API 書き込みを 0 にする案 B が前提で、案 A（窓内に CAS 1 回）は kind 100〜150 ms、本番相当 0.3〜0.6 s が最良の上限。
- 設計 §3.7.3・§8 は CAS#2 を**窓の中**（E1 → CAS#2 → map の発行）に置き、「予算を超えるなら窓を中止」としている。予算は常に超える見込みなので、**計画的 handover が常に中止される**。
- 窓の前に済ませられるもの: CAS#1（予約）。窓の中でしかできないもの: 旧 master の fence（V1 + `fence_report`）の結果が出ること。

**影響（判断が要る）**: Q-T16 の既定「足す」を見直す。選択肢は §8 D5。ここでは決めない（reviewer・ユーザー）。実装段 S3 の前提。

### V-T7 / V-T9: handshake と hint の互換

- `repl_sync_wal` の要求: `<lsn> <master_id> <expected_epoch|-> <max_batches> <max_bytes>` の後ろの語は**無視**される（`op_repl_sync_wal.cc:121-175`。「A source that predates them ignores whatever it does not understand」）。応答の `EPOCH <epoch> <latest_lsn> <incarnation> <master_id>` 行を読む client は 4 語で読み終わる（`:753-790`）。`_follow_strict` の client が失敗するのは語が欠けた場合と行が重複した場合だけ（`:787-800`）。**新しい行**を足したときの旧 client の扱いは、この確認では**未確認**（行頭の語が `EPOCH` でも数字でもないときの分岐を読んでいない）。
- standby・cross-cluster follower・wal-standby は同じ `repl_sync_wal` を使い、外部 follower の判定は peer のアドレスで行う（`:205-208`）。別の handshake は無い。
- `repl_term_query` のような未知の op は旧 flared では `op_error`（V-T1）。

**影響**: handshake の拡張は **要求と `EPOCH` 行の末尾に任意の語を足すだけ**にする。新しい行は足さない（足すなら先に旧 client との E2E）。hint（`repl_term_query`）は G に不要（設計 §3.5）なので**初期の段では実装しない**。`term-race-promote-then-late-positive` の「hint を外しても同じ結果」は既定の構成になる（試験の構成が減る）。

### V-T8: 台帳の CAS

- `status.handovers` の CAS は、`test /status/handoverFence/gen`（窓の世代が `x.gen` のとき）と `test /status/handovers`（読んだ値）と `add /status/handovers` を**1 つの patch**に入れる（`Bridge.lean:722-746`、`casHandoversWith`）。`nodeMoves`・`handoverStops` も同じ型（`:1119-1136, 1143-1182`）。コメントの理由: resourceVersion の test は無関係な status の書き込みのたびに失敗する（`:1125-1129`）。
- resourceVersion の CAS を使うのは**窓の世代**（`casFenceGen`、`Bridge.lean:702-714`）と lease。
- CRD は status のフィールドを宣言している（`helm/flare-operator/templates/crds.yaml:395-509`。`handoverFence`・`handoverStops`・`nodeMoves`）。**宣言の無いフィールドは API server が捨てる**（pruning）。`status` は subresource（`:509-510`）。
- 台帳の線形化: JSON patch は API server が最新の object に適用し、その結果の更新は内部で resourceVersion を条件にするので、**1 つの patch の中の複数の test は同じ object に対して原子的**。`masterTerms` と `handoverFence.gen` を 1 つの patch で test できる。
- `status.handoverFence.gen` は窓の takeover でしか上がらない（`readFenceGen`・`casFenceGen`）。窓の外の操作の leader 証明には使えない（`x.gen > 0` の条件つき）。なお flared は `fence_gen > 0` のとき世代つきでない `history` の旧形式を**拒否**する（`op_history.cc:83-90`）。P7 の leader 証明のために世代を窓の外で install すると、この拒否に当たる。

**影響**: (1) A1 は「同じ CR への**フィールド単位の test つき patch**」と読み替える（resourceVersion ではない）。(2) `status.masterTerms` と、E2(b) の `status.podStops`（`handoverStops` の一般化）を CRD に足す。(3) **leader 世代（設計の `grantedUnderGen`）は一意性の根拠にしない**: 台帳への書き込みは CAS 自体が線形化し、古い leader の書き込みは**フィールドの内容が変わっていれば失敗、変わっていなければ現在の状態に対する正当な更新**になる。古い leader が使う証拠（E1 の F ≥ R、E2 の終了、E3）は単調な事実で古くならない。leader 世代は無駄な書き込みを減らす付加の条件にとどめ、窓の世代の install を P7 のために広げない。

### V-T11: fence-attest と held_term の降格

- `flarectl` は tree に無い（`grep` で設計書以外に出ない）。人の操作の既存の型は、CR の注釈 + 受付 webhook: handover の break-glass は注釈の値に webhook が **SubjectAccessReview** を行い **HMAC の receipt** を付け、receipt の無い値や役割の無い人の値は受け付けない（`Operator/Fence.lean:84-115`、`StateMachine/HandoverFence.lean`）。copy の discard の承認は flared の `copy_discard` + `approvals.log`（`CopyDiscardApproval.lean`）。
- `held_term` の `-` への戻し: V-T3 の `_shift_node_role` の降格経路（Slave・Proxy の両方）。boot shift で Proxy の role が来た場合も含む。

**影響**: E3 は `status` でなく**注釈 + receipt**（既存の型）。誤った attest の窓（設計 §7-2）は webhook の権限で狭まる。`flarectl term fence-attest` は `kubectl annotate` の手順書か薄い wrapper とし、**tool を新設するかは後続**。

### V-T12: quiesce

- 書込関所と在飛行の書き込み: write は `write_section_enter()`（共有ロック、`cluster.cc:2263`）から `post_proxy_write` で forward を積むまで保持し、`reconstruct_node` は `_mutex_write_section` の **write lock** を取って map を差し替える（`cluster.cc:1402-1407`）。writer 優先（`cluster.cc:136-139`、glibc の `PTHREAD_RWLOCK_PREFER_WRITER_NONRECURSIVE_NP`）。`test_map_swap_waits_for_a_write_in_its_section`（`test/lib/test_cluster.cc:285`）が固定している。→ **`repl_term_fence` の quiesce は、同じ write lock を取って bool を立ててから放す**ことで実現できる。
- **上限つきの待ちは今の tree に無い**: `pthread_rwlock_timedwrlock` の使用は無い。追加する。上限を超えたら応答しない（E1 不成立）。
- 窓の `fence_install`（`storage_rocksdb_handover.cc:177-215`）は leader 世代を永続するだけで書込を止めない。窓で書込を止めるのは V1 の適用（write lock の下の map 差し替え）。`fence_report`（`op_history.cc:279-365`）が V1 の適用済みと「自分は master でない」を確認し、forward の在飛行が 0 になるまで `wait_ms` 待つ。応答に `fence_boot`（`reconstruction_boot_id`）を含める（`:345`）。
- 既に flared にある boot id: `stats.cc:106-121` の `reconstruction_boot_id`（`/dev/urandom` 由来の 62 bit、`STAT reconstruction_boot_id`）。

**影響**: (1) E1 の応答に responder の `boot_nonce` を含め、台帳の `from.nonce` と一致するときだけ E1 とする（別の process が答えても E1 にならない）。(2) 計画的 handover の E1 は **V1（term R の Master 以外の行 + F=R の永続）+ `fence_report`**。(3) `repl_term_fence`（窓の外、unplanned 以外の失敗しない経路の fence）は write lock + bool + 上限つきの待ち。(4) 62 bit の `reconstruction_boot_id` を流用するか 128 bit の `boot_nonce` を足すかは実装段で選ぶ（設計は 128 bit。重複の確率は問題にならないが、**名前を分ける**: `reconstruction_boot_id` の意味を変えない）。

## 3. V-T13 ゲート（必須）: E2(b)「旧 incarnation の終了」の仕様

**原則**: E2 は「旧 holder の process が**二度と書かない**」ことの証拠。**確認できないものは成立しない**。不明（読めない・古い・食い違う）は E2 不成立で、partition は `fencing` のまま。NotReady・node の障害・pod の不在・同名 pod の UID 違いは、どれも**終了の証拠ではない**（process は分断された node で動き続けうる）。

### 3.1 incarnation の束縛（何に何を結ぶか）

operator が nonce を読むとき、**1 回の stats の応答**から次の 2 つを一緒に取る（flared が出す。V-T12 の `boot_nonce` と既存の `pod_uid`、`op_stats.cc:498-499`）:

```
bound = { podUid = STAT pod_uid, nonce = STAT boot_nonce }
```

- `pod_uid` は flared の環境変数（downward API の `metadata.uid`）で、**その process が動いている pod の UID**（`helm/.../flare-cluster.yaml:516-526`、`storage_rocksdb_handover.cc:74-79`）。応答の中の 2 つの値は同じ process が同時に出すので、**nonce と pod UID の対応は 1 回の読み取りで確定**する（sandwich の読みは要らない）。
- `pod_uid` が `-`（未設定）、または K8s API の pod の UID と違う応答は、bound にしない（Master 行を出さない。§5.4 の「stats を読めない node」と同じ扱い）。
- bound は **CAS#1 より前に台帳へ記録**する（`fencing.from = {holder, term, podUid, nonce}`）。E2 の判定はこの記録に対してだけ行う。

flared が追加で行うこと（実装段 S0）: 起動時に nonce を生成したら、**listen の前に** `terminationMessagePath`（既定 `/dev/termination-log`）へ `boot_nonce=<hex>` を 1 行書く。container ごとに kubelet が作る別のファイルなので、その container（その process）の終了報告にだけ載る（K8s の仕様に基づく。**この Pod では未測定**。S3 の kind E2E で `kill -9` 後の `lastState.terminated.message` を確認する）。pod の template は `terminationMessagePath` / `terminationMessagePolicy` を指定していない（既定の `File`）。`exec flared` で flared が container の PID 1（`flare-cluster.yaml:546, 553`）なので、container の終了 = process の終了。

### 3.2 E2 の成立条件（どれか 1 つ。それ以外は不成立）

| 記号 | 条件 | 読むもの | 備考 |
|---|---|---|---|
| **E2(a)** | **同じ `podUid`** の flared が、`nonce_H` と**異なる** `boot_nonce` を、**この読み取りの応答の `pod_uid` が `bound.podUid` と一致**して返した | stats（Pod IP 直読または exec） | pod UID の一致を必須にする（A5 の破れ対策。別の UID の pod の nonce が違うのは何の証拠でもない） |
| **E2(b-1)** | その pod の container `flared` の `state.terminated.message` または `lastState.terminated.message` の**前後の空白を除いた全体が** `boot_nonce=<nonce_H>` | pod の `status.containerStatuses[name=="flared"]` | 終了は不可逆な事実。別の incarnation の message、空の message、別の UID の pod の message は不成立 |
| **E2(b-2)** | `bound.podUid` の pod を **kubelet 自身が** DELETE した（`username == system:node:<spec.nodeName>`、対象 pod が terminating）ことを node guard が記録している | `status.podStops[]`（`handoverStops` の一般化） | 既存の機構（`NodeGuard.kubeletConfirms`、`Main.lean:810-830`）。kubelet は container の停止と volume の解放の後にしか pod を削除しない |

`E2(b-1)` と `E2(b-2)` が**唯一の kubelet 由来の証拠**。人の判断は E3、旧 holder の応答は E1。

### 3.3 読む K8s のフィールド（これだけ）

| 対象 | フィールド | 用途 |
|---|---|---|
| Pod | `metadata.uid` | bound との一致（E2(a) の応答の pod_uid と、E2(b) の pod の同一性） |
| Pod | `status.containerStatuses[?(@.name=="flared")]` の `state.terminated.{message}`、`lastState.terminated.{message}` | E2(b-1) |
| Pod | 同 container の `containerID`・`restartCount`・`state.terminated.{containerID,exitCode,finishedAt}` | **台帳の証拠欄に書き写す**（監査）。判定には使わない（message が束縛するため） |
| FlareCluster | `status.podStops[]` の `{key, uid, at}` | E2(b-2) |
| stats | `boot_nonce`、`pod_uid`（1 回の応答の中の 2 つ） | bound、E2(a) |

**読まない（成立に使わない）**: Pod の `status.phase`・`status.reason`・`conditions`（Ready 他）・`deletionTimestamp`、`status.containerStatuses[].ready`、**node の `Ready` 条件・taint・lease・node object の有無**、pod の不在、同名 pod の別 UID、StatefulSet の状態、`initContainerStatuses`。container は**名前**（`flared`）で引く。今の `containerStatuses[0]`（`Bridge.lean:136`、`Main.lean:2067`）は index 指定なので、sidecar が入ると別の container を読む。E2 には**使わない**。

### 3.4 鮮度の確立

1. **証拠は単調**: `terminated` は container 単位で不可逆、kubelet の DELETE も戻らない。古い観測は「成立する」側には誤らず、「まだ成立しない」側にだけ遅れる。誤りの出口は **bound の束縛**（§3.1）と**読み取りの失敗の扱い**に限る。
2. **API の直読**: E2(b) の読み取りは `kubectl get pod <name> -o json`（resourceVersion を指定しない = etcd の quorum read）。`listFlaredPodsE` が持つキャッシュ（`podsListedRef`・`podAddrRef`、`Bridge.lean:112-153`）、watch、informer を**使わない**。
3. **台帳に残す**: 成立した証拠は `evidence.detail` に `{podUid, containerID, restartCount, resourceVersion, observedAtMonoMs, message | stopRecordAt}` を書く（CAS#2 の中）。
4. **失敗は不成立**: API の読み取りの失敗・タイムアウト・JSON の解析失敗・`flared` container の欠落・`podStops` の読み取りの失敗は **`unknown`**（E2 不成立）。`fencing` のまま、次の tick で再試行。`unknown` を `notEnded` と同じに扱う（どちらも先へ進めない）。
5. **bound が無い・不一致**: nonce を読めなかった holder、`pod_uid` が `-` の flared（旧 image・`POD_UID` 未設定の Provision 経路。`Migration/Provision.lean:283-287` は設定する）は、E2 が**成立しない**（E1 か E3 だけ）。

### 3.5 否定の事例（実装段で必ず試験にする）

| 状況 | 判定 |
|---|---|
| node が NotReady、pod の container は `state.running` のまま報告されている（kubelet が止まった） | **不成立**（process は動いている） |
| node controller が pod を NotReady にし、taint の eviction で `deletionTimestamp` が付いたが kubelet が応答しない | 不成立（`podStops` に無い） |
| pod が force delete された、または node の削除で PodGC が pod を消した（pod object が無い） | **不成立**（A3b の E2E と同じ。旧 process は分断された node で動きうる） |
| 同名の pod が**別の UID**で作り直された | 不成立（旧 UID の kubelet の削除が記録されていなければ） |
| pod の `phase` が `Failed`・`Unknown`、reason が `NodeLost` など | 不成立（phase は kubelet 以外が書きうる） |
| container が `terminated` だが message が空、または別の nonce | 不成立（どの incarnation か束縛できない） |
| `terminated` だが `bound.podUid` と違う pod の観測 | 不成立 |
| API 不通・timeout・解析失敗 | `unknown`（不成立） |
| `flared` という名前の container が無い | `unknown` |
| `podStops` に別の UID の記録しか無い | 不成立 |
| kubelet の削除に見えるが、username が `system:node:<別の node>`、または pod が terminating でない（`kubeletConfirms` の条件） | 記録されない（不成立） |
| E2(a): 同じ pod の応答だが `pod_uid` が `-`、または bound と違う | 不成立 |
| E2(a): 同じ UID・同じ nonce | 不成立（終了していない） |

**固定した試験**: `FlareOperatorTests/UnitTestsMasterTermPreimpl.lean`（参照モデル `incarnationEnded` と上の表のうち E2(b) の行。`kubeletConfirms` の否定の事例）。実装段はこのモデルを `StateMachine/` へ移し、同じ表を維持する。E2(a) の行は実装段で stats の解析とともに足す。

### 3.6 設計の改訂が要る箇所

- §3.7.3 の E2 の記述を上の表に置き換える（(b) は B2 と B3 の 2 つ）。「kubelet が `nonce_H` の container の終了を報告」は、`terminated.message` が nonce を名乗る形で定義する。
- §5.1 の `from` に `podUid` を足す。§3.7.3 の E2(a) に「同じ pod UID」を足す。
- §3.8: E3 の `fencing.from` の一致に `podUid` を含める。
- §9.3 `term-failover-unplanned-n2` に、container の `kill -9` で `lastState.terminated.message` が nonce を含むこと、kubelet の削除の記録（`podStops`）が付くことを確認する項を足す。`term-zombie-unreachable-master` に、node の NotReady・pod の force delete で E2 が**成立しない**確認を足す。

## 4. 今、同等の証拠なしに昇格する経路（P7 で挙動が変わるもの）

すべて operator が**自分の判断**で Master 行を変える経路。P7 の後は、どれも台帳の列（CAS#1 → E1/E2/E3 → CAS#2）を通り、**証拠が無ければ `fencing` のまま止まる**。

| # | 経路 | 場所 | 今の昇格の根拠 | P7 での変化 |
|---|---|---|---|---|
| P-1 | **dead 検出 → slave の昇格**（未計画 failover） | `handleFailoverWithPromotionSingleKey`（`K8sReconciler.lean:455-501`）、FSM の呼び出し `:1839, :2054`。dead の定義 `detectDeadNodesPure`（`:1258-1265`） | (i) pod が live のリストに無い、(ii) **NotReady が `FLARE_UNREADY_DEAD_CYCLES`（既定 6）tick 続く**（`Main.lean:2164-2205`）、(iii) **operator から届かない probe が 3 回**（`UnreachableNode.lean:30-60`、`Main.lean:2188-2200`）、(iv) `duplicateDownRef` | **(i)(ii)(iii) だけでは昇格しない**。E1（届けば fence）か E2（§3）か E3 が要る。到達不能な旧 master は partition が停止（ユーザー決定）。`unhealthyMastersKept`（`:1213`）が「後継がいなければ master を残す」今の規則は、**「証拠がなければ残す」に一般化** |
| P-2 | **masterless の補充** | `promoteMasterlessPartition(s)`（`K8sReconciler.lean:1463-1585`）、呼び出し `:1908, :2055` | master 行が無い partition に、live の slave / 最新の copy を昇格（旧 master が戻らない・全員再起動など） | 旧 holder が「居ない」（台帳に前の holder が無い初回）を除き、**前 holder の fence 証拠が要る**。全 pod 再起動は E2(a)（nonce の変化、同じ UID）で自動 |
| P-3 | **登録時の自動割当**（proxy → master、zombie guard で live の Active slave を昇格） | `autoAssign`（`Reconciler.lean:238-345`）、呼び出し `Reconciler.lean:553`、`K8sReconciler.lean:1365-1375`、`Main.lean:2054`、TCP の fast path（`Server/TcpServer.lean:221`） | master が居ない partition に登録してきた node。P0 の fast path は operator の in-memory の判断で即時 | Master 行は台帳の `active` の写像だけ。fast path が Master 行を作る経路を**削除**（proxy 登録は proxy のまま。割当は列を通る） |
| P-4 | **graceful drain**（Terminating の master を降格して slave を昇格） | `handleDrainWithPromotionSingleKey`（`K8sReconciler.lean:529-561`）、呼び出し `:1849` | 旧 master は**まだ動いている**のに、同じ map で降格と昇格を行う（fence の確認なし） | E1（旧 master が生きているので `repl_term_fence` が通る）を取ってから昇格。取れなければ drain は master を残す（今も「後継が無ければ残す」の形） |
| P-5 | **計画的 handover**（窓・continuation） | `Handover.lean:669-690`、`Operator/Handovers.lean`、`Main.lean:3300-3390` | 窓の fence（世代・pod UID・kubelet の stop）で保護されるが、term は無い | term を CAS#1 で予約し、E1 = V1 + `fence_report`。CAS#2 の位置は §8 D5 |
| P-6 | **旧 master の再起動**（登録で Slave/Prepare に戻る、または master のまま戻る） | `Reconciler.lean` の NodeAdd の rejoin、`autoAssign` の zombie guard | 同じ term の継続（再起動した旧 master は map の Master 行で再開） | 再主張を禁止（`T > F`）。再起動のたびに新しい term（E2(a)） |
| P-7 | 旧実装の `handleFailover`（legacy） | `Operator/Base.lean:155-190`、`Reconciler.lean:284-302` | legacy の FSM 外の経路 | 同上（今も呼ばれるかは実装段で確認し、使われていなければ削除） |
| P-8 | 重複 master の修復（demote のみ） | `demoteDuplicateMasters`（`K8sReconciler.lean:598-618`） | 昇格はせず降格だけ | 台帳に `active` が 1 つしか無いので、重複が出たら**台帳の holder 以外を降格**（reduce-only のまま） |

P-1 の (ii)(iii) が、ユーザー決定（「到達できないノードを master にしちゃだめ」）が止める対象。`UnreachableNode.lean` の冒頭コメントの「master は到達できる後継があるときだけ down にする」は、**後継を昇格する**ことまで含むので、P7 後は「down にしてよいのは証拠が揃ったとき」に改める。

## 5. 実装が触る場所

### 5.1 flared（C++）

| 場所 | 変更 |
|---|---|
| `src/lib/cluster.h:115-137`（`node`） | `term`・`ack` を**非 serialize のメンバ**として追加（`serialize()` は変えない）。`:217`（`_promotion_refused`）の隣に `authority` 状態 |
| `src/lib/cluster.cc:183-251`（`node::parse`） | 末尾の `term=` / `ack=` を任意項として読む（無ければ 0 / 空）。互換は §2 V-T1 の試験で固定済み |
| `src/lib/cluster.cc:1544-1700`（`_reconstruct_node`） | **map 適用ごと**に R1・R2・R5 を評価（差分に依存しない）。`_node_map = nm`（`:1653`）の後、write lock の下 |
| `src/lib/cluster.cc:2933-3080`（`_shift_node_role`） | role の有効化の前に term の永続（synced batch）。降格の batch（`held_term = -`、F の更新）を `:2980` より前に |
| `src/lib/cluster.cc:1802-1853`（boot shift） | `undecided` の間は pending を保つ（今は拒否で 0 を返し pending が消える） |
| `src/lib/cluster.cc:2128, 2286, 2294` | 関所の bool（§2 V-T4）。prepare の扱いを決める |
| `src/lib/cluster.cc:1402-1407` | `repl_term_fence` の quiesce の再利用（timed write lock を新設） |
| `src/lib/storage_rocksdb.{h,cc}`（`:100-121`、`:1808-1846`、`:6793-6850`） | term の記録（§2 V-T2 の置き場所）、`read/write/clear`、`WriteBatch` の合流 |
| `src/lib/storage_rocksdb_handover.cc` | `history_on_promotion`（`cluster.cc:3046`）との順序（term の永続が先） |
| 新規 `src/lib/op_term.{h,cc}` と `src/flared/op_parser_text_node.cc:169-181`（dispatch） | `repl_term_fence <p> <R>`（冪等・単調・quiesce・boot_nonce つきの応答） |
| `src/lib/op_history.cc:279-365`（`fence_report`） | 窓の E1 に `F` と `boot_nonce` を載せる（行を足すのでなく、既存の `STAT` に追加） |
| `src/lib/op_stats.cc:136-137, 333, 498-499` | `boot_nonce`、`master_term_seen_<p>`、`term_cap`、`authority_state`、`serving_term_<p>` |
| `src/lib/stats.cc:106-121` | `boot_nonce`（128 bit、`reconstruction_boot_id` とは別名） |
| `src/flared/flared.cc:344-366, 454` | nonce の生成と `/dev/termination-log` への書き込みを listen の前に |
| `src/lib/op_repl_sync_wal.cc:121-175, 753-790` | 初期の段では変更しない（handshake は後続）。変更するなら末尾の語だけ |
| `test/lib/test_cluster.cc`・`test_storage_rocksdb.cc`・`test_op_history.cc`・新規 `test_term_decide.cc` | §7 |

### 5.2 operator（Lean）と配備物

| 場所 | 変更 |
|---|---|
| 新規 `StateMachine/MasterTerm.lean` | 台帳の状態機械（`active → fencing → active`）、証拠の分類（E1/E2a/E2b/E3 = §3 のモデルを移す）、不変条件（term の単調、1 term 1 holder、Master 行は `active` の写像）と証明・単体試験 |
| `K8s/Bridge.lean:686-790, 1119-1182` を型に | `casMasterTerms`（`test /status/masterTerms` + 必要なら `/status/handoverFence/gen`、`:722-746` の形）、`readMasterTerms`、`podStops` の読み書き（`handoverStops` と同形、`:1143-1182`） |
| `K8s/FlareCluster.lean`（status の型）、`helm/flare-operator/templates/crds.yaml:395-509` | `status.masterTerms`・`status.podStops`・`status.masterTermGate` の宣言（宣言が無いと pruning で消える） |
| `Main.lean:810-830`（webhook の kubelet 確認） | `relevant` を「開いている handover の successor だけ」から「flared の全 pod」に広げる（`podStops` に記録）。CAS が失敗したら 429 で kubelet に再試行させる今の形を保つ |
| `Flare/Protocol.lean:103-107`（`serializeNode`）、`Main.lean:961`（`serializeNodeMap`）、`Server/TcpClient.lean:140-189` | Master 行に `term=`・`ack=` を台帳の `active` の写像から出す。ConfigMap の map にも同じ形で保存 |
| `Main.lean:2630-2660`（`commitClusterState`）と FSM の昇格点（`K8sReconciler.lean:455-565, 1463-1585`、`Reconciler.lean:238-345`、`Server/TcpServer.lean:221`） | §4 の P-1〜P-8 を台帳の列へ。`mergeClusterState` が Master 行を作らない形に |
| `Main.lean:2063-2073`（`podIdentityNow`）、`Bridge.lean:136` | container を名前で引く pod の読み取り（E2(b-1)）。API の直読 |
| `Operator/Fence.lean`、`StateMachine/HandoverFence.lean` | E3 の注釈 + receipt（同じ型） |
| `Operator/Handovers.lean`、`StateMachine/Handover.lean:669-690`、`HandoverDrive.lean` | 計画的 handover の CAS#1・E1・CAS#2 の位置（§8 D5） |
| `StateMachine/UnreachableNode.lean`、`K8sReconciler.lean:1213`（`unhealthyMastersKept`） | 「証拠なしに残す」への一般化 |
| `helm/flare-operator/templates/flare-cluster.yaml:499-560` | `POD_UID` の維持（既存）。`terminationMessagePath` を明示するかは実装段で判断（既定のままでよい） |
| `E2E/Tests/` | §9.3 の試験。`HistoryContinuation.lean:628-734` の kubelet 確認・force delete の試験が型 |

## 6. 実測の計画（この Pod ではクラスタが無く未実施）

| 項目 | 測定点 | 段 | 期待 |
|---|---|---|---|
| V-T5 / V-T10 再開時間 | t0 container 起動、t1 nonce の最初の読み取り、t2 CAS#1、t3 証拠（E2a）、t4 CAS#2、t5 map の受理、t6 serving | S2 の E2E `term-restart-*` | 秒〜十数秒。tick の待ちが支配（最大 5 s） |
| E2(b-1) の遅延 | container の `kill -9` → `lastState.terminated.message` が API に出るまで | S2（B2 の実挙動の確認も兼ねる） | kubelet の status 同期の周期（未測定）。**message が nonce を含むこと**を必ず確認 |
| V-T6 窓 | CAS#2 を窓に入れた場合の窓の長さの分布（kind・本番相当の API 遅延を `tc` で注入） | S3 の前（§8 D5 の判断の材料） | 100 ms 級を外す見込み（窓の設計の見積り） |
| V-T12 quiesce の上限 | 書込負荷の下での `repl_term_fence` の応答時間 | S1 | write lock の待ち（`test_map_swap_*` と同形） |

## 7. このコミットが足した試験（事実の固定。実装に接続していない）

| 試験 | 固定する事実 | 実行 |
|---|---|---|
| `test/lib/test_cluster.cc` `test_node_line_trailing_items_are_not_read` | V-T1: `node::parse` は `thread_type` の後を読まない（`term=` / `ack=` つきの行が通り、必須項の欠落は `-1`） | **未実行**（この Pod に cutter が無い。CI で実行される。コンパイルの確認もしていない） |
| `test/lib/test_storage_rocksdb.cc` `test_reserved_keys_are_an_exact_list_not_a_prefix` | V-T2: `is_reserved_key` は完全一致（term のキーを足すと最初の assert を変える） | **未実行**（同上） |
| `flare_operator/FlareOperatorTests/UnitTestsMasterTermPreimpl.lean`（`UnitTests.lean` から呼ぶ） | V-T1（operator の `node add` / `node sync` の解析）、V-T13（E2(b) の参照モデルと否定の事例、`kubeletConfirms` の否定の事例） | **実行済み**（`kjob lake exe flare_unit`: 1545 件 ok、本件の 12 件を含む） |

実装段で足す試験（設計 §9 に加えて、本書の発見に対するもの）:

- `term_decide`（R1〜R5）の網羅表（cutter）に、**同じ role の次の map で `undecided` が再判定される**行（F4）。
- `term-downgrade`（V-T2 の置き場所の決定に従う）。
- `repl_term_fence` の timed lock（上限超過で応答しない）、応答に `boot_nonce`。
- E2(a) の pod UID 不一致の否定、`terminated.message` による E2(b-1)。
- CRD の pruning（宣言が無いと `masterTerms` が消える）を kind の E2E で確認。

## 8. 設計への改訂案（実装段の前に reviewer / ユーザーの判断を要するもの）

| # | 内容 | 推奨 | 判断者 |
|---|---|---|---|
| D1 | term の記録の置き場所（V-T2）。`flare_repl_meta` 列族 か、予約キーのまま downgrade を禁止するか | **列族**（旧 binary の挙動が今と同じ） | reviewer |
| D2 | `node add` に nonce を足さない（V-T1）。stats のみ | 確定でよい（C++ flarei が拒否する事実） | 報告のみ |
| D3 | map 適用ごとの再判定と、`authority_state` を `_promotion_refused` と分ける（V-T3） | 確定でよい（実装の必須事項） | 報告のみ |
| D4 | prepare 側の master を P7 の範囲に含めるか（V-T4） | **含めない**（同時に 1 つ、forward を受けるだけ）と明記し、E2E に「prepare の master が term 外で書けないこと」を足す | reviewer |
| **D5** | **計画的 handover の CAS#2 の位置（V-T6、Q-T16）**。(A) 窓の中に置く: 窓は本番相当で +0.2〜0.5 s、100 ms 級を外す、予算超過での中止が常態。(B) **`to` を固定した予約（`fencing(R, to=H', locked)`）を窓の前の CAS#1 で行い、窓の中は E1 を operator が保持したまま V2 を出し、CAS#2 は窓の後（監査の記録）**: Master 行の不変条件が「確定した `active` の写像」から「`locked` な `fencing` の `to` で、公開者が E1 を保持している」に緩む。新しい leader は `fencing(locked)` を見たら E1 を取り直す（冪等、F ≥ R は単調）。`locked` の間は retarget を禁止する。(C) 計画的 handover は P7 の初期の段の範囲外とし、窓は今のまま（term を使わない経路を残す）→ 計画的 handover と未計画の failover の間に抜けが残る | **(B)** を reviewer が検討。(A) は窓の価値を壊す。(C) は G を主張できない範囲が残る | reviewer → ユーザー |
| D6 | hint（`repl_term_query`）と handshake の拡張を初期の段で実装しない（V-T7、V-T9） | 実装しない | 報告のみ |
| D7 | E3 は注釈 + webhook の receipt（V-T11）。`flarectl` は新設しない | そうする | reviewer |
| D8 | E2 の仕様（§3）、特に B2（`/dev/termination-log` に nonce）を一次証拠にすること | 採用 | **reviewer（V-T13 のゲート）** |
| D9 | leader 世代を P7 の一意性の根拠にしない（V-T8） | そうする（窓の世代の install を広げない） | reviewer |

## 9. 実装の段の計画

各段は**単独で出荷でき、term が 0 のままなら今と同じ挙動**であることを段の完了条件に含める（ratchet、設計 §6.1）。各段の終わりに reviewer。

| 段 | 内容 | 完了条件 |
|---|---|---|
| **S0a flared（inert）** | `boot_nonce`・`pod_uid` の stats、`/dev/termination-log` への nonce、`node::parse` の `term=`/`ack=`、term の記録（D1 の置き場所）の read/write と `WriteBatch` への合流、純粋関数 `term_decide`（R1〜R5）。**どこにも接続しない**（F = 0 のまま、関所に効かない） | cutter: `term_decide` の網羅表、記録の永続・破損、`node::parse` 互換、既存の flared_unit が不変。kind: 既存 E2E が不変 |
| **S0b operator のモデル** | `MasterTerm.lean`（台帳の状態機械・証拠の分類・不変条件）、CRD の宣言、`podStops` の記録（webhook の拡張）。**map に Master 行の term を出さない**（gate 閉） | Lean 単体 + 証明（単調・一意・遷移の網羅）、§3.5 の否定の事例すべて、CRD の pruning の E2E、webhook が全 flared pod の kubelet 削除を記録（429 の再試行も） |
| **S1 flared の接続** | `_reconstruct_node` の map ごとの評価、関所への畳み込み、`repl_term_fence`（quiesce、timed lock、nonce つき応答）、降格の batch、boot shift の pending。**term > 0 の map が来ない限り不変** | flared 単体 + 手で作った map による結合（operator なし）: `term-restart-stale-map`・`-no-reclaim`・`-wrong-master`・`term-fence-inflight-writes` の flared 側。`pre_proxy_*` の関所が bool 1 回であること（V-T4） |
| **S2 operator の台帳と未計画 failover** | CAS#1 / 証拠 / CAS#2、Master 行を台帳の写像だけにする、§4 の P-1〜P-4・P-6・P-8 を列へ、ゲート（`masterTermGate`、`count_cap` 型）、E3（注釈 + receipt）、alert / condition。**ゲートが閉じている間は今と同じ** | §9.3 の E2E のうち未計画・再起動・全再起動・leader 交代・台帳の巻き戻し・zombie・paused・attest・混在・rollout の順序・同時実行の 3 点。再開時間の実測（§6） |
| **S3 計画的 handover の接続** | D5 の判断に従い、P-5 を列へ。窓の予算の実測（§6） | `term-handover`（予算が守られる、または中止で書込が失われない）、窓の E2E が不変 |
| **S4 legacy の初回採用・追跡** | R3 の legacy の初回採用、S2 の追跡（全 copy の `master_term_seen` が台帳と一致）、旧 image の拒否 | `term-mixed-version`、`term-rollout-order` |
| **S5 有効化の承認** | 実装・有効化は別承認（設計の冒頭）。reviewer が §4 の挙動変更の一覧を受理 | — |

実装の順序の根拠: S0 は挙動を変えないので先に入れてよい。S1 は S0 の純粋関数と記録に依存。S2 は S0b と S1 の flared に依存（operator が先に term を出しても旧 flared は無視するだけで害は無いが、保護されたと誤解させるのでゲートが拒否する、設計 §6.2）。S3 は D5 の判断待ち。

## 10. 確認していないこと（正直に）

- クラスタを使う実測（V-T5・V-T6・V-T10 の時間、V-T13 の B2 = `terminated.message` に nonce が載ること、kubelet の status 同期の周期、kubelet の DELETE の順序の保証）。**いずれも K8s の仕様の理解に基づく推論**で、この Pod では確認していない。S2・S3 の E2E で確認する。
- 追加した C++ の試験 2 件のコンパイルと実行（cutter が無い）。既存の試験の書き方に合わせたが、CI の結果が正。
- V-T7 の「新しい行を足したときの旧 client の扱い」。
- 窓の `fence_report` を E1 として再利用する場合の、term の F の永続との順序の細部（S3 で詰める）。
