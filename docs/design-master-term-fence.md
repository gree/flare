# flared の master 権限の鮮度ゲート: partition ごとの単調な master term（P7、設計のみ・改訂 1）

> **状態**: 設計のみ。コードは変えない。設計の承認・実装の開始・有効化は**別々の承認**（P6 と同じ）。
> **基準**: `design/old-master-continuation` の HEAD `2c18edf8` の §4.2.1b（今の flared の挙動のコード確認）と §4.2.1b.4（P7 のスケッチ）。
> **関連**: `design-old-master-continuation.md`（P6。`__flare_repl_copy_state`、`left_guard`、R-FROZEN、R-U）、`design-handover-window-100ms.md`（fence 世代）、
> `design-authoritative-history.md`（history `gen`）、`design/durable-key-count` の `design-durable-key-count.md`（予約キー、`count_cap` ゲート）。
> **起票**: P6 §4.2.1b.3 の Q-O（ユーザー確認待ち）。設計は可逆なので先行した。

## 0. 結論

1. **今の flared は、再起動した旧 master に古い map か誤った Master 割当が届くと、書き込み可能になる**（P6 §4.2.1b の表。`_shift_node_role` は `promotion_forbidden` と partition binding しか見ず、書込関所は「map が自分を master と言う」だけを見る）。
   修正は **flared 側の鮮度ゲート**でなければ入らない（権限の源が index だけで、flared に独立した検査が無いため）。
2. **既存の単調な値のうち、そのまま term に使えるものは無い**（§1.2 の表）。新しく **partition ごとの `master_term`**（uint64、operator の台帳が CAS で発行）を足す。
3. **term は「権限を足さない」**: flared は term を使って**拒否・停止の方向にだけ**判断する。term が高い・新しいことは、Master になる必要条件であって十分条件ではない
   （既存の `promotion_forbidden`・binding・operator の promotion evidence は全部残る）。
4. **規則の核**（§3、精密な定義は §3.2）:
   - map の term が自分の既知の term（永続した floor と、この process が見たもの）より**小さい**map は stale として、その partition について**適用しない**。
   - **Master を適用してよいのは、(i) `T > floor`（より新しい term）、または (ii) `T == floor` かつ自分がその term の保持者として永続記録に残っている**とき、**かつ**
     その term の割当が**今回の boot の nonce の echo（`ack`）つき**のときだけ。いずれも **role の適用と同じ synced batch で term を永続化してから** role を有効にする。
   - 条件を満たすまで**非 serving**（今の `_promotion_refused` と同じ関所。追加の per-write 費用なし）。
5. **peer の照会は reduce-only**: peer が高い term を報告したら止まる。peer の応答は**メモリにだけ**置き、永続化しない（偽の高い値で永続的に詰ませない）。応答が無いことは**許可にも拒否にも使わない**。
6. **有効化はフラグでなくデータの棘（ratchet）**: flared が一度でも term > 0 を永続化したら、その partition は以後 term 必須（term の無い map は stale）。
   operator は `count_cap` と同形の**ゲート**（全 reader が term 対応と確認できるまで term を出さない）で有効化する。実行時のフラグは無い。
7. **限界**: operator（control plane）が term ごと誤った割当を出せば止められない。台帳（CR）が巻き戻れば、operator が copy の観測値（`master_term_seen`）と照合して**検知して halt**する範囲までしか守れない（§7）。
8. **規模**: write 1 件あたりの追加費用は**ゼロ**（既に読んでいる bool 1 個）。term の比較は map 適用・peer 応答・replication handshake のときだけ。term の永続化は master が変わるときの synced batch 1 回。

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

- 守るもの: **「ある partition の Master として書き込みを受ける copy は、同時にただ 1 つ」**（operator の台帳の上で）。flared 側は、台帳より新しい決定を**自分の知る範囲で**破らないことを保証する。
- 脅威: (T1) 再起動した旧 master に届く古い map（古い ConfigMap・遅延・index の巻き戻し）、(T2) 古い map が role の割当まで古い（旧 master を Master と言う）、(T3) 誤った Master 割当（operator の古い状態・bug・競合）、(T4) 偽の peer 応答。
- **範囲外**: 起動したまま network 分断された旧 master（zombie master）。term は再起動・map 更新・peer / handshake の契機でしか効かず、時間による権限の失効（lease）は無い（§7、Q-T8）。operator が term ごと誤る制御面の誤り（§7）。

