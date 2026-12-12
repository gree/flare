# flared の master 権限の鮮度ゲート: partition ごとの単調な master term（P7、設計のみ・改訂 4）

> **状態**: 設計のみ。コードは変えない。設計の承認・実装の開始・有効化は**別々の承認**（P6 と同じ）。
> **基準**: `design/old-master-continuation` の HEAD `2c18edf8` の §4.2.1b（今の flared の挙動のコード確認）と §4.2.1b.4（P7 のスケッチ）。
> **関連**: `design-old-master-continuation.md`（P6。`__flare_repl_copy_state`、`left_guard`、R-FROZEN、R-U）、`design-handover-window-100ms.md`（fence 世代）、
> `design-authoritative-history.md`（history `gen`）、`design/durable-key-count` の `design-durable-key-count.md`（予約キー、`count_cap` ゲート）。
> **起票**: P6 §4.2.1b.3 の Q-O。

> **改訂 4（reviewer: 非悪意の TOCTOU。ユーザー決定 2026-12-12 を反映）**
> 1. **脅威モデルを明示した（§0.1）**: 悪意ある偽造と認証は**範囲外**（flare はどこにも認証を持たない）。**署名（旧 §15）は採用しない**。旧 §14・§15 は**付録 A・B（採用しない）**に下げた。対象は非悪意の障害（operator の bug・古い／遅れた map・誤接続・分断・並行実行）。
> 2. 改訂 2 の「全 copy 確認」（§3.7）は、確認の**後**に起きる遷移を防げない（TOCTOU）ので**廃止**した。reviewer の例: 旧 master M1（held=T）の再起動後に全 copy が「競合なし」と答え、直後に新しい保持者 M2 が (e2) の hint だけで T+1 を適用して serve し、M1 も先の肯定応答で serve する。challenge の echo は応答の新しさを示すが、問い合わせの後に遷移が無いことは示さない。
> 3. 代わりに **割当を operator の台帳の 1 回の排他的な遷移（CAS）に直列化**した（§3.7、§5）。(i) **Master の割当は毎回、台帳の CAS が新しい term を ちょうど 1 つの holder に発行**し、その holder の**boot の後**（boot nonce の ack）に限る。(ii) copy は**その列で受け取った term の下でしか** serve しない。(iii) **再起動した旧 master は旧 term を再主張できない**（`T > F` の厳密な比較だけ。継続の経路を削除）。(iv) 起動したまま到達できない旧 master（zombie）がいる間は、**新しい holder に term を与える前に旧 holder の fence 証拠**（旧 holder の fence 報告、旧 incarnation の終了の観測、人の判断）を要求する。時間（lease）は安全の根拠にしない。
> 4. 同時実行の E2E（reviewer の 3 点）を §9.3 に追加した。

## 0. 結論

### 0.1 脅威モデル（明示）

- **範囲内（非悪意の障害）**: operator の bug・古い leader の動作・台帳の競合、古い／遅れた／重複した／順序の入れ替わった map、誤った接続（旧 master・旧 slave への接続、古い proxy 経由）、network 分断、process の停止・一時停止（SIGSTOP・VM 停止・GC）・crash・再起動、operator・flared・client の並行実行、人の運用ミス（ただし §7 に限界として列挙）。
- **範囲外**: **悪意ある偽造と認証**。map・`ack`・peer の応答・`term_attest` 等のどの内容も、**誠実だが古い可能性がある**ものとして扱う。偽造者に対する防御は無い（flare に認証が無いので、足すなら別の設計。付録 B に検討した署名案を「採用しない」として残す）。
  侵害された pod・operator、Byzantine な障害も範囲外。
- したがって安全性の議論は**順序と鮮度**（stale / reorder / TOCTOU）について行い、「その内容が本物か」は問わない。

### 0.2 保証と限界（この版の主張）

**保証（G）**: §0.1 の障害の下で、かつ前提 A1〜A5（§3.7.1）が成り立つとき、**partition p について「Master として serve・write を受けてよい」状態の copy は同時に高々 1 つ**。
その理由は 2 点だけである（flared 同士の通信に依存しない）:
1. **term の一意性**: 台帳の 1 レコードに対する CAS が各 term を 1 つの holder にしか発行しない（§5.2）。copy は発行された term の下でしか serve しない。再起動で term の下での serve を継続する経路は無い。
2. **旧 holder の fence が新 holder の serve より先**: 台帳は、新しい term を新 holder に渡す前に、**旧 holder がその term の下で書けなくなったこと**の証拠を記録する（§3.7.3）。

**限界（正直に）**:
- 旧 holder が**起動したまま到達できない**（分断・停止・node 障害）場合、**証拠が得られるか、人が判断するまで新しい master を作らない**。partition は書込不可になりうる（今の自動 failover より可用性が下がる。§3.7.5）。旧 master に到達できる client は、その間も書ける（master は 1 つのまま）。
- **人の判断（fence attest）が誤っている**（実は旧 master が生きている）場合は二重 master になりうる。旧 master が次の map を適用するまでの窓（§7-2）。
- **台帳そのもの（etcd）が巻き戻る**場合は、copy の観測値で検知して halt する範囲まで（§7-3）。
- operator が**CAS を通して**誤った割当を出した場合（bug・誤った promotion evidence）は止められない（§7-1）。
- **async replication の損失**（旧 master が受けて未複製の書き込み）は今のまま。P7 は「二重の master」を止めるもので、failover 時の損失を無くさない。

### 0.3 要約

1. **今の flared は、再起動した旧 master に古い map か誤った Master 割当が届くと、書き込み可能になる**（P6 §4.2.1b の表。`_shift_node_role` は `promotion_forbidden` と partition binding しか見ず、書込関所は「map が自分を master と言う」だけを見る）。
   修正は **flared 側の鮮度ゲート**でなければ入らない（権限の源が index だけで、flared に独立した検査が無いため）。
2. **既存の単調な値のうち、そのまま term に使えるものは無い**（§1.2 の表）。新しく **partition ごとの `master_term`**（uint64、operator の台帳が CAS で発行）を足す。
3. **term は「権限を足さない」**: flared は term を使って**拒否・停止の方向にだけ**判断する。term が高い・新しいことは、Master になる必要条件であって十分条件ではない
   （既存の `promotion_forbidden`・binding・operator の promotion evidence は全部残る）。
4. **規則の核**（§3、精密な定義は §3.2・§3.7）:
   - map の term が自分の既知の term（永続した floor と、この process が見たもの）より**小さい**map は stale として、その partition について**適用しない**。
   - **Master を適用してよいのは、`T > F`（厳密に新しい term）かつ、その term の割当が今回の boot の nonce の echo（`ack`）つき**のときだけ。**`T == F` の継続は無い**（再起動した旧 master は、operator が新しい term を発行するまで serve しない）。role の適用と同じ synced batch で term を永続してから role を有効にする。
   - 条件を満たすまで**非 serving**（今の `_promotion_refused` と同じ関所。追加の per-write 費用なし）。
5. **operator 側の直列化（§5）**: Master の変更は台帳の 1 レコード上の状態機械（`active → fencing → active`）で、各遷移が CAS。新しい term は**旧 holder の fence 証拠**を記録した遷移でしか新 holder に渡らない。map の Master 行は**台帳の確定した `active` の写像**に限る。
6. **peer の応答は権限の根拠にしない**: §3.5 の hint は reduce-only の補助（メモリのみ）で、削っても保証は変わらない。
7. **有効化はフラグでなくデータの棘（ratchet）**: flared が一度でも term > 0 を永続したら、その partition は以後 term 必須。operator は `count_cap` と同形の**ゲート**で有効化する。実行時のフラグは無い。
8. **規模**: write 1 件あたりの追加費用は**ゼロ**（既に読んでいる bool 1 個）。term の永続は master が変わるときの synced batch 1 回。master の再起動は台帳の CAS 2 回と map 1 往復の費用が増える（§3.7.5、§8）。


## 1. 今の事実と、既存の単調な値の調査

### 1.1 今の挙動（P6 §4.2.1b の再掲と追加確認）

P6 §4.2.1b の表のとおり。この設計で特に使う事実（基準 `2c18edf8` の `src/lib/cluster.cc`）:

- `_reconstruct_node` は `get_node_map_version() > 0 && current > incoming` のときだけ map を無視する（`cluster.cc:1552`）。**flared は map version を永続しない**（`_node_map_version(0)`、`cluster.cc:93`）ので、
  **再起動した flared の最初の map は version にかかわらず無条件に受理される**。「それ以降の単調性」だけがある。
- `node` の wire 形式は `NODE <name> <port> <role> <state> <partition> <balance> <thread_type>`（`Protocol.lean:104`）。`node::parse` は `thread_type` を読んだ後の残りを**読まない**（`cluster.cc:183-251`）。
  したがって**行末に項を足しても旧 flared は無視する**（互換の根拠。**binary 形式の index プロトコルの扱いは V-T1 で確認**）。
- `flare_operator` は K8s 版の index で、node map を ConfigMap `{cr}-node-map` に永続し、`nodeMapVersion` は**未計画の変更ごとでなく、収束していない間は毎 tick** 増える
  （`commitClusterState`、`Main.lean:2600-2660`）。map の version は「新しさ」だけを表し、**master の交代とは無関係**。
- operator は `NodeMapRecovery` で、ConfigMap が失われたとき **halt / 人の判断**にする（`NodeMapRecovery.lean`、`FLARE_NODE_MAP_RESET`）。**台帳（CR status）が巻き戻る事故の既存の検知は、node map については持つが、master の権限については持たない**。

### 1.2 既存の単調な値は term に使えるか

| 候補 | 単位 | 永続の場所 | 単調の範囲 | term に使えない理由 |
|---|---|---|---|---|
| `node_map_version` | クラスタ全体 | operator: ConfigMap。flared: **メモリのみ** | operator の 1 つの ConfigMap の中。tick ごとに増える | master の交代と無関係に増える。flared のコピーに永続されない。flared の再起動で 0 に戻り、最初の map は無条件受理。ConfigMap を失う / `NODE_MAP_RESET` で巻き戻りうる |
| history `gen`（`design-authoritative-history.md`） | partition | operator: 台帳（CR status） | partition ごとに単調（adopt / promotion / bulk / seed のたびに +1） | **発行が事後**: 昇格した copy が新しい epoch を報告した**後**に operator が記録する。権限を**与える前**の根拠にならない。map に載らない。flared のコピーにも永続されない |
| source epoch / `leader_epoch`（flared が mint） | copy / partition | コピー（`advance_source_epoch("promotion")`） | コピーが昇格するたびに flared 自身が mint | **誤って昇格した旧 master も新しい epoch を自分で mint する**（P6 §4.2.1b の表）。権限の源が flared 自身になるので fence にならない |
| Lease `leaseTransitions` / 窓の `fence.gen`（leaderGen） | operator の leadership（クラスタに 1 つ） | K8s Lease、台帳の `fence.gen` | leader の交代ごとに単調 | partition ごとでなく、**master が変わらなくても leader が変われば増える**。「どの master が正しいか」を言わない。flared のコピーには（窓の `fence_install` の間以外）永続されない |
| map の partition → master node_key | partition | map | 単調でない（同じ値に戻りうる） | — |

**結論**: partition ごとに「master の割当が変わるたびに増え、**割当の前に**発行され、map に載り、flared のコピーに永続される」値は無い。**新しく足す**。ただし発行の直列化は既存の機構を使う:
台帳（CR）への CAS と、leader の世代（`fence.gen` / `leaseTransitions`）は、term の**発行者の正当性**の証明に使い、term の値そのものには使わない（§5.3）。

## 2. 設計の対象

- 守るもの: **「ある partition の Master として書き込みを受ける copy は、同時にただ 1 つ」**（§0.2 の G）。
- 脅威（すべて非悪意。§0.1）: (T1) 再起動した旧 master に届く古い map（古い ConfigMap・遅延・index の巻き戻し）、(T2) 古い map が role の割当まで古い（旧 master を Master と言う）、(T3) operator の古い状態・bug・競合（古い leader）による誤った割当、
  (T4) **TOCTOU**: ある時点の確認（peer の応答・自分の状態）が有効なあいだに別の遷移（昇格）が起きる、(T5) **zombie master**: 起動したまま分断・停止・遅延した旧 master が、後継の昇格の後に書き込みを続ける、(T6) 遅れて届く古い応答・古い map。
- **範囲外**: 悪意ある偽造・認証（§0.1）。operator が CAS を通して term ごと誤る制御面の誤り（§7-1）。**時間（lease）に依存した安全性**（時計の停止・一時停止で破れる。P6 の review の履歴。§3.7.4）。

## 3. flared の規則

### 3.1 状態（partition p ごと、コピー自身が持つ）

永続（コピーの DB の予約キー。`is_reserved_key` に加える。**stream / snapshot の対象外**。P6 §4.2.1a と同じ扱い）:

```
__flare_repl_master_term   v3 <copy_id> <p> <term_floor> <floor_holder|-> <held_term|-> <digest>
```

- `term_floor` (F): この copy が **map で**見た p の term の最大（永続）。
- `floor_holder`（改訂 2）: F を決めた map の **Master 行の node key**。同じ term に別の node が Master として載った map を検知する（R3 の `duplicate_term`。operator の bug の検知で、許可の根拠にはしない）。
- `held_term`: この copy が**Master として適用した最後の term**（無ければ `-`）。**再起動後に `undecided(needs_new_term)` にする判定（R5）と、operator への報告（stats）**に使う（改訂 4: 同じ term の継続の判定には使わない）。
  **Master でなくなる遷移（R3 の降格、Slave の適用）の batch で `-` に戻す**。したがって「今 Master の記録が残る」のは、Master のまま止まった（kill・crash した）copy だけ。
- 書き込みは **role の遷移と同じ synced WriteBatch**（§3.4）。P6 の `__flare_repl_copy_state` が先に入っていれば、**同じ batch**に入れる（項目を copy_state の v2 に統合するかは Q-T7）。
  どちらの場合も「記録が durable になる前に、その遷移の効果を外へ出さない」。
- 破損・digest 不一致・copy_id 不一致は **`term_unknown`**: Master にも promotion にもならない（Slave として再同期する経路は今のまま、truncate を伴う full dump）。解除は rebuild か人の承認（P6 §4.2.2 と同じ形）。

メモリのみ（process の寿命）:

- `term_seen_map[p]`: この process が map から見た最大（F 以上）。
- `term_hint[p]`: **peer / handshake から聞いた**最大。**永続しない**（§3.5）。
- `serving_term[p]`: 自分が Master として適用している term（Master でなければ 0）。
- `boot_nonce`: 起動ごとの 128 bit 乱数。stats の `STAT boot_nonce <hex>` で公開する。
- `authority_state[p] ∈ { undecided, ok, refused(reason) }`。**undecided / refused の間は serve・write・promote をしない**（既存の `_promotion_refused` と同じ関所に畳む。§3.3）。

### 3.2 map の適用規則（精密な定義）

map の node 行は末尾に任意の項 `term=<T>`、Master 行は加えて `ack=<hex>` を持つ（旧 flared は読まない）。partition p の term は、その partition の **Master 行の term**。
（term を行ごとに持つのは、旧 flared が無視する場所に置くためと、map 全体の形式を変えないため。Slave 行・proxy 行は term を持たない。partition の term は Master 行からだけ取る。Master 行が無い partition は term 無し。）

**(R1) stale map**: incoming map の p の term T_p について、`T_p < max(F, term_seen_map[p])` ならば**この map の p に関する変更は適用しない**。
（他の partition の変更は適用してよい。p が自分の partition なら、自分の role は変えず、`undecided` なら `undecided` のまま。ログ `STALE_TERM`、stats `master_term_stale_total`++。）
- **既に term > 0 を永続した partition で、map の Master 行に term が無い**（旧形式・巻き戻った ConfigMap）も `T_p = 0 < F` として R1 に該当する（**棘**、§6.1）。
- map の version は従来どおり（`> current` のときだけ適用）。**term は version とは別の軸**で、version が正しくても term が戻っていれば拒否する。

**(R2) Master の適用**（自分が partition p の Master 行で、`serving_term[p]` が 0、または別の term と違う）: 次の**すべて**を満たすときだけ適用する。1 つでも欠ければ `undecided` / `refused` のまま。
- (a) **`T > F`（厳密）**。`T <= F` は適用しない（`T < F` は R1 で既に除外。`T == F` は **`refused(no_reclaim)`**。再起動した旧 master・同じ term の再送・ack だけ新しい古い割当のすべてをここで止める）。
  **継続の経路は無い**: `held_term` が残る copy（Master のまま止まった copy）も、operator が新しい term（> F）を発行して初めて Master になる（§3.7）。
- (b) `T > term_hint[p]` または `T >= term_hint[p]` で hint の保持者が自分（§3.5。reduce-only の補助。`term_hint[p] > T` のとき `refused(peer_higher_term)`）。
- (c) **ack が今回の boot_nonce と一致**する（§3.6）。`ack` が無い・不一致は `undecided(no_fresh_ack)`（**拒否ではなく待機**。次の map を待つ。**Master 行の term と ack を同時に満たす map だけ**が通す）。
- (d) 既存の検査（`promotion_forbidden`、partition binding、P6 の `left_guard` / `left_pending`）をすべて通る。term はこれらの**後ろに足す**もので、緩めない。
- 通ったら **`term_floor = T`、`floor_holder = 自分`、`held_term = T` を role の遷移と同じ synced batch で永続**し、durable になってから role を有効にする（その後で `history_on_promotion`）。

（改訂 4: 改訂 2・3 の (e1) 全 copy 確認と (e2) peer の hint による昇格判断は削除した。**peer の応答は適用の条件にしない**。理由は §3.7.2。）

**(R3) 既に Master として serve している process が受ける map**:
- 同じ term・同じ Master（自分）: 何もしない（**継続。term の再 ack は要らない**。ack の検査は role の適用の遷移でだけ行う）。
- 自分の partition の Master 行の term が `serving_term` より**高く**、別の node が Master: 通常の降格（今の `_shift_node_role` の経路）。F・`floor_holder` を上げ、`held_term` を `-` に戻すのを同じ batch で行う。
- 自分の partition について **fence 命令**（`repl_term_fence p R`、§3.7.3）を受ける: R > `serving_term` なら、F を R に上げ、**書込関所を閉じ、在飛行の書き込みの完了を待って**から応答する（降格と同じ batch、`held_term = -`）。R <= F の fence は何もせず、現状を応答する（冪等）。
- term が `serving_term` より**低い**: R1（無視）。
- term が同じで **Master 行の node が別**: 台帳の不変条件（1 つの term の保持者は 1 つ）違反。`refused(duplicate_term)`、alert。serve を止める（reduce-only）。operator の bug の検知であって、通常は起きない。
- **legacy の初回の採用**（F = 0 で、term を知らないまま serve している Master が、自分を Master とする `T=1` ＋ 今回の boot の ack の行を初めて受ける）: serve を止めずに `serving_term = 1`・F = 1 を永続する（§6.2 の S1。**初回だけの例外**で、保持者が変わらない）。


**(R4) Slave / proxy の適用**: R1 の後に今の経路。Slave の適用の batch で `term_floor` を上げる（`T > F` のときだけ書く。map が来るたびには書かない）。
Slave の role は権限を与えない（truncate を伴う full dump で後継に揃う）ので、**term が無い map でも Slave の適用は今のまま**許す（ただし F > 0 の partition では R1 が先に効く）。

**(R5) 再起動直後**: F > 0 の copy は `authority_state = undecided` で起動する。`held_term != -`（Master のまま止まっていた）の copy は **`undecided(needs_new_term)`** とし、**map の Master 行が自分を指していても `T > F` の新しい term（R2(a)）と今回の ack を満たすまで role を適用しない**。
最初の map（version 0 の無条件受理）は、**version の軸では今のまま受理するが、term の軸（R1・R2）は適用する**。


### 3.3 書込関所とコスト（zero-cost）

`pre_proxy_write` / `pre_proxy_read` が今読んでいる `this->_promotion_refused`（`cluster.cc:2286`）に、`authority_state != ok` を**同じ bool に畳む**（`_promotion_refused` を立てるか、同じ場所で 1 回読む atomic を 1 つ足す）。
write 1 件あたりの追加は、**既にキャッシュにある bool の読み取りが 1 個以内**。term の比較は write 経路に**置かない**:

| 契機 | 何をする | 頻度 |
|---|---|---|
| map の適用 | R1〜R5。O(partition 数) の uint64 比較。map lock の内側 | map の変更ごと（既に全体を走査している） |
| peer の応答 | `term_hint[p]` を更新。`hint > serving_term` なら `authority_state = refused` | Master になる前（boot / 昇格）と、handshake |
| replication の handshake | slave の `seen_term` が master の `serving_term` より高ければ master が `refused`。master の `serving_term` が slave の `seen_term` より低ければ slave はその master を source にしない | 接続の確立ごと（write ごとでない） |
| role の永続 | synced batch 1 回 | master の変更ごと（failover・handover・再割当）。通常運転では 0 |

### 3.4 永続化の順序（P6 §4.2.1a の規則をそのまま使う）

```
map 受信 → R1/R2 の判定（メモリ）→ [Master] peer 確認 → synced WriteBatch{ term record (+ copy_state) } → durable → role を有効化 → history_on_promotion
```

- crash が batch の前: 何も変わっていない（再起動して再判定）。batch の後・role の前: term record が `held_term = T` を持つが role は未適用。再起動後は `held_term = T` なので R5 により `undecided(needs_new_term)`。**同じ term T は再適用しない**（R2(a)）。operator が新しい term を発行する（§3.7.3。追加の CAS 1 回の代償は安全側）。
  **記録の後ろに副作用が出ないので安全側**（term は上がるだけで権限は増えない）。
- P6 の R-FROZEN（undecided / broken / unknown / fenced の間は旧コピーに永続変更をしない）とは、**undecided の間は term も永続しない**（`term_seen_map` はメモリのみ）。
  永続するのは role の遷移の batch だけ。したがって「古い map を見ただけで DB が変わる」ことは無い。**フロアが上がるのは、Slave / Master として実際に遷移したとき**（R2 / R4）。
  これは R1 の検査が「メモリの値と、直前の再起動で永続された F」の大きい方を使うことと両立する。

### 3.5 peer の照会（reduce-only の補助 hint。権限の根拠にしない）

> 改訂 4: **この節は保証に含まれない**。peer の応答は誤接続・古い process の可能性があり、「競合なし」という肯定は**問い合わせの後に遷移が起きるので何も証明しない**（§3.7.2）。ここに残すのは**拒否の方向の hint だけ**。実装を省いても §0.2 の G は変わらない。

- 追加する問い合わせ: `repl_term_query <p>`（新しい text コマンド。応答は `TERM <seen_map> <serving_term|0> <role> <boot_nonce_hex>`）。既存の peer 接続（`repl_sync` と同じポート）。
- 呼ぶ契機: Master を適用する直前（R2(b)）と、boot 後 `undecided` の間に 1 回。**write 経路では呼ばない**。宛先は自分の map の同じ partition の他の copy。
- 判定（すべて**権限を減らす向き**）: 応答の `serving_term` または `seen_map` が `T` より高い → `term_hint[p]` に記録して `refused(peer_higher_term)`。**応答が無い・低い・同じ・肯定・不正 → 何もしない**（**許可の根拠にしない**。応答が無いことも、「競合なし」の応答も、`ok` にしない）。
- `term_hint` は**メモリのみ**。永続しない（古い・誤った相手の高い値で永続的に詰まらないため。悪意の偽造への防御としてではなく、非悪意の誤接続への備えとして）。map の term が hint 以上になれば解除する。
- **map から得た term は永続する**（R2 / R4 の batch）。map は今も権限の源（P6 §4.2.1b の表）で、信頼は増えない。

### 3.7 割当の直列化・再主張の禁止・旧 holder の fence（改訂 4。改訂 2・3 の全 copy 確認を置き換える）

#### 3.7.1 何を保証し、何を前提にするか

保証は §0.2 の G。前提（どれかが破れると G は主張しない）:
- **A1**: 台帳（FlareCluster の CR status）の更新は CAS（resourceVersion）で**線形化**される（etcd。`status.handovers` と同じ object、V-T8）。
- **A2**: 1 つの process は 1 つの `boot_nonce` を持ち、別の process は別の nonce を持つ（128 bit 乱数）。
- **A3**: flared は term・role の遷移を**永続（fsync）してから**効果を外へ出す（§3.4）。
- **A4**: fence の応答は、在飛行の書き込みが完了（または中止）してから返る（**quiesce**。窓の fence install と同じ機構を使う想定。V-T12）。
- **A5**: 同じ pod identity の process は同時に 2 つ存在しない（StatefulSet の at-most-one。**force delete をしない**。破れたら §7-4 の人の誤りの類）。

#### 3.7.2 なぜ peer への問い合わせでは閉じないか（廃止の理由）

改訂 2・3 の確認（再起動した旧 master が全 copy に「競合なし」と聞く）には**確認と serve の間の時間差**がある。
1. M1（held=T）が再起動し、全 copy が「競合なし」と答える。
2. その直後に operator が M2（`held_term = -`）へ T+1 を出し、M2 は (e2) の hint だけで適用して serve する。
3. M1 は先の肯定応答を根拠に T の下で serve する。M2 の降格 map が M1 に届くまで**二重 master**。
応答の challenge は応答の**鮮度**を示すが、**問い合わせの後に遷移が起きないこと**は示さない。局所の問い合わせは、**別の遷移と排他にならない限り**一意性の証明にならない。
→ **排他にできる点は台帳の CAS だけ**（A1）。昇格（新しい holder の割当）と再主張（旧 holder の再割当）を**同じ 1 レコードの遷移**にすれば、2 つは同時に成立しない。flared は問い合わせでなく、**発行された term と ack だけ**を信じる。