## 3. flared の規則

### 3.1 状態（partition p ごと、コピー自身が持つ）

永続（コピーの DB の予約キー。`is_reserved_key` に加える。**stream / snapshot の対象外**。P6 §4.2.1a と同じ扱い）:

```
__flare_repl_master_term   v1 <copy_id> <p> <term_floor> <held_term|-> <digest>
```

- `term_floor` (F): この copy が **map で**見た p の term の最大（永続）。
- `held_term`: この copy が**Master として適用した最後の term**（無ければ `-`）。同じ term の再起動継続の判定にだけ使う。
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
- (a) `T > F`、または（`T == F` かつ `held_term == T`、つまり自分がこの term の保持者として記録されている）。`T < F` は R1 で既に除外。
- (b) `T > term_hint[p]` または `T >= term_hint[p]` で hint の保持者が自分（§3.5）。`term_hint[p] > T` のとき `refused(peer_higher_term)`。
- (c) **ack が今回の boot_nonce と一致**する（§3.6）。`ack` が無い・不一致は `undecided(no_fresh_ack)`（**拒否ではなく待機**。次の map を待つ。**Master 行の term と ack を同時に満たす map だけ**が通す）。
- (d) 既存の検査（`promotion_forbidden`、partition binding、P6 の `left_guard` / `left_pending`）をすべて通る。term はこれらの**後ろに足す**もので、緩めない。
- (e) §3.5 の peer 確認（best-effort、reduce-only）で「より高い term / 別の保持者」の応答が無い。
- 通ったら **`term_floor = max(F, T)`、`held_term = T` を role の遷移と同じ synced batch で永続**し、durable になってから role を有効にする（その後で `history_on_promotion`）。

**(R3) 既に Master として serve している process が受ける map**:
- 同じ term・同じ Master（自分）: 何もしない（**継続。term の再 ack は要らない**。ack の検査は role の適用の遷移でだけ行う）。
- 自分の partition の Master 行の term が `serving_term` より**高く**、別の node が Master: 通常の降格（今の `_shift_node_role` の経路）。F を同じ batch で上げる。
- term が `serving_term` より**低い**: R1（無視）。
- term が同じで **Master 行の node が別**: 台帳の不変条件（1 つの term の保持者は 1 つ）違反。`refused(duplicate_term)`、alert。serve を止める（reduce-only）。

**(R4) Slave / proxy の適用**: R1 の後に今の経路。Slave の適用の batch で `term_floor` を上げる（`T > F` のときだけ書く。map が来るたびには書かない）。
Slave の role は権限を与えない（truncate を伴う full dump で後継に揃う）ので、**term が無い map でも Slave の適用は今のまま**許す（ただし F > 0 の partition では R1 が先に効く）。

**(R5) 再起動直後**: F > 0 の copy は `authority_state = undecided` で起動し、**map の Master 行が自分を指していても R2(c) の ack を満たすまで role を適用しない**。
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

- crash が batch の前: 何も変わっていない（再起動して再判定）。batch の後・role の前: term record が `held_term = T` を持つが role は未適用。再起動後は R2(a) の「(ii) T == F かつ held」で、新しい ack と map があれば適用する。
  **記録の後ろに副作用が出ないので安全側**（term は上がるだけで権限は増えない）。
- P6 の R-FROZEN（undecided / broken / unknown / fenced の間は旧コピーに永続変更をしない）とは、**undecided の間は term も永続しない**（`term_seen_map` はメモリのみ）。
  永続するのは role の遷移の batch だけ。したがって「古い map を見ただけで DB が変わる」ことは無い。**フロアが上がるのは、Slave / Master として実際に遷移したとき**（R2 / R4）。
  これは R1 の検査が「メモリの値と、直前の再起動で永続された F」の大きい方を使うことと両立する。

### 3.5 peer の照会（reduce-only）