#### 3.7.3 割当の列（Master の変更はすべてこの列を通る）

台帳の partition p のレコード（詳細は §5.1）に対する遷移は **`active(T, H, nonce_H)` → `fencing(T → R=T+1, from=H, to=H')` → `active(R, H', nonce_H')`** の 3 つだけで、各矢印が CAS 1 回。

1. **CAS#1（予約）**: `active(T,H)` を `fencing(R, from=H@nonce_H, to=H')` に更新する。この後、p について別の遷移は始められない（resourceVersion が変わる）。
   **この時点で R を誰かに配ってはいない**（map に R の Master 行は出ない）。`to` の変更（retarget）は `fencing` の間だけ、CAS で可能（R を持つ者がまだ居ないので、holder の一意性は保たれる）。
2. **fence 証拠**（旧 holder `H` が `nonce_H` の incarnation として、**R の下で・T の下で書けないこと**）。次のいずれか（§3.8 の表）:
   - **E1（旧 holder の fence 報告）**: operator が `H` に `repl_term_fence p R` を送り、H が **F=R を永続・書込関所を閉じ・quiesce してから** `FENCED p R <nonce>` と応答する（R3）。**H が到達でき、応答したことが証拠**。以後 H は R 未満の term で serve できない（F は単調）。
   - **E2（旧 incarnation の終了の観測）**: (a) H の pod の stats の `boot_nonce` が `nonce_H` と異なる（旧 process は終了して、新しい process は R2(a)/R5 により T の下で serve できない）、または (b) kubelet が `nonce_H` の container の終了を報告している（pod UID・restartCount で特定）。A5 を前提に「その incarnation は書けない」。
   - **E3（人の判断）**: 管理者が `flarectl term fence-attest <p> <T> --holder <node> --reason …` で「その incarnation は停止している（電源断・ボリューム切り離し・node 除去を確認した）」と宣言する（§3.8）。
   - **`H` が居ない**（初回の割当）: 台帳に前の holder が無く、観測できる全 copy の stats が serving でない。
3. **CAS#2（確定）**: `fencing` を `active(R, H', nonce_H')` に更新する。レコードに**証拠の種類と内容**を書く。`nonce_H'` は CAS の直前に stats から読んだ H' の `boot_nonce`。**`fence.gen` が自分の世代であること**も条件（古い leader は 409）。
   **Master 行は CAS#2 が成功した後にだけ** map に載せ、載せるのは**確定した `active` レコードの写像**だけ（`term=R`・`ack=nonce_H'`）。operator の in-memory の意図から Master 行を作らない（§5.2）。
4. flared（H'）は R2 で `R > F` と ack を確認して適用する。

**再起動した旧 master を再び master にする**（`H' == H`、`nonce_H` と現在の nonce が異なる）のも**同じ列**: E2(a) が自動で満たされ、新しい term R=T+1 が CAS で発行され、新しい ack で適用される。**旧 term T の再主張は flared が受けない**（R2(a)）。
**M1 と M2 のどちらが次の term を得るかも CAS の勝敗で決まる**。同じ `active(T)` から CAS#1 は 1 つしか成功しないので、**「M1 の再主張」と「M2 の昇格」は同時に成立できない**。

#### 3.7.4 残る窓の検討（zombie と TOCTOU）

| 場合 | M1 | M2 が serve できる時点 | 二重 serve の窓 |
|---|---|---|---|
| (1) M1 の再起動（reviewer の例） | 再起動。F=T、held=T。旧 term の再主張は不可 | CAS#1・E2(a)・CAS#2 の後（T+1）。M1 が次に serve するには、さらに新しい term が要り、そのとき M2 の fence 証拠が要る | **無い**。M1 は T の下で serve しない。M2 の T+1 と M1 への割当は同じレコードで排他 |
| (2) M1 が serve 中・到達できる（計画的 handover・通常の降格） | serve 中 | E1（M1 の fence 報告）の後 | **無い**（M1 は報告の前に関所を閉じ、quiesce 済み） |
| (3) M1 が serve 中・operator から**到達できない**（分断・停止・node 障害・pod の応答なし） | 不明 | **E1 も E2 も得られない → 新しい master を作らない**。分断が解ける（E1）か、M1 の終了を観測する（E2）か、人が E3 を出すまで待つ | 無い（待つから）。**代償: partition が書込不可になりうる**（§3.7.5）。M1 に到達できる client は書き続けられる |
| (4) M1 が**一時停止**（SIGSTOP・VM 停止・GC）して再開 | 停止中は (3) と同じ。再開後は E1 が通る、または再開前に E2/E3 | (3) と同じ | 停止中に E3 を誤って出した場合を除いて無い。**再開後 M1 は自分の `serving_term = T` のまま書ける**ので、**E3 が誤っているときだけ**二重（§7-2） |
| (5) 遅れて届く古い map / 古い peer の肯定応答 | R1（T < F）・R2(a)（T <= F）で拒否。peer の応答は権限の根拠にしない | — | **無い**（reviewer の E2E-2） |
| (6) 古い operator leader の遅れた操作 | — | CAS が resourceVersion・`fence.gen` で 409（`status.handovers` と同じ） | **無い**。ただし古い leader が既に CAS#2 に成功していれば、それが台帳の事実（他の leader は `active` を見る） |
| (7) M1 と M2 の map がどちらも遅れる | M1: 古い map のまま serve、または fence 待ち | **M2 は CAS#2・E の後の map を受けるまで serve しない**。M1 の fence も、operator が E を得るまで確定しない | **無い**（reviewer の E2E-3。M2 の map が遅れれば M2 は serve しない。M1 の map が遅れても CAS#2 の前に E1 が必要） |

- **時間（lease）を安全の根拠にしない**: 「最後の接触から L 経てば旧 holder は止まっている」という推論は、旧 holder の時計の停止・一時停止・VM の停止で破れる（P6 の review の履歴）。**operator は経過時間を証拠として使わない**。
  reduce-only の自己 step-down（operator に接触できない間は serve しない）を足す案は、**可用性を下げるだけで、新 holder の promotion の根拠にはならない**ので、P7 の範囲に含めない（Q-T8）。
- **fence の quiesce（A4）**: E1 の応答が返った後に、H が R 未満の term で受けた書き込みを**クライアントに ack することは無い**。応答の前に完了した書き込みは H の履歴に入り（新 holder への複製が追いつかない分は今の async replication と同じ扱い）、**応答の後の書き込みは拒否される**。
- **CAS#2 の後に H' が再起動**: ack が不一致で serve しない（`no_fresh_ack`）。operator は nonce の変化を検出して、同じ列（H' を from として E2(a)）で R+1 を発行する。

#### 3.7.5 可用性の代償

| 状況 | 今 | 改訂 4 |
|---|---|---|
| master の pod の再起動（slave 健在・operator 健在） | 再起動して Master | **CAS 2 回と map 1 往復の分だけ遅れる**（nonce 検出・fence 証拠 E2(a)・新しい term）。V-T5 で測る |
| master の再起動 + **operator が不通** | K8s 版の flared は index に `node add` できず**今も起動しない**（`flared.cc:344-361`） | 同じ。起動後に map が来なくても Master にならない |
| master の再起動 + slave が不通・永久に失われた | Master になる | **関係なく進む**（peer の確認は要らない）。改訂 2・3 より可用性が高い |
| 未計画 failover（master の process が落ちた・pod が再起動中） | 自動で slave を昇格 | E2(a)/(b) が得られれば**自動**（kubelet が報告する通常の crash は同じ）。operator の応答時間に依存 |
| 未計画 failover（**master が到達不能**: node 障害・分断・応答なし） | 自動で slave を昇格（二重 master の危険） | **自動では昇格しない**。分断が解けるか、人が E3 を出すまで partition は**書込不可**。**これが P7 の主な可用性の代償**（K8s の StatefulSet が応答しない node の pod を自動で置換しないのと同じ方針） |
| 計画的 handover | 窓で交代 | E1 が窓の fence install に相当。CAS#2 が窓の予算（100 ms）に+1 回の CAS（V-T6。超えるなら窓を中止し、後継は後で割当を受ける） |
| 全 pod 同時再起動 | 全員 Master 判定 | operator が各 partition の nonce 変化を見て（E2(a)）新しい term を発行（Master の選び方は今のまま）。**peer の応答を待たない** |

代替案を採らなかった理由: (i) 一定時間で自動昇格（lease）は時計の停止で破れる。(ii) 全 copy の確認は §3.7.2 の TOCTOU。(iii) 署名は範囲外（付録 B、ユーザー決定）。**到達できない旧 master の自動昇格を許す選択は、安全性（G）を下げるので、ユーザーが選ぶなら Q-T15 で明示的に受け入れる**。

### 3.8 人の判断: fence attest（E3）と、判断が要る状況の一覧

進めない状態（旧 master が到達できず、E1・E2 が得られない）からの経路は、**分断の解消・旧 incarnation の終了の観測**（自動）か、**人の判断**（E3）だけ。**map・ack・peer の応答は進める根拠にならない**。

- **E3 の内容**: 「partition p の term T の incarnation（node N、`nonce_H`）は**停止している**。確認の根拠（電源断・VM 削除・ボリュームの切り離し・node の除去）」。
- **手段**: `flarectl term fence-attest <p> <T> --holder <node> --reason …`（実体は operator の CR の注釈 `flare.io/term-fence-attest`）。**operator だけが読み、台帳の CAS#2 に証拠として記録する**（flared には送らない。map には載せない。以前の flared 側の `term_attest` は不要になったので削除した）。
- **対象の一致**: attest の (p, T, holder, `nonce_H`) が台帳の `fencing.from` と**一致するときだけ**受理する。一回限りで、台帳に記録が残る（audit）。次の term の fence には使えない。
- **誰が**: P6 の rebuild / discard と同じ重さ（管理者 1 人、audit つき。Q-T13）。「その process が二度と書かない」は外部の事実で、flared にも operator にも検証できないため。
- **誤った attest の結果**: 旧 master が実は生きていれば、**二重 master の窓**ができる（§7-2）。窓の終わりは、旧 master が次の map（T+1 の Master 行）を適用して降格する、または operator の E1 の再試行（fence 命令）が届くとき。operator は attest 後も E1 を**試行し続ける**（届けば窓を閉じる。届かなくても進める）。
- **判断が要る状況の一覧**（operator が alert と condition で出す。「判断待ち」だけ書かない）: p の `fencing` が一定の観測回数を超えて続いているとき、原因（旧 holder 到達不能・kubelet が終了を報告しない）と、取りうる行動（分断の解消を待つ・node を確認して E3 を出す・対象 copy を discard して再作成）を示す。

### 3.6 新鮮さ: boot nonce と ack

- flared は起動ごとに 128 bit の `boot_nonce` を作り、**stats（`STAT boot_nonce`）と登録の要求（`node add` の末尾の任意項）**で公開する。operator は**既に定期的に pod の stats を読んでいる**（`Main.lean:1165`）ので、同じ読み取りで取る。
- operator が Master 行を発行するとき、**その node の直近に読んだ `boot_nonce` を `ack=<hex>` として行に載せる**。flared は自分の `boot_nonce` と一致する `ack` だけを「今回の boot の後に operator が決めた」と見なす。
- nonce が言うのは**「過去の map の再生ではない」ことだけ**（署名ではない。**認証・偽造への防御は範囲外**、§0.1）。
  **「index の状態が最新である」ことは言わない**（それは台帳の CAS と §7 の照合が担う）。
- **index / API の不通**: 今と同じく、K8s 版の flared は登録の応答を適用するまで listen しない（`startup_node` が index に `node add` できなければ起動を失敗、`flared.cc:344-361`）。
  起動後に operator の map が来ない間も、`undecided` のまま **Master にならない**（non-serving、書込関所が閉じる）。**API 不通でも書き込めるようになる経路は無い**。
  既に Master として serve している process は、不通の間も今のまま serve を続ける（その間に新しい master を作らないことで二重 master を防ぐ。§3.7.4 の (3)）。

## 4. 起動と再起動後の振る舞い（シナリオ）

旧 master M1（term 5、F=5、held=5）が kill され、operator が M2 を term 6 で Master にした後、M1 が再起動する。

| 場合 | M1 に届くもの | 今 | P7（改訂 4） |
|---|---|---|---|
| (a) API / index 不通 | なし | 起動しない（listen しない）。**今も安全** | 同じ。起動後に map が来ない場合も `undecided` で Master にならない |
| (b) 古い map（M1 が master、term 5） | 古い ConfigMap / 遅延 map: `M1 master, term=5`（ack は旧 boot のもの or 無し） | **書き込み可能になる** | ack 不一致 → `undecided(no_fresh_ack)`。ack が今回の boot の正しい値でも **`T=5 == F` なので `refused(no_reclaim)`**（継続の経路が無い）。M2 の応答や peer を見ない |
| (b') 古い map（term 無し、旧形式） | term の無い map | 同上 | F=5 > 0 なので R1（term 欠落 = 0 < 5）で無視 |
| (c) 誤った Master 割当（term を伴う） | `M1 master, term=5/6`（operator の古い・誤った判断、古い leader） | **書き込み可能になる** | `term=5`: (b) と同じ。`term=6`（M2 の保持者と同じ term）: M1 は F=5 < 6 なので R2(a) を満たすが、**台帳に 6 は M2 の `active` として確定している**ので、map の Master 行（確定した `active` の写像）として M1 に 6 が載ることは**正しい operator では起きない**（起きれば §7-1 の operator の誤り。M2 が serve 中なら M1 の `duplicate_term` 検知は alert のみ）。`term=7`（正規の CAS）は §7-1 |
| (d) 正しい map（M1 は proxy / slave、term 6） | 正しい map | slave として再同期 | 同じ。R4 で F=6 に上げる batch を書く |
| (e) **operator が M1 を再び master にする** | operator が CAS#1 で `fencing(7, from=M2@nonce, to=M1)`。M2 が serve 中なら **M2 の fence 証拠（E1）が先** | — | M2 が fence されるまで M1 は serve しない。M2 が応答しなければ（zombie）待つ（§3.7.4 の (3)） |

どの場合も M1 は**新しい epoch の Slave としてだけ**再合流する。M1 が Master を適用していないので `advance_source_epoch("promotion")` も呼ばれない（誤った source epoch が発行されない、という今の被害が止まる）。

**M1 が master のまま再起動する場合（M2 が居ない）**: operator は台帳が `active(5, M1, nonce_old)`、M1 の現在の nonce が異なる、と見て E2(a) を得て、`fencing(6, from=M1, to=M1)` → `active(6, M1, nonce_new)` を CAS で進め、新しい ack つきの map（term=6）を出す。M1 は `T=6 > F=5` で適用する。**同じ term での継続は無い**ので、再起動のたびに term は 1 増える（欠番は害が無い）。
**全 pod が同時に再起動する場合**: すべての partition で上の列が走る。Master の選び方は今のまま（operator の promotion evidence）。**peer の応答は要らない**ので、起動が遅い copy を待たない（改訂 3 までの「全員が答えるまで待つ」は無くなった）。

## 5. operator の発行規則

### 5.1 台帳

`status.masterTerms`（FlareCluster の CR status。窓の台帳 `status.handovers` と同じオブジェクト、`fence.gen` と同じ CAS。V-T8）。partition ごとに**状態を持つ 1 レコード**:

```
masterTerms:
  - partition: 3
    phase: active | fencing
    term: 6                       # active: 発行済み。fencing: 予約した term R（まだ誰にも配っていない）
    holder: <node key>            # active の holder。fencing では to（予約先）
    holderNonce: <hex>            # active: 割当時に stats から読んだ holder の boot_nonce（= ack）
    from: {holder: <node key>, term: 5, nonce: <hex>}     # fencing のとき: fence の対象（旧 holder の incarnation）
    evidence: {kind: E1|E2a|E2b|E3|none, detail: ..., at: <time>}   # active に確定したときの証拠（監査用）
    grantedUnderGen: <fence.gen / leaseTransitions>
    since: <time>
```

### 5.2 発行の規則（単調性・直列化）

- **新しい term を出す契機**: その partition の **Master の node key が変わる**とき、**または Master の incarnation（`boot_nonce`）が変わった**とき（再起動）。いずれも §3.7.3 の列（CAS#1 → 証拠 → CAS#2）を通る。**例外は無い**（初回の割当は `from` 無し。legacy の初回採用は §6.2）。
  **Master が変わらず nonce も変わらない間は同じ term を使い続ける**（map の tick ごとの再送は同じ `active` の写像を出し直すだけ）。
- `R = max(台帳の term[p], 観測した master_term_seen[p]) + 1`。**観測値**: operator が既に取る stats に `STAT master_term_seen_<p>`（`F`）を足し、到達できた copy すべての最大を取る。台帳より観測の方が大きければ **台帳が巻き戻っている**ので発行せず halt（§7-3）。
- **CAS#1**: `phase == active` かつ読んだ resourceVersion・`fence.gen == 自分の世代` を条件に `fencing(R, from, to)` に更新する。`phase == fencing` の間は、`to` の変更（retarget）か CAS#2 だけが許される。**CAS#1 に負けた leader は台帳を読み直して、勝った側の決定に従う**（自分の意図を押し通さない）。
- **証拠**（§3.7.3）: E1 は `repl_term_fence` を送って応答を待つ（冪等で、再試行する）。E2 は stats / kubelet の状態を読む。E3 は注釈。**証拠を得る前に Master 行を出さない**。
- **CAS#2**: `phase == fencing` かつ resourceVersion・`fence.gen`、**直前に読んだ `to` の `boot_nonce`** を条件に `active(R, to, nonce)` に更新し、証拠をレコードに書く。**これが成功してから**map を出す。
- **Master 行は台帳の `active` レコードの写像だけ**（`term=term`、`ack=holderNonce`）。`fencing` の間の map は、その partition の Master 行を**出さない**か、直前の `active` の行をそのまま出す（`from` が serve を続けている間。`from` の role を変えない）。in-memory の意図・古い leader のキャッシュから Master 行を作らない。
  これにより、どの map も**確定した台帳の過去の状態**の写像になり、古い map は**必ず小さい term か小さい `phase` の過去**でしかない（R1・R2(a) で止まる）。
- **leader の交代をまたぐ**: 台帳は CR に 1 つで、新しい leader は `phase` を読んで続ける（`fencing` なら証拠の取り直し。E1・E2 は冪等）。古い leader の CAS は 409。
- **台帳に書けなかった term**（CAS#1 の後に中止した予約）は欠番になるだけで、単調で密でなくてよい。予約したまま長く続くときは §3.8 の alert。

### 5.3 既存の世代との関係

| 世代 | 役割 | term との関係 |
|---|---|---|
| Lease `leaseTransitions` = 台帳の `fence.gen`（leaderGen） | **誰が発行する権限を持つか**（operator の leader） | term の発行の**前提**（CAS の条件）。term の値は gen から導かない。gen が上がっても term は上がらない |
| 窓の `fence_install` の gen（flared が永続する窓の世代） | 窓の操作の stale leader 拒否 | 別軸。計画的 handover では、CAS#1（term T+1 の予約）は**窓の前**に済ませ、窓の中の旧 master の fence install が **E1**、続いて **CAS#2** と map の発行（§3.7.3、§8。CAS#2 の 1 回が窓に増える） |
| history `gen` | 履歴の受理（事後） | 影響なし。term の発行は promotion の**前**、history `gen` の更新は**後**。operator の promotion evidence（`lastMasterHistory`、`PromotionEvidence.lean`）は term の発行の**前提条件**として残る（term があれば昇格してよいのではない） |
| `node_map_version` | map の新しさ | 別軸。両方を検査する（R1 は term、既存は version） |

### 5.4 ack の発行

operator は Master 行を map に載せるとき、その node の**最新の stats の `boot_nonce`** を `ack` として載せる。`boot_nonce` を読めない node（stats 不通・旧 flared）には Master 行を**出さない**（既存の「stats を読めない node の扱い」に従う。term 対応が確認できた node にだけ term を出す、§6.2）。
ack の再発行は term を増やさない（§5.2）。nonce が変わった（pod 再起動）node を operator が検出したら、次の tick で ack を更新する。

## 6. 互換・移行・有効化

### 6.1 棘（ratchet）: 有効化はデータであって実行時フラグではない

- term-aware な flared は、**自分の partition について一度も term > 0 を見ていなければ今と同じに動く**（F = 0 の copy は R1 / R2(a)(c) を適用しない。旧 index・旧 map とも互換）。
- **term > 0 を一度永続した copy は、以後その partition で term 必須**（R1）。巻き戻った map・term の無い map は stale。これが「有効化の設定」を持たずに保護を保つ方法（ユーザーの規則: 動作を切り替える実行時フラグは作らない）。
- **解除**: F を下げる経路は無い。operator のゲートを閉じても copy の F は残る。**人が `term reset` を承認する経路**（rebuild と同じ重さ）だけ。意図的な巻き戻しは「copy を discard して作り直す」で行う（Q-T9）。

### 6.2 段階（P6 の 3 段と同形、`count_cap` ゲートと同じ作り）

| 段 | 内容 | term の挙動 |
|---|---|---|
| S0 | **flared の term-aware 版**（inert）。map の `term=` / `ack=` を読み、`STAT term_cap 1`・`boot_nonce`・`master_term_seen_<p>` を出し、peer 問い合わせに答える。F を永続する経路は持つが、**term を出す者が無い**ので F は 0 のまま | 今と同一 |
| S1 | **operator の台帳とゲート**。`status.masterTermGate`。ゲートが開くのは、(i) 全 pod の stats が `term_cap >= 1`、(ii) StatefulSet の template の image、(iii) rollback 対象の image、(iv) backup / restore / migration の image が `term_cap >= 1`（`count_cap` の reader 表と同じ。image annotation `flare.io/term-cap`）、(v) `unknown` が空。**ゲートを開いたあと**に初回の term（観測最大 + 1。通常 1）を台帳に書き、map に載せる。**初回は serve 中の現 master への採用**（R3 の legacy の初回採用。保持者が変わらないので fence 証拠は不要。ただし観測できる全 copy の stats で serving が 1 つだけであることを条件にする）| **ここで初めて ratchet が回る**（F が 1 以上になった partition から強制） |
| S2 | 有効化の追跡: operator が全 copy の `master_term_seen_<p>` が台帳の term と一致することを一覧で確認（P6 の V15 と同形）。揃わなければ「保護されていない partition」として alert | 強制の範囲の可視化 |

- **ゲートが開いた後の制約**: operator は、term 非対応の image を持つ spec の変更（template の image、rollback image、新しい standby）を**拒否**する（reconcile の拒否 + condition。`count_cap` の 5.7.3.2 と同じ）。
- **混在**: 旧 flared（term 非対応）は `term=` を無視し、**今と同じ挙動のまま**（保護されない）。operator のゲートが S1 で全 pod を要求するので、混在状態は**ゲートが閉じている間だけ**。ゲートが開いた後に旧 image の pod が現れた（手動の変更・回復）場合: operator は `term_cap` を読めない node に Master 行を出さない（§5.4）。
- **更新の順序**: flared（S0）→ operator + ゲート（S1）。逆は不可（operator が先に term を出しても旧 flared は無視するだけなので害は無いが、保護された、と誤解させる。ゲートが拒否する）。
- **downgrade（term-aware な flared を旧 binary へ戻す）**: F > 0 の copy は旧 binary で開くと予約キーを無視して動く。**旧 binary の `is_reserved_key` が `__flare_` 接頭辞を除外する前提を V-T2 で確認**（durable-count の E10 の教訓。接頭辞で除外されなければ記録が利用者のキーとして数えられる・複製される）。
  rollback image を `term_cap` 非対応にすることは、ゲートが開いている間は拒否される。

### 6.3 非 K8s の flarei

flarei（index を operator でなく flarei が担う構成）は term を出さない。この構成では F = 0 のまま、**今と同じ挙動で保護されない**（範囲外、Q-T5）。移行の対象（K8s の operator 構成）だけが対象。

## 7. 限界（正直に）

1. **operator が CAS を通して誤る場合**（bug・誤った promotion evidence・人の誤操作）は止められない。operator が正規の列で `M1 master, term=7` を発行し、M1 の ack も正しければ、M1 は適用する（そのとき旧 holder の fence 証拠は operator が確認する責任を持つ。証拠なしに CAS#2 を通す bug は検知できない）。
   防御は term でなく、operator の promotion evidence（`PromotionEvidence.lean`）・flared の `promotion_forbidden`・binding・P6 の `left_guard`。**P7 は「古い・巻き戻った・重複した・時間差のある決定」を止める**もので、「新しい・誤った決定」は止めない。
2. **E3（人の判断）の誤り**: 旧 master が実は生きていた場合は二重 master になる。窓は、旧 master が T+1 の map を適用する（次の map の到達）か、operator の E1 の再試行が届くまで。**その間の旧 master の書き込みは新 master の履歴と分岐し、旧 master の側が再同期で失う**（今の split-brain と同じ損失の性質）。attest は audit に残る。
3. **台帳（CR）の巻き戻し**（etcd の restore、CR の再作成）: operator は発行前に copy の `master_term_seen_<p>` を観測して、台帳より大きければ **halt**（人の判断。§5.2）。ただし観測できる copy が**すべて**台帳と同じく古いと検知できない。copy 側の F が守るのは、少なくとも 1 つの copy が新しい term を見ている場合だけ。A1 が破れる場合（etcd の線形化の破れ）は G を主張しない。
4. **前提 A5 の破れ**（pod の force delete で同じ identity の 2 つの process）・**A4 の実装漏れ**（quiesce 前の応答）・**A3 の破れ**（fsync が嘘をつく storage）: G は成り立たない。実装時の検証項目（V-T12、V-T3）。
5. **時間を使わないことの代償**: 到達できない旧 master がいる間は新しい master を作れず、**partition が書込不可のまま長く続きうる**（§3.7.5）。到達できる client は旧 master に書き続けられる。判断は人（E3）か分断の解消。
6. **async replication の損失**: fence の前に旧 master が受けて新 holder へ複製されていない書き込みは、failover で失われる（今と同じ。P7 は二重 master を止めるもので損失は無くさない。planned handover は窓の機構が受け持つ）。
7. **悪意ある偽造・認証は範囲外**（§0.1。ユーザー決定）: map・ack・peer 応答・attest の偽造は止めない。偽の高い term を map 経由で F に永続されると、その copy は以後の正当な割当を拒否する（`term reset` の人の承認で解く。peer 由来の値は永続しない §3.5）。
8. **発見できない前提**: F は「その copy が一度は新しい term を見た」ときだけ効く。M1 が T+1 を一度も見ていなくても、M1 が T の下で再び serve することは R2(a)（`T == F` で拒否）と台帳の列（M1 への割当は新しい term と旧 holder の fence 証拠が要る）で止まる。**M1 が serve 中のまま T+1 を知らない**状態は、fence 証拠（E1/E2/E3）が先に要るので、新 holder が serve する前提が成り立たない。
9. **legacy の初回採用**（§6.2 S1）: term の無い旧 flared が serve 中の間は、旧 flared の挙動のまま保護されない（ゲートが全 pod の対応を確認するまで term を出さない）。

## 8. 規模（10 倍のアクセス）

- **write 1 件あたり**: 追加の比較・ロック・メモリ確保は**ゼロ**。既に読んでいる `_promotion_refused` に畳んだ bool（§3.3）。
- **read**: 同じ bool（読み込みも refused の間は拒否。stale な master からの読みを返さない。今の `pre_proxy_read` と同形）。
- **map 適用**: 既に node 数（数十〜数百）で走査している。partition 数 × uint64 比較の追加。
- **map の大きさ**: Master 行に `term=` と `ack=`（約 40 byte）。Master 行は partition 数だけ。
- **永続**: master の変更ごとに synced batch 1 回（昇格時の既存の WriteBatch と同じ区間）。通常運転では 0。
- **peer 確認**: **無い**（改訂 4 で全 copy 確認を廃止）。§3.5 の hint は Master の適用の前と boot 後 1 回だけで、write・read・replication の経路には無い。
- **operator の追加費用**: master の変更・再起動のたびに、台帳の CAS 2 回（CAS#1・CAS#2）と stats の 1 回の読み取り（nonce）、E1 の fence 命令 1 往復。通常運転（master が変わらない）では 0。
  **handover の窓（100 ms の予算）**: CAS#1 と E2/E1 以外の準備は窓の前に済ませ、窓の中は fence install（E1）→ CAS#2 → map の発行 → 後継の term の永続（batch 1 回）。**CAS#2 の 1 回が窓に増える**（V-T6 で測り、予算を超えるなら窓を中止して後で割り当てる）。

## 9. テスト

### 9.1 unit（C++ cutter、`flare_unit` 系）

- **R1〜R5 の表**: `(F, held, T, ack の有無・一致、hint, 既存の検査の結果)` の組合せ全部（T<F / T==F held / T==F 非保持 / T>F、ack なし / 不一致 / 一致、term 欠落 map で F>0 / F=0、hint が高い / 同じ / 低い）の期待を固定する。
- **永続の順序**: batch の前・後・role の前での crash（`crash point` 注入）で、再起動後に Master にならない・F が下がらない・role が F より先に有効にならない。
- **R-FROZEN との両立**: undecided / refused の間に DB が変わらない（バイト単位でなく論理の不変、P6 の定義）。
- **peer reduce-only（hint のみ。権限の根拠にしない）**: 偽の高い term → メモリのみ・非 serving・再起動で消える・永続しない。偽の低い term・無応答 → 状態を変えない（`ok` にならない）。
- **§3.7 の列（台帳の状態機械。Lean と C++ の cutter）**: `active → fencing → active` 以外の遷移が拒否されること、CAS#1 が 1 つしか成功しないこと、証拠なしの CAS#2 が拒否されること、`fencing` の `to` の変更後に古い `to` への CAS#2 が拒否されること、Master 行が `active` の写像だけであること、E1/E2a/E2b/E3 の判定表（nonce 違い・pod UID 違い・attest の (p,T,holder,nonce) の不一致）を表で固定する。
- **再主張の禁止**: `T == F` は `held_term` の有無・ack の正否にかかわらず `refused(no_reclaim)`。`held_term != -` で再起動した copy は新しい term なしに Master にならない（プロパティテスト: 任意の map 列・任意の ack で、serving になる term は常に `> F_before`）。
- **fence 命令**: `repl_term_fence` が冪等・単調（R <= F は何もしない）、応答が在飛行の書き込みの完了の後であること（quiesce）、応答後の write が拒否されること、F が下がらないこと。
- **handshake**: slave の seen が高い → master が refused。旧 flared の相手（拡張なし）に対して接続が壊れない。
- **関所**: 書込関所の bool の読み取りが 1 回であること（追加の比較が write 経路に無いこと。実装レビューの項目 + 命令数でなくコード上の確認）。
- **Lean（operator）**: 台帳の発行の単調性（`new_term = max + 1`、CAS、leader の交代）、1 つの term の保持者が 1 つ、`observed > ledger` で halt、ゲートが開かなければ term を出さない。形式化は `StateMachine` の既存の不変条件に足す。

### 9.2 flared の cutter / 結合

- 旧 master の DB を `F=5, held=5` で用意し、(a) index なし、(b) 古い map（ack なし・ack 不一致・term 5・term 欠落）、(c) 誤った Master 割当（term 5 / 6 / 重複）を与え、**書き込みが `proxy_request_error_partition` になる**こと、Master にならないこと、`advance_source_epoch` が呼ばれないことを確認。
- 正しい map（Slave, term 6）で Slave として再同期し、F が 6 に上がること。

### 9.3 kind E2E（失敗注入つき。P6 §13.2 の `…-restart-after-failover-*` の受け入れ試験として足す）

- **`term-restart-api-down`**: M1 を kill → operator が M2 を term 6 で昇格（E2）→ operator / index を停止した状態で M1 を再起動 → 書き込み不可、listen しない。operator を戻すと M1 は Slave として再合流（M2 の epoch 6 の下）。
- **`term-restart-stale-map`**: 上と同じで、operator が**古い ConfigMap（M1 が master、term 5）**を返す注入 → M1 は書込不可（`no_fresh_ack` / `no_reclaim`）。M2 が唯一の書込先で、**M2 に書いた値が M1 へ失われない**。
- **`term-restart-no-reclaim`**: M1（master、term 5）を再起動し、**今回の boot の正しい ack つきの `M1 master, term=5`** を直接与える → `refused(no_reclaim)`、書込不可、`advance_source_epoch` が呼ばれない。operator の列（E2a → term 6 → 新しい ack）が走ると M1 は term 6 で serve する（再開時間を測る）。
- **`term-restart-wrong-master`**: operator が誤って `M1 master`（term 5 / 重複の term 6）を出す注入 → M1 は term 5 では書込不可。重複の term 6 は `duplicate_term` の alert（検知のみ。台帳の列を通した term 7 は止まらない、という**既知の限界を特性化テストとして明記**）。
- **`term-full-restart`**: 全 pod 同時再起動 → 各 partition で新しい term が発行され（peer の応答を待たない）、書き込みが再開する。起動の遅い copy を待たない。
- **`term-ledger-rollback`**: 台帳を巻き戻す注入 → operator が `observed > ledger` で halt し、term を出さない。人の承認後に再開。
- **`term-leader-change`**: failover の途中（`fencing` の各時点）で operator の leader を交代 → term が戻らない・重複しない（2 つの node が同じ term を `active` として持たない）。**古い leader の CAS#2 が 409 になる**。
- **`term-handover`**: 計画的 handover（窓）で T → T+1（E1 が窓の fence install）、窓の予算が守られ（CAS#2 の追加を含む。V-T6）、旧 master は Slave として再合流。予算を超えるときは窓を中止して書込が失われない。
- **`term-mixed-version`**: (1) S0 の flared と旧 flared の混在 + term を出す operator（ゲートが開かない → term が出ない）、(2) ゲートが開いた後に旧 image の pod を入れようとする → 拒否、(3) 旧 flared の pod には Master 行が出ない、(4) rollback image が旧 → 拒否、(5) legacy の初回採用（serve を止めずに term 1）。
- **`term-rollout-order`**: operator を先に更新 → ゲートが閉じたまま・挙動が今と同一。flared を後に更新 → ゲートが開く。

**同時実行の E2E（reviewer の 3 点。いずれも「全時点で serving の copy が高々 1」を主要な判定にする）**

判定の共通部: テストの harness が両 copy の `serving_term_<p>` の stats と**書込の試行**を 1 ms 周期で並行に出し続け、(i) **同時に 2 つの copy が書込を受理した時点が無い**、(ii) 受理した書き込みの値が**片方の履歴にしか無い**（分岐しない）、(iii) 旧 master の受理した書き込みは fence の応答より前、を確認する。操作の順序は barrier（flared の map 適用・operator の CAS#1・証拠・CAS#2・map 発行の各点に停止点を注入）で**全ての隣接する順序**を網羅する。

- **`term-race-reclaim-then-promote`（reviewer-1: 旧 master の問い合わせ／再主張が完了した直後に新 term が昇格）**: M1（held=T）を再起動し、M1 の再主張（旧 term T で今回の boot の ack つきの map、および peer の「競合なし」応答の模擬）が**完了した直後**に、operator が M2 へ T+1 を発行する（CAS#1 → E2a → CAS#2 → map）。barrier で「M1 の適用 → CAS#1」「CAS#1 → M1 の適用」「CAS#2 → M1 の適用」等を網羅。期待: M1 は **T の下では一度も serve しない**（`no_reclaim`）。M2 は T+1 で serve。M1 が T+1 を割り当てられるのは M2 を fence した後だけ。二重 serve の時点が無い。
- **`term-race-promote-then-late-positive`（reviewer-2: 新 term の昇格の直後に古い肯定応答が届く）**: M2 が T+1 で serve した**直後**に、M1 へ (a) 遅れた「競合なし」の peer 応答、(b) 遅れた古い map（`M1 master, T`、ack は M1 の現在の boot）、(c) 順序の入れ替わった map（T+1 より前の version）、(d) 重複した古い map を届ける。期待: M1 は `refused` / `stale`（R1・R2(a)）のまま Slave になる。**peer の応答は結果に影響しない**（hint 実装を外しても同じ結果になることを確認）。
- **`term-race-both-maps-delayed`（reviewer-3: 両方の map が遅れる）**: (i) M1 が serve 中（再起動なし）で、operator が M2 への T+1 を CAS#1 で予約。M1 への fence 命令と M2 への map の**双方を**遅延・並べ替え・落とす（tc / NetworkPolicy）。期待: **CAS#2 の前に E1 が必要**なので M2 の Master 行は出ない。M1 の fence 命令が遅れる間、M2 は serve せず M1 が単独の master。E1 の後に CAS#2 → M2 の map が遅れる間は M2 も serve しない（partition が一時的に書込不可）。(ii) M1・M2 の古い map が**同時に**再生されても二重 serve しない。(iii) 順序の全組合せ（M1 の降格 map が先／M2 の昇格 map が先／M2 の map だけ遅れる）。
- **`term-race-stale-leader`**: operator の leader A が CAS#1 の後で一時停止、leader B が retarget（`to` を M2 → M3）、A が再開して CAS#2 → 409、B の CAS#2 だけ成功。**同じ term を持つ node が 2 つ現れない**。
- **`term-zombie-unreachable-master`**: M1 を serve させたまま operator⇄M1 を遮断（M1 のクライアント側は通す）→ operator は E1・E2 が得られず**M2 を昇格しない**（`fencing` のまま alert）。**M1 に到達できる client は書ける**・M2 に書く client は書けない（可用性の代償の測定）。(a) 遮断を解く → E1 → 昇格。(b) 管理者が E3 → 昇格。(c) **E3 が誤り**の注入（M1 は生きている）→ M1 が T+1 の map を適用するまで二重 master になることの**特性化テスト**（§7-2 の窓の長さを測る）。
- **`term-zombie-paused-master`**: M1 を SIGSTOP → operator は E1 を得られず昇格しない → SIGCONT → M1 は serve を続けるか、保留中の fence 命令を適用して降格する。**停止中に E2 / E1 が成立しない**ことと、再開後の二重 serve が無いこと。
- **`term-fence-inflight-writes`**: M1 に連続 write を送りながら E1 を発行 → `FENCED` 応答の後の write は全て拒否され、応答の前に ack された write は M1 の履歴にある（quiesce の確認）。
- **`term-failover-unplanned-n2`**: master の process を kill → kubelet の終了報告・nonce 変化（E2）で slave が**自動で昇格**する（回帰試験。昇格までの時間を測る）。その後の旧 master の再起動は `no_reclaim` / Slave。
- **`term-fence-attest`**: E3 の attest の (p, T, holder, nonce) が不一致なら拒否、一回限り、audit の記録、誤った map だけでは attest が出ない。
- **`term-downgrade`**: F > 0 の copy を旧 binary で開く（`is_reserved_key` の接頭辞確認、V-T2）→ 記録が利用者のキーとして見えない・複製されない。


## 10. P6 との関係

- **P6 は P7 に依存しない**（P6 §4.2.1b.2）。P7 は P6 の記録・規則（`copy_state`、R-FROZEN、`left_guard`）の**上に拒否を足すだけ**で、どれも緩めない。
- **R-U の緩和**（P6 の保守的な既定: 再起動をまたぐ `left_pending` の unfence を拒否）: P7 が入れば、unfence を**新しい term（operator が再割当で T+1 を発行 + 今回の boot の ack）**に紐づけて許せる。**ただしこの緩和は P7 の範囲に含めない**（別の承認。Q-T6）。
- **P6 の `copy_state` と P7 の `__flare_repl_master_term` の統合**: 同じ batch に書く（§3.1）。1 つの v2 記録に統合するか、2 キーのままにするかは Q-T7。どちらでも「同じ synced batch」の規則は同じ。

## 11. 確認していないこと（実装前に行う検証）

- **V-T1**: `node::parse` の「末尾の項を読まない」挙動が、binary 形式の index プロトコル（`op_parser_binary_index.cc`）と operator の TCP 経路（`TcpServer.lean` / `TcpClient.lean`）の両方で保たれること。旧 flared に `term=` / `ack=` 付きの行を送る互換試験。
- **V-T2**: 旧 binary（rc67 以前を含む）が `__flare_repl_master_term` を**接頭辞 `__flare_` で予約として除外**するか（unknown reserved key が利用者のキーとして数えられ、複製されないこと）。durable-count E10 と同じ方法で実測する。
- **V-T3**: R2 の永続の順序を、`_shift_node_role`（`cluster.cc:2958-3082`）の全経路（boot shift・map の role 差分・handover の昇格）で確認する。role を DB の外にも持つ経路の列挙（P6 の V13 と同じ）。
- **V-T4**: `pre_proxy_write` / `pre_proxy_read` の `_promotion_refused` の読み取りが同じロック区間で 1 回だけであること（bool の追加が追加のロックを生まないこと）。
- **V-T5**: operator が stats から `boot_nonce` を読む間隔・遅延と、pod 再起動から ack つき map が届くまでの時間（Master の再開時間への影響。rolling 更新の master pod で測る）。
- **V-T6**: 窓（100 ms）の中の role の適用に term の永続（batch 1 回）を加えたときの予算への影響。peer 確認を窓の前に置けること。
- **V-T7**: `repl_term_query` と handshake の拡張が、旧 flared・standby・cross-cluster follower・wal-standby と互換であること（未知の問い合わせ・任意項の扱い）。
- **V-T8**: 台帳の CAS が `status.handovers` と**同じ CR object の同じ resourceVersion**で直列化されること（別 object に置くと CAS の順序が分かれる）。

- **V-T9**（改訂 4）: `repl_term_query`（hint）が旧 flared・standby・cross-cluster follower・wal-standby と互換であること。hint を実装しなくても G が変わらないことのテスト（hint を外した構成で E2E を回す）。
- **V-T10**（改訂 4）: 再起動した master の再開時間（nonce 検出 → CAS#1 → E2a → CAS#2 → map 配送 → 適用）と、E2b（kubelet の終了報告）の遅延を実測する。operator の stats の読み取り間隔が支配的になる見込み（V-T5 と合わせる）。
- **V-T11**（改訂 4）: `flarectl term fence-attest` の経路（CR の注釈 → operator → 台帳の CAS#2）と、`held_term` の降格での `-` への戻しが `_shift_node_role` の全経路（V-T3）で行われること。
- **V-T12**（改訂 4）: `repl_term_fence` の **quiesce**（A4）の実装: 書込関所を閉じた時点で在飛行の書き込み（関所を通過済みでまだ完了していない）を数える・待つ機構が、窓の fence install（`design-handover-window-100ms.md`）と共有できること。待ちの上限と、上限を超えたときの扱い（応答しない＝E1 不成立）。
- **V-T13**（改訂 4）: kubelet の container 終了報告（pod UID・restartCount・`terminated` の状態）から「`nonce_H` の incarnation の終了」を operator が判定できること（E2b）。node 障害・NotReady の間に誤って成立しないこと（成立するのは kubelet が報告した終了だけ）。

## 12. 未決事項（reviewer / ユーザー確認）

> ユーザー決定（2026-12-12）: **悪意ある偽造・認証は範囲外、署名は採用しない**。旧 Q-S1〜S6・Q-T11（署名）は解決済み（採用しない。付録 B）。Q-T12（全 copy の確認を過半数に緩めるか）・Q-T14（確認の TTL）は全 copy 確認の廃止で**不要**になった。

| # | 問い | 既定（本書の案） | 影響 |
|---|---|---|---|
| Q-T1（改訂 4 で変更） | Master pod の再起動のたびに term を増やすか | **増やす**（`T == F` の継続を削除。再起動した旧 master は新しい term が要る） | 再起動ごとに台帳の CAS 2 回と map 1 往復。operator が落ちていると Master が戻れない（K8s 版の flared は今も index なしでは起動しない）。引き換えに TOCTOU の再主張が構造的に無くなる |
| Q-T2（改訂 4 で置換） | 到達できない旧 master がいるときの未計画 failover をどうするか | **自動では昇格しない**（E1/E2 が得られなければ待つ。人の E3 で進む）。§3.7.5 の代償 | 自動昇格を許す（時間・到達不能で昇格）と今と同じ二重 master の危険が残る（G を主張できない）。**この代償をユーザーが受け入れるか**（Q-T15） |
| **Q-T15（新）** | **node 障害・分断で旧 master が応答しないとき、人の判断（E3）なしで先へ進める選択肢を設けるか**（例: node object の削除を E2 とみなす、等） | **設けない**（E1/E2a/E2b/E3 のみ） | 設ける: 可用性は上がるが、その規則が破れる場合（node の再追加・誤削除）に二重 master。設けない: 手動の判断が要る |
| Q-T13 | `fence-attest` の承認の様式と持ち主（管理者のみ・二人承認など） | **管理者 1 人、audit つき**（discard / rebuild と同じ） | 軽いと誤った承認の二重 master の危険、重いと復旧が遅い |
| Q-T16（新） | handover の窓に CAS#2 の 1 回を足してよいか | **足す**（V-T6 で測る。予算を超えるなら窓を中止） | 窓の成功率が下がりうる／安全の列を窓でも省かない |
| Q-T3 | peer 由来の term をメモリのみ、map 由来を永続にする区別でよいか | **よい**（誤接続・古い peer の高い値で永続的に詰まらないため） | 永続にすると誤った応答で copy が永続的に詰まる |
| Q-T4 | 強制の開始を「ratchet（F > 0 でデータ駆動）」にするか、operator が map に明示の強制印を載せるか | **ratchet**（ユーザーの「動作フラグを作らない」規則に合う） | 印を載せると巻き戻った map が強制を外せる |
| Q-T5 | 非 K8s の flarei を範囲外にしてよいか | **範囲外**（移行の対象は operator 構成） | 範囲に入れるなら flarei の台帳の設計が要る |
| Q-T6 | P6 の R-U（再起動をまたぐ unfence の拒否）を P7 で緩めるか | **P7 の範囲外**（別の承認） | 緩めると rollback と旧 master の再起動が重なる場合の人手が減る |
| Q-T7 | term の記録を P6 の `copy_state` v2 に統合するか、別キーにするか | **別キー**（実装順を独立にするため。同じ batch には書く） | 統合は記録が 1 つで単純だが P6 に依存する |
| Q-T8 | lease（時間による失効・自己 step-down）を入れるか | **入れない**（時計の停止で安全にならない。安全の根拠に使わない。§3.7.4） | 入れても新 holder の昇格の根拠にはできない。自己 step-down だけなら可用性を下げる |
| Q-T9 | `term reset`（F を下げる）を人の承認でどう許すか | **discard / rebuild と同じ重さ**（copy を作り直す） | 軽くすると巻き戻しの保護が弱い |
| Q-T10 | operator の観測値の照合（`observed > ledger` で halt）を発行の必須条件にするか | **必須**（§5.2） | stats が取れない間は term を発行しない |

## 付録 A（**採用しない**）: 権威ある発行記録を flared が検証する（operator の署名）— 当初の概要

> **ユーザー決定（2026-12-12）: 悪意ある偽造と認証は範囲外で、署名は採用しない。** 本付録と付録 B は将来の参考として残す。本文の保証（§0.2）は署名に依存しない。

reviewer の選択肢の前者（term と holder の node key を、flared が検証できる発行記録に束縛する）。**認証なしでは不可能**（今の map・peer 応答・ack は誰でも作れる。§3.7 の冒頭）。認証を足すなら次の設計になる。

**仕組み**: operator が台帳の CAS で term を確保した後、**署名した発行記録** `sig(cluster_id, p, T, master_node_key, boot_nonce_ack, issuer_key_id)`（Ed25519）を Master 行に載せる。flared は記録の署名を検証し、`(p, T, node_key)` が自分で、`boot_nonce_ack` が今回の boot の nonce のときだけ Master を適用する。
**効果**: 誤った・再生された・偽造された map（M1 に T=6 を割り当てる行）は、operator の署名を持たないので適用されない。**peer の応答に依存せず、分断中も判定できる**（可用性は今と同じ）。(e2) の穴も閉じる。
**限界**: 署名は「operator が出した」ことしか言わない。operator が台帳の不変条件に反して二重に署名すれば（operator の bug）止められない（§7-1 と同じ）。

**費用**:
- **鍵の配布**: 秘密鍵は K8s Secret（operator pod だけが mount）。公開鍵は ConfigMap で全 flared pod に mount（`key_id` つきの集合）。
- **更新（rotation）**: 公開鍵の集合に新しい鍵を先に配る → **全 flared が新しい鍵を知っていると確認できてから**operator が新しい鍵で署名する（`count_cap` と同じゲート）→ 旧鍵を外す。ゲートが閉じている間は旧鍵のまま。flared が公開鍵を再読み込みする仕組み（SIGHUP か再起動）が要る。
- **危険**: 鍵の不一致（配布の漏れ・更新の誤り）は **cluster 全体で Master が適用できなくなる**（全 partition が書き込み不可）。ゲートと、人の回復手順（署名検証の一時的な無効化は**実行時フラグにしない**ので、image と鍵の再配布になる）が必要。
- **実装**: flared（C++）は今、暗号ライブラリを持たない（grep で確認。暗号は operator の Lean 側の Sha256 / 窓の fence の digest のみ）。依存を足す（OpenSSL か libsodium、nix・image・ライセンス・脆弱性対応）。非 K8s の flarei は対象外。
- **検証の費用**: map の Master 行の適用ごとに署名 1 回の検証（write 経路には無い。**ゼロコストは保たれる**）。
- **残る信頼**: 署名の鍵を持つ operator pod の侵害 = map の偽造と同じ。

**比較（選択の理由）**:
| | §3.7 fail closed（採用） | §14 署名 |
|---|---|---|
| 分断中の重複 term | 止まる（応答がなければ待つ） | 止まる（署名がなければ適用しない） |
| 可用性の代償 | 永久に失われた copy には人の承認。一時的な不通は待つ | なし（鍵の運用に失敗しなければ） |
| 新しい依存・運用 | なし（既存の peer 接続・operator の注釈） | 暗号ライブラリ、鍵の配布・更新、cluster 全体の停止リスク |
| 後継の昇格の穴 (§3.7.4) | 残る（2 つの障害の同時発生） | 閉じる |
| 実装の規模 | flared の問い合わせ + 永続の項目 + attest | flared の検証 + 鍵管理 + operator の署名 + ゲート |

**選択**: 設計 2 版は §3.7 を採る。**新しい依存と cluster 全体の停止リスクを今は持ち込まず**、再主張の側の P1 を fail closed で閉じる。可用性の代償が V-T10 の実測で大きいと分かれば、署名を後続の Issue（Q-T11）として起票する。両者は**排他でない**（署名が入れば §3.7 の確認を緩められる）。


## 付録 B（**採用しない**）: 署名付き authority の完全設計（改訂 3 の内容。節番号 §15.x は本付録内の参照）

> reviewer（rev 2）: peer protocol は未認証なので、全 copy 確認の「競合なし」応答は偽造できる。確認を権威の根拠にするなら応答者と内容の認証が要る。認証しないなら独立した署名済み authority が要る。
> 本付録は後者の完全な設計。**採用しない**（ユーザー決定 2026-12-12）。以下の「§3.7 の全 copy 確認」は改訂 2・3 のもので、改訂 4 で廃止した（本文 §3.7）。
> 採らない場合の扱い: 本文は非悪意の障害だけを対象にし、悪意ある偽造は範囲外とした（§0.1、§7-7）。

### 15.1 署名する記録（Master assignment record、MAR）

operator が台帳の CAS で term を確保した**後**に、1 partition・1 term・1 holder につき 1 つ署名する。

```
MAR v1 = {
  cluster_id,          # FlareCluster の UID（namespace/name でなく UID。CR の再作成で別 cluster になる）
  partition,
  term,                # §5.2 の master_term
  holder_node_key, holder_copy_id,   # P6 の copy_id（DB に永続された識別。node key だけでは作り直した copy と区別できない）
  map_version,         # 発行時の node_map_version（診断と順序の補助。権限の根拠にしない）
  issued_at,           # operator の UTC（壁時計）
  not_after,           # issued_at + L（lease 上限。§15.4）
  key_id               # 署名した鍵
}
sig = Ed25519( "flare-mar-v1\0" || canonical(MAR) )     # ドメイン分離。canonical は固定順・固定幅のバイナリ
```

- Master 行は `mar=<base64(MAR||sig)>` を載せる（約 200 byte。旧 flared は末尾項を読まない、V-T1）。**`ack`（boot nonce）は MAR の外に残す**: MAR は term と holder の権威（長く有効）、ack は「今回の boot の後に決めた」の鮮度（短命）で、役割が別。MAR だけで role を適用させない（再起動後の再生を止めるため。nonce は署名の外だが、攻撃者が ack を偽造しても有効な MAR は operator しか作れないので、偽造 ack で通るのは「operator が過去に正しく出した MAR の再生」に限り、これは §15.3 の単調性と §15.4 の期限が止める）。
- **署名は Master 行だけ**。Slave・proxy 行は権限を与えないので署名しない（R4 のまま）。

### 15.2 flared の検証（R2 の (e) を置き換える）

R2 に (f) を足し、(e1) の全 copy 確認を**必須から外す**（signing が ratchet に入った partition について）:

- (f1) `key_id` が信頼する公開鍵集合にあり、Ed25519 検証が通る。
- (f2) `cluster_id` が自分の cluster（起動時に ConfigMap/Secret の公開鍵と一緒に mount する cluster_id）と一致、`partition` が p、`holder_node_key` / `holder_copy_id` が**自分**と一致。
- (f3) `term` が R2(a) を満たす: `T > F`、または `T == F` かつ `held_term == T` かつ MAR の holder が `floor_holder`（自分）。**`T == F` で holder が `floor_holder` と違う MAR は、署名が正しくても拒否**（`refused(duplicate_term)`。operator の不変条件違反を flared 自身の永続記録で検出）。
- (f4) `now < not_after` かつ `now >= issued_at - skew`（skew は定数）。期限切れは**拒否でなく待機**（次の MAR を待つ。`undecided(mar_expired)`）。
- 通ったら F・`floor_holder`・`held_term`・**`mar_digest`（検証した MAR のハッシュ）**を role の遷移と同じ synced batch で永続（§3.4）。

**ratchet**: copy が一度でも MAR つきの Master 適用を永続したら（`sig_floor = 1` を同じ batch に書く）、以後その partition では **MAR のない Master 行・署名が不正・未知 key_id・期限切れ・T < F の MAR をすべて拒否**する（旧 map・旧形式 map・偽造 map は Master を作れない）。`sig_floor` は下げる経路が無い（人の承認の `term reset` のみ、Q-T9）。実行時フラグは作らない。

### 15.3 再生（replay）と単調性

署名は永久に検証が通るので、**古い正しい MAR の再生**を単調性で止める:
- flared は `T < F`、または `T == F` で別 holder の MAR を**署名が正しくても受理しない**（f3）。F は map と MAR から永続で上がるだけ。
- 旧 master M1（F=5、held=5）に「M1, T=5」の古い正しい MAR を再生すると、`T == F`・holder=自分なので (f3) は通る。これを止めるのが **(f4) の期限** と **§3.7 の peer 確認（reduce-only の hint に降格、§15.5）**・**ack**。つまり**同じ holder・同じ term の再生は、期限内なら M1 を「正当な再起動継続」と区別できない**。これは仕様（term が変わっていなければ M1 が正しい Master）で、operator が term を T+1 に上げて M2 に出した後は、M1 の古い MAR の `not_after` が切れるまでの間だけ窓がある。
  - 窓の長さ = L（§15.4）。**operator は term を上げる前に、旧 holder の MAR が失効する（`not_after` を過ぎる）か、旧 holder が fence された（reachable で降格を確認）ことを待たない**（待てば failover が L だけ遅れる）。残る窓は「M1 が分断で生きたまま、期限内に再起動した」場合だけで、**これは zombie master（§7-3）と同じクラス**で、期限 L が上限を決める。
- 結論: **term が上がった後の再生は完全に止まる。同 term・同 holder の再生は L で上限づけ**。L は §15.4。

### 15.4 期限・更新（lease 上限）と時計

- `L` = 定数（案: 10 分。実行時フラグにしない。V-S3 で決める）。operator は**稼働中の Master の MAR を L/3 ごとに再署名して map に載せる**（term は増やさない。`issued_at`・`not_after` だけ更新、`map_version` は通常の tick）。flared は新しい MAR を受けて `mar_digest` だけを更新する（Master 継続中は適用済みの role に触らない。更新は永続しない＝メモリの `not_after`）。
- **期限切れは reduce-only**: Master として serve 中の process が `now >= not_after` になっても新しい MAR が来ないとき、**step down（`undecided(mar_expired)`、非 serving）**する。期限は権限を**減らす**向きにしか働かない（切れたら止まる。切れないことは許可を与えない）。
  - **operator / API が L より長く落ちると、全 Master が止まる**（可用性の代償）。今は operator が落ちても serve を続ける。**これは §7-3 の zombie 対策を得る代わりに、制御面の障害を書き込み停止に変える**。L と更新間隔が V-S3 の主題。**期限による step down を「flared が自動で入れる」か「期限は起動・再起動時の検査だけに使う（serve 中の Master は期限で止まらない）」かは Q-S4**。既定は後者（serve 中は止めない。期限は**新たに Master を適用する**判定にだけ使う）。後者なら zombie 対策は付かないが、制御面の障害が書き込み停止にならない。
- **時計**: 検証は flared の壁時計と MAR の `issued_at`/`not_after`（operator の壁時計）を比べる。skew が大きい・時計が停止/後退した場合:
  - flared の時計が**遅れる/停止**: 期限切れが検出されない → **許可を与える向きに誤る**（期限切れの MAR を有効と見る）。対策: 期限を許可の根拠にしない — 期限切れの MAR を有効と見ても、それで通るのは (f3) の単調性を満たす MAR だけ（term 巻き戻しや別 holder は通らない）。残る穴は §15.3 の「同 term・同 holder の再生」で、**時計が止まっている間は L の上限が効かない**。flared は monotonic clock（`CLOCK_MONOTONIC`）で「最後に有効な MAR を受けてからの経過」を測り、**受けた時点の operator 時刻と自分の monotonic の対**で期限を判定する（壁時計の後退・停止に依存しない。ただし process の寿命内だけ。再起動で対が失われるので、再起動後は `issued_at` と壁時計を比べるしかない）。
  - 時計が**進みすぎる**: 有効な MAR を期限切れと見る → `undecided(mar_expired)`（止まる向き。可用性の問題）。
  - 結論: 期限は reduce-only。時計の誤りが許可に回るのは「同 term・同 holder の再生」の窓だけで、L と monotonic の併用で狭める。

### 15.5 peer 照会の扱い

署名が入る（`sig_floor`）partition では、**§3.7 の全 copy 確認は必須条件でなくなる**。peer 照会は残すが **reduce-only の hint だけ**（§3.5 と同じ。メモリのみ、高い term・別 holder を見たら止まる、応答なしは何も許さない・何も拒まない）。偽の応答が許可を作れないので、認証が無くても害は DoS（その boot の非 serving）に留まる。`sig_floor` がまだ立っていない partition（移行前）では §3.7 が従来どおり働く（**ただし偽造に対する証明ではない**）。

### 15.6 鍵の配布・更新・失効

- **秘密鍵**: K8s Secret `{cr}-mar-signing`（`ed25519` 秘密鍵、`key_id`）。**operator SA だけが get 可能**（RBAC の resourceNames で絞る。flared の SA・利用者は読めない）。operator は起動時に読み、メモリにだけ保持（ログ・CR・ConfigMap に出さない）。
- **公開鍵**: ConfigMap `{cr}-mar-trust`（`key_id → 公開鍵`、`cluster_id`、`not_before`/`retire_after`）を全 flared pod に mount（読み取り専用）。flared は**起動時に読み、SIGHUP で再読み込み**（再起動不要。mount の更新は kubelet の遅延があるので、operator が「全 flared が key_id X を報告した」を確認してから使う）。登録応答に公開鍵を載せる案は**採らない**（登録は index/map と同じ未認証の経路で、攻撃者が差し替えられる。trust の根は K8s の RBAC が守る mount に置く）。
- **trust の根**: mount された ConfigMap を書ける者 = 公開鍵を差し替えられる者。ConfigMap の書込権限も operator SA と cluster 管理者に限る（RBAC）。**flared を信頼する範囲は「K8s API の RBAC」と同じ**に揃う。
- **ローテーション**（overlap 窓つき、ゲートあり）:
  1. 新しい鍵対を生成し、公開鍵を `{cr}-mar-trust` に**追加**（旧鍵は残す）。
  2. 各 flared は stats に `STAT mar_keys <key_id,…>` を出す。**ゲート**: 全 pod（と standby・image 表）が新 `key_id` を報告するまで operator は新鍵で署名しない（`count_cap` / `term_cap` と同じゲート。`unknown` が空）。
  3. ゲートが開いたら operator が新鍵で署名を始める（既存の MAR は旧鍵のまま `not_after` まで有効）。
  4. 全 Master の MAR が新鍵に更新された（L/3 ごとの再署名で最大 L）後、旧鍵を `retire_after` つきで trust から**外す**。
- **失効・侵害**: 秘密鍵の侵害 = 任意の MAR を偽造できる（§15.8）。手順（人の承認、break-glass）: (1) 新鍵対を作り trust に追加（旧鍵を `revoked` として印を付ける。revoked の鍵の MAR は期限内でも拒否）、(2) ゲート（全 flared が新鍵・revoked を認識）、(3) operator が新鍵で全 Master の MAR を再署名、(4) 旧鍵を削除。**手順 2 の間は旧鍵の MAR が拒否されて Master が一時停止する**可能性があるので、順序は「新鍵の MAR を先に出す → revoked にする」。侵害時は侵害者の MAR が有効な間（最長 L）が窓。

### 15.7 鍵の不一致・紛失（blast radius と break-glass）

| 状況 | 影響 | 回復 |
|---|---|---|
| flared の trust に operator の鍵が無い（配布漏れ・誤った ConfigMap） | **その cluster の全 partition で新しい Master を適用できない**（既に serve 中の Master は §15.4 の既定なら継続。再起動・failover は不可） | ゲートがあるので**通常は起きない**（全 flared が報告するまで operator が署名しない）。起きたら cluster 管理者が trust を直す（ConfigMap の修正 → SIGHUP）。**署名検証を一時的に無効化するフラグは作らない** |
| operator の Secret を失った（紛失） | 新しい MAR を出せない → 新しい Master が決まらない | 新鍵対を作り、**管理者が `mar-trust-reset` を承認**: 新公開鍵を trust に追加（旧鍵は revoked）。ゲートを経由する。保有する Master の既存の MAR は期限まで継続 |
| 一部の flared だけ旧 trust（rolling 更新・mount の遅延） | その pod だけ Master になれない | ゲートが全 pod の報告を待つので、operator は署名しない。報告が揃わない pod が長く残れば operator が alert |
| `cluster_id` の不一致（別 cluster の鍵・CR の再作成） | 全 Master 適用が拒否される | CR の再作成は別 cluster として扱う（意図どおり）。復旧は人の承認で trust を更新 |

**break-glass（人の承認）**: すべて**データの変更**（Secret/ConfigMap/CR の注釈）で行い、flared の動作を変える実行時フラグは作らない。`term attest`（§3.8）は署名の導入後は、(1) `sig_floor` の partition では**署名された attest**（管理者が別の署名鍵、または operator の鍵で署名した `ATTEST` 記録）に置き換え、(2) 署名前の partition は従来どおり。attest も MAR と同じ検証経路に乗せることで、map・peer では進められない性質を保つ。
**blast radius の一文**: 鍵の不一致は「cluster 全体で、新しい Master を適用できない」。serve 中の Master の継続（既定、Q-S4）と、起動時の検証の失敗が**書き込み停止にならないこと**で、最悪でも **failover と再起動ができない**に留める。

### 15.8 限界（署名でも残るもの）

- **operator pod の侵害 / 秘密鍵の流出**: 任意の MAR を署名できる。署名は「operator が出した」ことしか言わない（§7-1 と同じ）。
- **operator の bug による二重署名**（同 term・別 holder）: 台帳の CAS が防ぐが、flared の (f3) は **F・floor_holder を持つ copy** についてだけ検出する（取り残された copy では検出できない）。ただし**署名のない偽造は完全に止まる**ので、§3.7.4 の穴（誤った map による同 term の重複）は**偽造の経路では閉じる**。operator の bug の経路は残る。
- **同 term・同 holder の期限内再生**（§15.3）: L で上限。
- **zombie master**: §15.4 の既定（serve 中は期限で止めない）では残る。Q-S4 で「期限で step down」を選べば L に抑えられるが、制御面の障害が書き込み停止になる。
- **flared の信頼境界**: 公開鍵の mount を書き換えられる者 = 権限を偽造できる。K8s RBAC と同じ信頼。

### 15.9 §3.7 / §3.8 との関係

- 署名を採る場合: `sig_floor` の partition では **§3.7 を必須から外す**（reduce-only の hint、§15.5）。**fail closed の代償（一時的な不通で待つ、永久喪失で人の承認）はなくなる**（鍵の運用に失敗しなければ）。(e2) の穴の偽造経路も閉じる。
- 署名を採らない場合: §3.7 は残る。ただし**偽造された応答を防がない**ので、安全性の根拠とは書かず、「誤接続・遅延・bug に対する防御」とする。reviewer の指摘（応答者と内容の認証）を満たさない。**この場合、認証を足さずに閉じる設計は存在しない**（同 term の保持者の一意性は、独立した権威か認証された全員の合意のどちらかが要る）。
- 両者は排他でない。移行中（`sig_floor` が立つ前）は §3.7 が残る。

### 15.10 暗号ライブラリと費用

- **現状（確認済み、コード読み）**: flared のビルドは暗号ライブラリを**宣言していない**（`nix/default.nix` の buildInputs は boost・zlib・libmemcached・tokyocabinet・libuuid・（rocksdb）。`Dockerfile.flare-node`・`debian/control`・`configure.ac` にも openssl / libsodium が無い）。operator の image は `openssl` の**コマンドだけ**（webhook-cert 用、`Dockerfile.operator`）で、Lean 側に Ed25519 の実装は無い。**推移的に libssl が入っている可能性は未確認**（V-S1）。
- **選択肢**:
  | | libsodium | OpenSSL（libcrypto、≥ 1.1.1） |
  |---|---|---|
  | Ed25519 | `crypto_sign_verify_detached` 1 関数。API が小さく誤用しにくい。小さい依存 | `EVP_DigestVerify`（EVP_PKEY_ED25519）。API が大きく、初期化・メモリ管理の誤りの余地が多い。ただし多くの環境で既に入っている |
  | flared の追加 | nix: `libsodium` を buildInputs に。Debian: `libsodium-dev`。configure.ac に `AC_CHECK_LIB(sodium, …)` | nix: `openssl`。Debian: `libssl-dev`。configure.ac に `AC_CHECK_LIB(crypto, …)` |
  | operator（署名側） | Lean に FFI が必要（C の薄い stub を lake でリンク）、または | **`openssl pkeyutl -sign -rawin -inkey …` を呼ぶ**（image に既にある。Ed25519 は OpenSSL ≥ 1.1.1 / 3.x で `-rawin` が使える。V-S1 で image の版を確認）。**サブプロセスで秘密鍵のパスを渡す**ので、鍵が `/proc` やログに出ないことの確認が要る |
  | 推奨 | 長期は libsodium + Lean の C stub（署名が µs・プロセス境界なし） | **短期は OpenSSL**（operator は既存の CLI で済み、flared の検証だけ libcrypto を足す）。ただし OpenSSL のバージョン差と license（Apache-2.0 / OpenSSL 1.x は特殊）を V-S1 で確認 |
  推奨は**検証側（flared）は libsodium**（誤用しにくく小さい）、署名側（operator）は**当面 OpenSSL CLI**。理由: flared は C++ で追加の依存が小さいことが重要、operator は既に openssl を持つ。ただし**両者の Ed25519 の出力が互換（RFC 8032）**であることを E2E で固定する（S-K）。
- **費用**（実測前の見積り。V-S2 で測る）:
  - **role の変更 1 回**（Master 適用）: Ed25519 検証は 1 回あたりおよそ 50〜100 µs（現代の x86 で libsodium）。ack/MAR の parse は µs 未満。永続の synced batch（ms 級）に比べて無視できる。handover の窓（100 ms の予算）に入れても影響は小さい（検証は窓の前の MAR の受領時に済ませられる）。
  - **MAR の再署名（operator）**: partition 数 × L/3 ごとに 1 回。partition 数が数百でも、1 回 数十 µs（libsodium）〜 サブプロセスなら ms 級。tick を律速しない。
  - **write 1 件あたり: ゼロ**（検証は role の遷移のときだけ。既存の bool を読むだけ。§3.3）。
  - 運用の費用: 鍵の生成・配布・ローテーションの手順、alert（期限切れ・trust の不一致）、人の承認の break-glass。

### 15.11 互換と展開（実行時フラグなし）

`count_cap` / `term_cap` と同じゲートの形:
- **S0'**: flared の署名検証版（inert）。`STAT mar_cap 1`、`STAT mar_keys`、trust の mount と SIGHUP、MAR の parse と検証。MAR の無い map は今のまま扱う（`sig_floor = 0`）。
- **S1'**: operator の鍵・trust・ゲート（`status.marGate`）。開く条件: 全 pod が `mar_cap >= 1` かつ現行 `key_id` を報告、image 表（StatefulSet の template・rollback・backup/restore/migration の image）が `mar_cap >= 1`、`unknown` が空。**ゲートが開く前は MAR を出さない**。
- **S2'（ratchet）**: ゲートが開いたあと、operator が MAR つきの Master 行を出し始める。flared が MAR つきの適用を永続した時点で `sig_floor = 1`（その partition から強制）。以後 MAR なしの Master は拒否。
- **ゲートが開いた後の制約**: `mar_cap` 非対応の image を持つ spec の変更は拒否（`term_cap` と同じ）。旧 flared の pod には Master 行を出さない。
- **更新順**: flared → operator。逆は害は無い（旧 flared は `mar=` を読まない）が保護された、と誤解させるのでゲートが拒否する。
- **移行中の混在**: `sig_floor = 0` の copy は §3.7（偽造に対する証明ではない）で動く。

### 15.12 E2E（追加。reviewer 指定の項目を含む）

- **`mar-forged-peer-answers`**: 偽の peer が全 copy ぶんの「競合なし」応答を返す。`sig_floor` の partition では**偽応答は何も許可しない**（MAR が無い Master 行は拒否）。§3.7 のみの partition（署名前）では**通ってしまうことを特性化テストとして明記**（既知の限界）。
- **`mar-misdirected-connection`**: M1 の `repl_term_query` が別 cluster / 別 partition の flared に繋がる（誤接続）。応答は node key・cluster_id・partition の不一致で数えられない。署名の partition では応答が無くても Master 判定に影響しない。
- **`mar-forged-record`**: (1) 署名なし、(2) 別鍵（未知 key_id）、(3) 署名のバイト改ざん、(4) 別 cluster_id、(5) 別 partition、(6) 別 holder（node key / copy_id 違い）の MAR を Master 行に載せる → すべて拒否、書込不可、DB 不変。
- **`mar-replay-old`**: M1（T=5）→ M2 に T=6 → M1 再起動 → **古い正しい `M1, T=5` の MAR を再生**: `T=5 < F`（M1 が T=6 を見ていれば）または M1 が T=6 を見ていない場合は同 term の再生なので §15.3 の窓（期限 L 内）。期限後は `mar_expired`、**T=6 以上を一度見ていれば即拒否**。窓の挙動を特性化し、L の長さを V-S3 で確認。
- **`mar-replay-newer-term-old-holder`**: T=7（M2）が出た後、M1 に「M1, T=6」の署名正しい MAR → 拒否（T < F）。
- **`mar-duplicate-t6-blocked`**（reviewer 指定）: M2 が T=6 で serving、M1⇄M2 の peer 応答を遮断、M1 に重複 `M1 master, T=6`（偽造・署名なし/別鍵）→ **M1 は serve しない**。operator が正しく署名した MAR を M1 に出すことは台帳の CAS が許さない（同 term の 2 holder）。**さらに operator の bug を模擬**（同 term・別 holder に署名）→ M1 に F=5 で届けば適用してしまう（§15.8 の限界）が、M1 が F=6 を見ていれば (f3) で拒否 — 両方を特性化。
- **`mar-key-rotation`**: 新鍵を trust に追加 → ゲートが閉じている間（一部の pod が新鍵を報告しない）は operator が旧鍵のまま署名 → 全員が報告したら新鍵で署名 → 旧鍵を外す。**全工程で書込が止まらない**。途中で failover を入れても Master が決まる。
- **`mar-wrong-key`**: trust に operator の鍵が無い cluster → 新しい Master を適用できない・既存の serve 中 Master は継続（Q-S4 既定）・alert。trust を直す（SIGHUP）と復帰。
- **`mar-key-compromise-revoke`**: 侵害した旧鍵で偽造した MAR → revoke 後に拒否、新鍵の MAR は通る。
- **`mar-expiry-reduce-only`**: operator を L より長く止める → 新しい Master の適用は拒否（`mar_expired`）、既に serving の Master は既定では継続。時計の後退・停止の注入で、**期限切れの許可への誤りが単調性の外へ出ない**ことを確認。
- **`mar-rollout-gate`**: flared 混在でゲートが閉じている間は MAR が出ない・ゲートが開いた後に旧 image を入れると拒否・`mar_cap` の無い pod に Master 行が出ない。
- **`mar-sign-verify-interop`**: operator の署名側（OpenSSL CLI）と flared の検証側（libsodium）が RFC 8032 のテストベクタと実 MAR の両方で一致する。
- **unit**: canonical の固定（フィールド順・幅・ドメイン分離。1 bit の違いで検証が落ちる）、(f1)〜(f4) の表、`sig_floor` の ratchet、MAR 更新（`not_after` のみ変更）が role を触らないこと、monotonic と壁時計の併用の判定表。

### 15.13 実装前の検証（追加）

- **V-S1**: flared / operator image の OpenSSL・libsodium の有無と版、推移的な libcrypto のリンクの有無、`openssl pkeyutl -sign -rawin` が Ed25519 で使えるか、秘密鍵をサブプロセスに渡す方法で漏れが無いか、ライセンス。
- **V-S2**: Ed25519 の検証・署名の実測（flared の x86/arm、operator）と、handover の窓への影響。
- **V-S3**: L・再署名間隔の値と、operator / API 停止時の Master の挙動（Q-S4）。
- **V-S4**: ConfigMap mount の更新遅延と SIGHUP の再読み込み、ローテーションのゲートの所要時間。
- **V-S5**: binary 形式の index プロトコルに MAR（約 200 byte）が載ること（V-T1 の拡張）。

### 15.14 未決事項（**解決済み: 採用しない**。以下は記録）

| # | 問い | 既定（本書の案） | 影響 |
|---|---|---|---|
| **Q-S1** | **認証基盤（operator の署名と鍵運用）を採用するか** | **ユーザーが決める。** 採らないなら §3.7 は偽造に効かないと明記し、悪意ある偽造は範囲外とする。採るなら §15 | 採る: 暗号依存・鍵運用・cluster 全体の停止リスクと引き換えに、重複 term・偽造 map・偽の peer 応答を止め、可用性の代償（§3.7.5）をなくす。採らない: 依存なし、偽造は止まらない |
| Q-S2 | flared の暗号ライブラリ | **libsodium（検証側）**、operator は当面 OpenSSL CLI | OpenSSL 一本化も可（依存は 1 つだが API が大きい） |
| Q-S3 | 秘密鍵の置き場所 | **K8s Secret（operator SA のみ）** | KMS / 外部 HSM は運用が増える。Secret は etcd 暗号化に依存 |
| Q-S4 | 期限切れで serve 中の Master を止めるか | **止めない**（期限は新規の Master 適用だけに使う） | 止めると zombie の窓が L に抑わるが、operator / API の障害が書き込み停止になる |
| Q-S5 | `term attest` を署名つきにするか | **署名つき**（`sig_floor` の partition） | 署名が無いと attest が偽造できる |
| Q-S6 | L の値と再署名間隔 | V-S3 で決める（案: 10 分 / L÷3） | 短いと operator の依存が強く、長いと再生の窓が広い |