- 追加する問い合わせ: `repl_term_query <p>`（新しい text コマンド。応答は `TERM <seen_map> <serving_term|0> <role> <boot_nonce_hex>`）。**flared から flared へ、既存の peer 接続（`repl_sync` と同じポート）**で行う。
- 呼ぶ契機: (i) Master を適用する直前（R2(e)）、(ii) boot 後 Master の application が `undecided` の間に 1 回（定期でなく、次の map を待つ間の補助）。**write 経路では呼ばない**。
- 宛先: **自分が持つ map の同じ partition の他の copy**（slave / prepare）。**自分の map が古いと宛先も古い**が、reduce-only なので害は小さい（見つからなければ拒否しないだけ）。
- 判定（すべて**権限を減らす向き**）:
  - 応答の `serving_term` または `seen_map` が `T` より**高い** → `term_hint[p] = その値`、`refused(peer_higher_term)`。
  - 応答が「別の node が `T` の保持者」を示す → `refused(duplicate_term)`。
  - 応答が無い・低い・同じ・不正 → **何もしない**（許可の根拠にしない。応答が無いからといって `ok` にしない。**`ok` にするのは R2 の (a)〜(d) だけ**）。
- `term_hint` は**メモリのみ**で、永続しない。理由: peer protocol に認証が無い（P6 §4.2.1a）ので、偽の巨大な term を永続すると、その copy が**以後の正当な割当をすべて拒否する**永続的な詰まりを作れる。
  メモリだけなら、攻撃（または peer の bug）の影響は**その boot の間の非 serving**に留まり、再起動で消える。`term_hint[p] > T` の間は、map の term がそれを超えれば（`T' >= hint`）解除する（hint は「さらに新しい割当が来るまで待て」であって、永続の拒否でない）。
- **map から得た term は永続する**（R2 / R4 の batch）。map は今も権限の源（P6 §4.2.1b の表）で、map を信じる範囲は今と同じ。信頼は増えない。

### 3.6 新鮮さ: boot nonce と ack

- flared は起動ごとに 128 bit の `boot_nonce` を作り、**stats（`STAT boot_nonce`）と登録の要求（`node add` の末尾の任意項）**で公開する。operator は**既に定期的に pod の stats を読んでいる**（`Main.lean:1165`）ので、同じ読み取りで取る。
- operator が Master 行を発行するとき、**その node の直近に読んだ `boot_nonce` を `ack=<hex>` として行に載せる**。flared は自分の `boot_nonce` と一致する `ack` だけを「今回の boot の後に operator が決めた」と見なす。
- nonce が言うのは**「過去の map の再生ではない」ことだけ**（署名ではない。偽造はできるが、偽造できるのは今回の boot の nonce を知る者、つまり flared に接続できる者＝今の map の投稿者と同じ信頼）。
  **「index の状態が最新である」ことは言わない**（それは台帳の CAS と §7 の照合が担う）。
- **index / API の不通**: 今と同じく、K8s 版の flared は登録の応答を適用するまで listen しない（`startup_node` が index に `node add` できなければ起動を失敗、`flared.cc:344-361`）。
  起動後に operator の map が来ない間も、`undecided` のまま **Master にならない**（non-serving、書込関所が閉じる）。**API 不通でも書き込めるようになる経路は無い**。
  既に Master として serve している process は、不通の間も今のまま serve を続ける（zombie の問題は範囲外、§2、Q-T8）。

## 4. 起動と再起動後の振る舞い（シナリオ）

旧 master M1（term 5、F=5、held=5）が kill され、operator が M2 を term 6 で Master にした後、M1 が再起動する。

| 場合 | M1 に届くもの | 今 | P7 |
|---|---|---|---|
| (a) API / index 不通 | なし | 起動しない（listen しない）。**今も安全** | 同じ。起動後に map が来ない場合も `undecided` で Master にならない |
| (b) 古い map（M1 が master、term 5） | 古い ConfigMap / 遅延 map: `M1 master, term=5`（ack は旧 boot のもの or 無し） | **書き込み可能になる** | R2(c): ack が今回の boot_nonce と一致しない → `undecided(no_fresh_ack)`。Master にならない。ack を偽造して通れても R2(e) の peer 確認（M2 が `serving_term=6` と答える）で `refused(peer_higher_term)` |
| (b') 古い map（term 無し、旧形式） | term の無い map | 同上 | F=5 > 0 なので R1（term 欠落 = 0 < 5）で無視 |
| (c) 誤った Master 割当（term を伴う） | operator の古い・誤った判断で `M1 master, term=5/6` | **書き込み可能になる** | `term=5`: (b) と同じ。`term=6`（M2 の保持者と同じ term）: 台帳の不変条件違反。M1 側は peer 確認で M2 の `serving_term=6`・別の node を見て `refused(duplicate_term)`。**`term=7`（operator が正規の CAS で発行した）は止められない**（§7 の限界。これは operator の promotion evidence・P6 の `left_guard` / binding が受け持つ） |
| (d) 正しい map（M1 は proxy / slave、term 6） | 正しい map | slave として再同期 | 同じ。R4 で F=6 に上げる batch を書く |

どの場合も M1 は**新しい epoch の Slave としてだけ**再合流する。M1 が Master を適用していないので `advance_source_epoch("promotion")` も呼ばれない（誤った source epoch が発行されない、という今の被害が止まる）。

**全 pod が同時に再起動する場合（rolling でなく全停止）**: すべての copy が `undecided` で起動する。operator は各 pod の stats から `boot_nonce` を読み、**台帳が「Master は M1、term 5」と言い続けていれば（Master の交代が無い）、M1 の新しい `boot_nonce` を ack として載せた map を再発行する**（term は増やさない、R2(a)(ii)）。
peer が全員まだ起動していなくても R2(e) は「応答なし = 何もしない」なので**待たされない**。したがって全停止後の復帰の可用性は今と変わらない（operator の map が来れば Master になる）。

## 5. operator の発行規則

### 5.1 台帳

`status.masterTerms`（FlareCluster の CR status。窓の台帳 `status.handovers` と同じオブジェクト、`fence.gen` と同じ CAS）:

```
masterTerms:
  - partition: 3
    term: 6
    master: <node key>
    grantedUnderGen: <fence.gen / leaseTransitions>   # 発行した leader の世代（監査用 + CAS の前提）
    since: <time>
```

### 5.2 発行の規則（単調性）

- **新しい term を出す契機**: その partition の **Master の node key が台帳上で変わる**とき（failover、計画的 handover の V2、初回割当、Master を一度外してから同じ node に再度与えるとき）。
  **Master が変わらない間は同じ term を使い続ける**（map の tick ごとの再送、同じ node の pod 再起動での ack の更新では増やさない。ack だけが再発行される）。
- `new_term = max(台帳の term[p], 観測した master_term_seen[p]) + 1`。**観測値**: operator が既に取る stats に `STAT master_term_seen_<p>`（`F`）を足し、到達できた copy すべての最大を取る。
  台帳より観測の方が大きければ **台帳が巻き戻っている**ので発行せず halt（§7）。
- **CAS**: `status.masterTerms[p]` の更新は、**promotion の intent と同じ CR の CAS**（resourceVersion）で、読んだ値の `fence.gen == 自分の世代` を条件にする。
  **term が台帳に書けた後で**map を発行する（term が map に載るのは、台帳に載った後だけ。台帳に書いて map を出さなかった term は欠番になるだけで害は無い。単調で、密でなくてよい）。
- **leader の交代をまたいだ単調性**: 新しい leader は台帳（CR）を読んで続ける。台帳は leader ごとでなく CR に 1 つなので、leader の交代で term は戻らない。古い leader が台帳に書く書き込みは CAS（resourceVersion と `fence.gen`）で 409 になる（窓の設計 S-F と同じ機構）。

### 5.3 既存の世代との関係

| 世代 | 役割 | term との関係 |
|---|---|---|
| Lease `leaseTransitions` = 台帳の `fence.gen`（leaderGen） | **誰が発行する権限を持つか**（operator の leader） | term の発行の**前提**（CAS の条件）。term の値は gen から導かない。gen が上がっても term は上がらない |
| 窓の `fence_install` の gen（flared が永続する窓の世代） | 窓の操作の stale leader 拒否 | 別軸。計画的 handover では、後継の term（T+1）は**窓の前の intent の CAS で台帳に確保**し、窓の中の ConfigMap 書き込みは**その term を載せるだけ**（窓の中で新しい発行はしない。窓は 100 ms の予算） |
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
| S1 | **operator の台帳とゲート**。`status.masterTermGate`。ゲートが開くのは、(i) 全 pod の stats が `term_cap >= 1`、(ii) StatefulSet の template の image、(iii) rollback 対象の image、(iv) backup / restore / migration の image が `term_cap >= 1`（`count_cap` の reader 表と同じ。image annotation `flare.io/term-cap`）、(v) `unknown` が空。**ゲートを開いたあと**に初回の term（観測最大 + 1。通常 1）を台帳に書き、map に載せる | **ここで初めて ratchet が回る**（F が 1 以上になった partition から強制） |
| S2 | 有効化の追跡: operator が全 copy の `master_term_seen_<p>` が台帳の term と一致することを一覧で確認（P6 の V15 と同形）。揃わなければ「保護されていない partition」として alert | 強制の範囲の可視化 |

- **ゲートが開いた後の制約**: operator は、term 非対応の image を持つ spec の変更（template の image、rollback image、新しい standby）を**拒否**する（reconcile の拒否 + condition。`count_cap` の 5.7.3.2 と同じ）。
- **混在**: 旧 flared（term 非対応）は `term=` を無視し、**今と同じ挙動のまま**（保護されない）。operator のゲートが S1 で全 pod を要求するので、混在状態は**ゲートが閉じている間だけ**。ゲートが開いた後に旧 image の pod が現れた（手動の変更・回復）場合: operator は `term_cap` を読めない node に Master 行を出さない（§5.4）。
- **更新の順序**: flared（S0）→ operator + ゲート（S1）。逆は不可（operator が先に term を出しても旧 flared は無視するだけなので害は無いが、保護された、と誤解させる。ゲートが拒否する）。
- **downgrade（term-aware な flared を旧 binary へ戻す）**: F > 0 の copy は旧 binary で開くと予約キーを無視して動く。**旧 binary の `is_reserved_key` が `__flare_` 接頭辞を除外する前提を V-T2 で確認**（durable-count の E10 の教訓。接頭辞で除外されなければ記録が利用者のキーとして数えられる・複製される）。
  rollback image を `term_cap` 非対応にすることは、ゲートが開いている間は拒否される。

### 6.3 非 K8s の flarei

flarei（index を operator でなく flarei が担う構成）は term を出さない。この構成では F = 0 のまま、**今と同じ挙動で保護されない**（範囲外、Q-T5）。移行の対象（K8s の operator 構成）だけが対象。

## 7. 限界（正直に）

1. **operator が term ごと誤る場合**（bug・誤った promotion evidence・人の誤操作）は止められない。operator が正規の CAS で `M1 master, term=7` を発行し、M1 の ack も正しければ、M1 は適用する。
   この場合の防御は term でなく、operator の promotion evidence（`PromotionEvidence.lean`）・flared の `promotion_forbidden`・binding・P6 の `left_guard`。**P7 は「古い・巻き戻った・重複した決定」を止める**もので、「新しい・誤った決定」は止めない。
2. **台帳（CR）の巻き戻し**（etcd の restore、CR の再作成）: operator は発行前に copy の `master_term_seen_<p>` を観測して、台帳より大きければ **halt**（人の判断）にする（§5.2）。
   ただし観測できる copy が**すべて**台帳と同じく古い（巻き戻りが全 copy に及ぶ）場合は検知できない。copy 側の F が守るのは、**少なくとも 1 つの copy が新しい term を見ている**場合だけ。
3. **zombie master**（起動したまま分断された旧 master）: term は map・peer 応答・handshake の契機でしか効かない。時間による失効（lease）は無い。
   ただし分断が解けて slave（後継）が handshake で新しい term を言えば、旧 master は止まる（§3.3）。分断が続く間の書き込みは今と同じく失われうる。**lease を足す設計は別**（Q-T8）。
4. **偽の peer 応答**: reduce-only なので、偽の高い term は **その boot の間の非 serving**（DoS）に留まる。偽の「問題なし」は何も許可しない（許可は R2 の (a)〜(d) だけ）。
5. **map の偽造**（flared に接続できる者）: map は今も署名が無い。ack は boot_nonce を知る者になら偽造できる。**P7 は map の認証を足さない**（足すなら別設計。署名つきの map が必要）。偽造された巨大な term を map 経由で F に永続されると、その copy は以後の正当な割当を拒否する。
   この「永続の詰まり」は `term reset`（人の承認）で解く。peer 応答でなく **map 由来だけを永続する**のは、map が今も権限の源であり信頼を増やさないため（§3.5）。
6. **発見できない前提**: F は「その copy が一度は新しい term を見た」ときだけ効く。M1 が term 6 を一度も見ていない（M2 に昇格した事実を知らない）状態で、ack つきの**正規の**再割当が来た場合、M1 は peer 確認（best-effort）以外に拒否の根拠が無い。
   だから §5.2 の観測値の照合（operator が M2 の `master_term_seen=6` を見て、M1 に term 5 の継続を出さない）が主線で、flared の F は第二の線。

## 8. 規模（10 倍のアクセス）

- **write 1 件あたり**: 追加の比較・ロック・メモリ確保は**ゼロ**。既に読んでいる `_promotion_refused` に畳んだ bool（§3.3）。
- **read**: 同じ bool（読み込みも refused の間は拒否。stale な master からの読みを返さない。今の `pre_proxy_read` と同形）。
- **map 適用**: 既に node 数（数十〜数百）で走査している。partition 数 × uint64 比較の追加。
- **map の大きさ**: Master 行に `term=` と `ack=`（約 40 byte）。Master 行は partition 数だけ。
- **永続**: master の変更ごとに synced batch 1 回（昇格時の既存の WriteBatch と同じ区間）。通常運転では 0。
- **peer 確認**: Master の適用の前（昇格・再起動）にだけ。**handover の窓（100 ms の予算）の中では行わない**: 後継の peer 確認は**窓の前**（`open` の段）に済ませ、窓の中の role の適用は term の永続（batch 1 回）だけにする（V-T6 で窓の予算への影響を測る）。
- **operator**: 既に取っている stats に 1 行（`boot_nonce`）と `master_term_seen` の partition 数ぶんを足す。台帳の書き込みは master の変更ごと。

## 9. テスト

### 9.1 unit（C++ cutter、`flare_unit` 系）

- **R1〜R5 の表**: `(F, held, T, ack の有無・一致、hint, 既存の検査の結果)` の組合せ全部（T<F / T==F held / T==F 非保持 / T>F、ack なし / 不一致 / 一致、term 欠落 map で F>0 / F=0、hint が高い / 同じ / 低い）の期待を固定する。
- **永続の順序**: batch の前・後・role の前での crash（`crash point` 注入）で、再起動後に Master にならない・F が下がらない・role が F より先に有効にならない。
- **R-FROZEN との両立**: undecided / refused の間に DB が変わらない（バイト単位でなく論理の不変、P6 の定義）。
- **peer reduce-only**: 偽の高い term → メモリのみ・非 serving・再起動で消える・永続しない。偽の低い term・無応答 → 状態を変えない（`ok` にならない）。
- **handshake**: slave の seen が高い → master が refused。旧 flared の相手（拡張なし）に対して接続が壊れない。
- **関所**: 書込関所の bool の読み取りが 1 回であること（追加の比較が write 経路に無いこと。実装レビューの項目 + 命令数でなくコード上の確認）。
- **Lean（operator）**: 台帳の発行の単調性（`new_term = max + 1`、CAS、leader の交代）、1 つの term の保持者が 1 つ、`observed > ledger` で halt、ゲートが開かなければ term を出さない。形式化は `StateMachine` の既存の不変条件に足す。

### 9.2 flared の cutter / 結合

- 旧 master の DB を `F=5, held=5` で用意し、(a) index なし、(b) 古い map（ack なし・ack 不一致・term 5・term 欠落）、(c) 誤った Master 割当（term 5 / 6 / 重複）を与え、**書き込みが `proxy_request_error_partition` になる**こと、Master にならないこと、`advance_source_epoch` が呼ばれないことを確認。
- 正しい map（Slave, term 6）で Slave として再同期し、F が 6 に上がること。

### 9.3 kind E2E（失敗注入つき。P6 §13.2 の `…-restart-after-failover-*` の受け入れ試験として足す）

- **`term-restart-api-down`**: M1 を kill → operator が M2 を term 6 で昇格 → operator / index を停止した状態で M1 を再起動 → 書き込み不可、listen しない。operator を戻すと M1 は Slave として再合流（M2 の epoch 6 の下）。
- **`term-restart-stale-map`**: 上と同じで、operator が**古い ConfigMap（M1 が master、term 5）**を返す（ConfigMap を巻き戻す注入）→ M1 は書込不可・`undecided`・`master_term_stale_total` or `no_fresh_ack`。M2 が唯一の書込先であり、**M2 に書いた値が M1 へ失われない**。
- **`term-restart-wrong-master`**: operator が誤って `M1 master`（term 5 / 6）を出す注入 → M1 は書込不可（peer 確認で `refused(duplicate_term)` / `peer_higher_term`）。**term 7 を正規に出す operator の bug は止まらない**ことを**特性化テストとして**明記（既知の限界）。
- **`term-full-restart`**: 全 pod 同時再起動 → 台帳に従い同じ term で再開し、書き込みが再開する（可用性が今と同じ。peer が起きていなくても待たされない）。
- **`term-ledger-rollback`**: 台帳を巻き戻す注入 → operator が `observed > ledger` で halt し、term を出さない。人の承認後に再開。
- **`term-leader-change`**: failover の途中で operator の leader を交代 → term が戻らない・重複しない（2 つの node が同じ term を持たない）。
- **`term-handover`**: 計画的 handover（窓）で term が T → T+1 に進み、窓の予算が守られ、旧 master（`left_*`）は Slave として再合流。
- **`term-mixed-version`**: (1) S0 の flared と旧 flared の混在 + term を出す operator（ゲートが開かない → term が出ない）、(2) ゲートが開いた後に旧 image の pod を入れようとする → 拒否、(3) 旧 flared の pod には Master 行が出ない、(4) rollback image が旧 → 拒否。
- **`term-rollout-order`**: operator を先に更新 → ゲートが閉じたまま・挙動が今と同一。flared を後に更新 → ゲートが開く。
- **`term-peer-forged`**: 偽の peer が高い term を返す → M は非 serving（メモリのみ）・再起動で回復・F は上がらない。偽の「低い term」は何も許可しない。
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

## 12. 未決事項（reviewer / ユーザー確認）

| # | 問い | 既定（本書の案） | 影響 |
|---|---|---|---|
| Q-T1 | Master pod の再起動のたびに term を増やすか（毎回 operator が T+1 を発行し ack を更新）、同じ term の継続（`T == F` かつ保持者、ack のみ更新）を許すか | **継続を許す**（term は Master の node が変わるときだけ増える。台帳の変更が通常運転で 0） | 増やすと再起動ごとに台帳の CAS が要り、operator が落ちていると Master が戻れない。許すと「同じ term・同じ node」の再起動は peer 確認と ack だけが守る |
| Q-T2 | peer 確認を best-effort（応答なしは拒否も許可もしない）にするか、必須にするか | **best-effort**（全停止後の復帰が止まらないため） | 必須にすると、peer が全員 down のとき Master が戻れない（可用性が今より悪くなる） |
| Q-T3 | peer 由来の term をメモリのみ、map 由来を永続にする区別でよいか | **よい**（偽の peer 応答による永続の詰まりを避ける） | 永続にすると偽の応答で copy が永続的に詰まる |
| Q-T4 | 強制の開始を「ratchet（F > 0 でデータ駆動）」にするか、operator が map に明示の強制印を載せるか | **ratchet**（ユーザーの「動作フラグを作らない」規則に合う） | 印を載せると operator の map がフラグの役割になり、巻き戻った map が強制を外せる（弱い） |
| Q-T5 | 非 K8s の flarei を範囲外にしてよいか | **範囲外**（移行の対象は operator 構成） | 範囲に入れるなら flarei の台帳（永続の場所）の設計が要る |
| Q-T6 | P6 の R-U（再起動をまたぐ unfence の拒否）を P7 で緩めるか | **P7 の範囲外**（別の承認） | 緩めると rollback と旧 master の再起動が重なる場合の人手が減る |
| Q-T7 | term の記録を P6 の `copy_state` v2 に統合するか、別キー `__flare_repl_master_term` にするか | **別キー**（P6 と P7 の実装順を独立にするため。同じ batch には書く） | 統合は記録が 1 つで検査が単純だが、P6 に依存する |
| Q-T8 | zombie master（分断された旧 master）の lease による失効を P7 に入れるか | **入れない**（別 Issue。時間の前提が要る） | 入れないと分断中の旧 master の書き込みは今と同じく失われうる |
| Q-T9 | `term reset`（F を下げる）を人の承認でどう許すか | **discard / rebuild と同じ重さ**（copy を作り直す）。copy 単位の在庫と承認の様式は実装時に設計 | 軽くすると巻き戻しの保護が弱くなり、重いと偽の巨大な term の永続の詰まりの復旧が遅い |
| Q-T10 | operator の観測値の照合（`observed > ledger` で halt）を発行の必須条件にするか | **必須**（§5.2。台帳の巻き戻しを検知する唯一の経路） | 必須にすると stats が取れない間は term を発行しない（failover の遅れ。ただし failover の evidence も stats に依存している） |
