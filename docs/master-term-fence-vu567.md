# master term fence（P7）改訂 6 の実装前検証 V-U5 / V-U6 / V-U7（証拠と判定）

> 対象: `docs/design-master-term-fence.md` 改訂 6（cf3bae81）の §I-3 O3/O4、§I-2.7、§I-4.2.1、§I-6 の V-U5〜V-U7。
> 方法: コードの読み取り（file:line）と、`flare_operator/FlareOperatorTests/UnitTestsMasterTermVU.lean` の単体試験（今のコードの事実を固定する。operator の動作には何も接続していない）。行番号は本 commit の基点（cf3bae81 の次の commit）。
> 結論は設計書の改訂 7（§I-6.1）に反映した。

## 判定の一覧

| # | 判定 | 要点 |
|---|---|---|
| **V-U5** | **成り立たない → 設計変更**（M 側の member 集合は昇格候補を覆わない。operator 側の「昇格 member ゲート」を足し、O4.2 の「複製の相手」を削除） | ① 昇格候補は operator の**現在の** map の Active slave で、M の map が古ければ M は知らない。② masterless 補充の最後の手段の段は、map 上 p の slave でも master でもない node（`lastMasterOf = p` の Proxy。この印は**配信されない**）や Prepare の slave を選ぶ。③ 「M の複製の相手」を数える仕組みは flared に無い |
| **V-U6** | **変更つきで成り立つ**（settle は **1 か所**に入る: `commitChecked` ＋窓の `windowFastCommit`。TCP 登録経路は旧 master が居ない場合だけ。ただし 2 点の変更が要る） | ① **settle は master 行が消えた後の masterless 補充にも必要**（改訂 6 は対象外としていた）。② 候補が probe されない経路がある（Prepare・NotReady・Terminating）ので **heartbeat の対象を Ready だけにしない**。planned（drainProven）は対象外 |
| **V-U7** | **変更つきで成り立つ**（`UnreachableNode.step` の意味は保てるが、heartbeat を probe に**そのまま置換してはいけない**） | ① 今の probe は **Ready かつ非 Terminating の pod だけ**に、**5 s 以上あいた pass ごと**に送る。heartbeat は全 pod（NotReady・Terminating を含む）に送るので、`step` に渡す集合は Ready のままにする（試験で固定）。② probe の周期は **5 s ＋ pass の所要**で、pass が 2 s を超えると S の前提（gap < S−1）が崩れる → **heartbeat を pass から切り離した専用の周期処理にする**。③ flared には `operator_seen_at` に使える既存の信号が無い（新 op が必要） |

---

## V-U5: 昇格候補は M の member 集合に入るか

### 結論

**入らない場合がある（成り立たない）。** operator の昇格経路が選ぶ node の集合は、O4.2 の member 集合（M の最新の map の p の全 copy ∪ M の複製の相手）より広い。

### 証拠

**1. 昇格を決める経路が選ぶ集合（operator 側）**

| 経路 | 候補の条件 | 出典 |
|---|---|---|
| 未計画 failover（dead / unreachable / NotReady 6 tick / pod 不在） | **operator の現 map**の `partitionMap` で p の slave かつ `state == Active`（`findActiveSuccessor`）。Ready でない Active slave は `followUnfit` に入り除外 | `K8sReconciler.lean:47-53`、`:455-500`、`:1122-1126`（`failoverCandidates`）、`Main.lean:2386-2400` |
| graceful drain | 同上（`findActiveSuccessor`） | `K8sReconciler.lean:529-561` |
| masterless 補充 tier 1（Active slave） | p の slave・Active・pod live・非 excluded | `K8sReconciler.lean:1463-1520` の `isActiveSlave` |
| masterless 補充 **tier 2（最後の手段）** | `n.lastMasterOf == p`（役は何でもよい。Proxy でもよい）で非 Down・live・data-bearing。または `n.partition == p ∨ lastMasterOf == p` の **Prepare を含む**非 Master の data-bearing | `K8sReconciler.lean:1531-1562` |
| 登録（TCP） | 候補を持つ分岐は `autoAssign` の zombie guard だが、TCP の呼び出しは live list = 登録した node だけ。しかも p0 に resident が居ると呼ばれない | `Reconciler.lean:538-560`、`autoAssign` `:238-340` |
| 計画的 handover | 台帳の successor = 「p の Active な replica」（`succOk`）。prepare・arm を successor に直接送る | `Main.lean:497-507`、`Handover.lean:662-684` |

**2. M が持つ情報**

- `lastMasterOf`（と `formerSlaveOf`）は**配信されない**（`FlareCluster.lean:68-79` のコメント「NEVER serialized」）。M の map には、ex-master の Proxy 行が `partition = -1` で出るだけで、p との関係は無い。→ tier 2 の候補は **M の map のどこにも p の member として現れない**。
- 「M の複製の相手」: 複製は slave 側が master に dial して `repl_sync_wal` で引く（`src/lib/handler_wal_follower.cc`、`op_repl_sync_wal.cc`）。master 側の peer 台帳は **external follower だけ**（`external_follower_registry`、`op_repl_sync_wal.cc:202-213`）で、cluster 内の slave は匿名の接続。→ **O4.2 の「複製の相手」は今の flared に存在しない**。作っても得られるのは IP だけで node key ではなく、②の候補は slave でないので覆えない。
- M の map が古い場合: operator が M に届かない間に slave X を追加すると（`autoAssign` の Slave 割当 → Prepare → Active、`Reconciler.lean:344-355`）X は operator の map では p の Active slave だが M の map には無い。X は M から再構築するので M に接続はするが、上のとおり M は X を数えない。

**3. 単体試験（事実の固定）**（`UnitTestsMasterTermVU.lean`）

- `V-U5: failover and drain candidates are Active slaves IN the partition's map entry …`: 昇格は operator の map の p の slave から選ばれ、M の古い map は X を持たない。
- `V-U5 GAP: the masterless refill's last-resort tier crowns a node that is NOT a master/slave of p in the map`: 役が Proxy・partition -1・lastMasterOf = p の node が seat される。
- `V-U5 GAP: the same tier crowns a data-bearing slave still in Prepare`。
- `V-U5: the refill never crowns a node that holds no partition-p link`: 無関係の Proxy は候補にならない（候補の上限は「p と関係のある node」）。

### 設計への影響（変更）

M 側で member 集合を広げる案（全 node に問い合わせる）は、node が 1 つでも落ちていると常に unknown になり**再開しない**ので採らない（Q-U12 の理由が強まる）。代わりに **operator 側で昇格の候補を M が知り得る集合に限る**。

**昇格 member ゲート（operator）**:
1. heartbeat の応答に **適用済み map version** を載せる（flared は `node_map_version` を持つ。`src/lib/cluster.h:407`、stats `op_stats.cc:330`）。operator は node ごとに `acked_version[node]` を保つ。
2. operator は partition ごとに **member の変更履歴**（version, p の master と slave の key）をメモリに持つ（変更時だけ追記。小さい）。
3. p の旧 master M の行を置き換える昇格（failover・drain・補充）では、候補 X が **`Mem(p, acked_version[M])`（M が最後に ack した map の p の master ＋ slave）に入る**ときだけ候補にする。
4. **ただし**: 候補が `Mem` に入らない node（tier 2 の ex-master、M の ack の後に追加された slave）は、**`Mem(p, acked_version[M]) \ {M}` の全員が dead（pod 不在または dead key）のときだけ**許す。全員 dead なら M の resume check は「member 全員が応答」を満たせず再開しない。
5. M が一度も ack していない（operator 再起動直後・`acked_version` 不明）間は、現 map の member を使い、**settle（W = 3 s、約 1 round）の後**に判定する。
6. 候補が無い間は、failover では今の keep 規則（`unhealthyMastersKept`）が M を master のままにし、補充では masterless のまま待つ（CRITICAL を出す）。**追加の可用性の代償**は「M が operator から切れている間に追加・Active になった slave は昇格できない」で、M が最後の heartbeat の直前まで健全なら窓は約 1 tick。

O4.2 の member 集合は「**M の最新の map の p の master と slave（状態を問わない。自分を除く）**」だけに縮める。「M の複製の相手」の句は**削除**する。

残る前提（実装で確認）: heartbeat の応答の `map_version` が「その version の map を適用済み」を意味すること（`_node_map_version` の更新位置の確認が S2 で要る）。

---

## V-U6: settle を全昇格経路に入れられるか

### 結論

**変更つきで成り立つ。** 「operator が node の昇格 map を作る」経路は多いが、**operator 内の commit は 1 つの関所を通る**ので、settle はそこに 1 か所入れればよい。TCP の登録経路は p0 の最初の master だけ（旧 master が居ない）。

### 昇格経路の全列挙

Master 行を作る・復元するコードは次で全部（`role := FlareRole.Master` を grep して確認。proofs・E2E・Repro を除く）:

| # | 経路 | 生成点 | commit の経路 | 新 master が M の知らない node に成り得るか | probe の tick なしで昇格するか | settle の挿入点 |
|---|---|---|---|---|---|---|
| A | **未計画 failover**: pod 不在 / NotReady 6 tick（`FLARE_UNREADY_DEAD_CYCLES`、`Main.lean:2164`）/ unreachable 3 probe（`UnreachableNode`） | `K8sReconciler.handleFailoverWithPromotionSingleKey`（`:455`、昇格 `:492`）。FSM `AfterHandleFailover`（`:1822-1895`） | `Main.lean:3463/3487` → **`commitChecked`**（`:2960`） | 成り得る（V-U5 ①）。ゲートで防ぐ | **無い**: 後継は Ready な Active slave（`:2386-2400`）で毎 round probe される（`Main.lean:3583`）。NotReady のみの経路でも M が NotReady なだけで後継は Ready | `commitChecked` の `promoted` 算出直後（`Main.lean:2975` の後、`preCommitBarrier` `:2985` の前）。違反は既存の `refusePromotion` ＋ `promotionAbortedRef := true`（`:2980-2983` と同じ形: pass 全体を commit せず次 pass で再判定。降格だけが入って masterless になることは無い） |
| B | **graceful drain**（Terminating master。M は生きて preStop 中） | `handleDrainWithPromotionSingleKey`（`:529`、昇格 `:552`）。同じ `AfterHandleFailover` | 同じ（A と同じ commit） | 成り得る（A と同じ） | 無い | A と同じ（同じ関所）。ただし **Terminating の M にも heartbeat を送る**（後述 V-U7: 今の probe は Terminating を除外 `Main.lean:3583`。除外のままだと M は T = 12 s で止まり、drain guard の「doomed master は grace の終わりまで serve を続ける」（`K8sReconciler.lean:518-527`）に反する） |
| C | **masterless 補充**（`promoteMasterlessPartitions`）| `K8sReconciler.promoteMasterlessPartition`（`:1463`、seat `:1569`）。FSM `AfterAssignRoles`（`:1896-1910`） | `Main.lean:3478/3487` → `commitChecked` | **成り得る**（tier 2。V-U5 ②） | 候補が **Prepare / NotReady / Terminating** のとき probe 対象外（`Main.lean:3583` は Ready のみ。NotReady は `downByReach` の back-probe だけ `:3597`）→ **hb_since が無い** | A と同じ関所。**補充にも settle を要求する**（改訂 6 は対象外）。理由: master 行は先の failover（pod 不在の M）で外れているが、M の process が生きている場合（force delete・node 喪失）がある。要求の対象は「既存 copy の昇格」（下の例外を除く）。候補が非 Ready なら heartbeat の対象を広げる（V-U7）。届かなければ補充は待つ（fail closed。可用性の代償: ex-master が戻った直後に最大 W ＋ 1 round） |
| D | **RecoveryRefill**（circuit breaker の trip 中の補充） | `AfterHandleFailover` ではなく `RecoveryRefill`（`:2024-2060`、`failoverCandidates` `:2049`、補充 `:2055`） | 同じ driver loop → `commitChecked` | C と同じ | C と同じ | C と同じ（関所は共通） |
| E | **登録（TCP）**: `reconcileStep NodeAdd`→`autoAssign` | `Reconciler.lean:538-560`（p0 に resident が無いときだけ。live list は登録した node のみ） | **`commitChecked` を通らない**（`TcpServer.lean:221` が live の state を直接更新） | p0 の**最初の master** に限る（resident が居る・master がある場合は Proxy 登録のみ。試験で固定）。旧 master は存在しないので M の member の問題は無い | 無し（旧 master が居ない） | **不要**（旧 master 行が無い）。条件を固定する: 「TCP 経路は既存 copy を昇格しない」。この条件が崩れたら（resident が居る p0 に昇格を入れたら）この経路に settle が要る |
| F | **計画的 handover（ordered）**: V2 の commit | `Handover.apply`（promoting、`Handover.lean:662-684`）。`Handovers.lean:1876`・`:2060` の `commitPromote` | `Main.lean:3915-3952`（`commitWith`） → `commitChecked`（`proven` あり）。窓: precompute（同じ `commitChecked`）と `windowFastCommit`（`:2924`） | 成り得ない: successor は台帳で p の Active replica（`Main.lean:497-507`）で、prepare・arm を直接受ける | 無い（V1 の降格を M が適用・確認してから） | **`drainProven` の commit は対象外**（M は map で降格し確認済み。term の higher で止まる）。`drainProven = false`（旧 master が消えた・別 process）は通常規則: A の関所で settle。`windowFastCommit`（`:2924-2951`）は precompute で決めた判断を使うので、**precompute の関所で settle を判定し、`windowFastCommit` で in-memory の再確認だけ足す**（`hb_since` は in-memory） |
| G | **retry の V2 再 commit**（`armRetryCommit`） | `Handovers.lean:1990`、`:2432`、`:2220`（send の apply） | **`commitChecked` を通らず** `Handover.apply cur x` を直接 commit | F と同じ | F と同じ | 最初の V2 commit で判定済みの同じ内容を version だけ進めて再送する。`drainProven` は対象外。非 proven の再 commit は in-memory の再確認だけ足す（失ったら abort＝rollback map） |
| H | handover の rollback（旧 M を Master/Active に戻す） | `Handover.lean:685-692` | 同上 | M 自身 | — | 後継の昇格ではない（settle 対象外）。term は規則 12 の +1 点に入る |
| I | **duplicate-master repair** | `demoteDuplicateMasters`（`K8sReconciler.lean:598-620`）、`mergeClusterState` | commit 内 | — | — | **降格のみで昇格しない**（試験で固定: `demoteDuplicateMasters`・`handleFailoverPure` は Master を作らない） |
| J | **legacy `handleFailover`** | `Operator/Base.lean:155-190` | **呼び出し元が無い**（grep。定義のみ） | — | — | 不要。デッドコードを pin（呼び出しが生えたら settle の対象に加える） |
| K | restore-from-backup | Master 行を書くコードは無い。hook は flared の中（`E2E/Tests/RestoreIsolated.lean`）で、復元後の node は E か C の「新 partition の最初の master」として seat | E/C | — | — | 新 partition の最初の master（`PromotionEvidence.firstMasterOfNewPartition`、`Main.lean:3011`・`:3098`）は旧 master が無いので settle 不要 |
| L | migration | `Migration/*.lean` に Master 役を書く箇所は無い（grep）。cluster replication の phase を動かすだけ | — | — | — | 不要 |
| M | node move | slave の demote（`Main.lean:510-519`）。master の移動は ordered handover（F） | — | — | — | F |
| N | prepare-repair（stuck Prepare の再活性化） | `Main.lean:4361-4365` `reconcileStep NodeState Active`（slave の Prepare→Active） | — | — | — | 昇格でない（Master にならない） |
| O | `assignProxies`（`Main.lean:2047`） | 呼び出し元が無い legacy | — | — | — | 不要（デッドコード） |

### 挿入点（まとめ）

1. **`commitChecked`（`Main.lean:2960`）**: `promoted`（`ucs` で Master になり `cur` で Master でない node。`:2975-2976`）の各 k について、次のいずれかなら**昇格を拒否**（`refusePromotion` ＋ `promotionAbortedRef := true`。次 pass で再評価）:
   - 旧 master の行があるのに `now − hb_since[k] < W` または `hb_since[k]` が無い（settle）。
   - V-U5 の member ゲートに反する。
   - 例外（設計の変更）: ① 新 partition の最初の master（旧 master が無い。`firstMasterOfNewPartition`）、② `proven`（handover の `drainProven`）。
2. **`windowFastCommit`（`Main.lean:2924`）**: precompute の `commitChecked` が判定した決定を使う。in-memory の `hb_since` の再確認だけ足す。
3. **handover の retry commit（`Handovers.lean:1990`、`:2432`）**: 非 proven のときだけ `hb_since` を再確認。
4. TCP の `reconcileStep`（E）は変更なし。ただし「p0 に resident が居るとき Master を作らない」を試験で固定した。

### probe の tick なしで昇格する経路

- **無い**（昇格する側は必ず Ready な Active slave で、毎 round probe される）。**ただし** ① operator の再起動直後は `reachProbedAtRef = 0`（`Main.lean:3563`）なので最初の pass で 1 回 probe するが、`hb_since` は in-memory で失われ、**W = 3 s に届くのは 2 回目の round（約 5 s 後）**＝再起動直後の昇格は最大 1 interval 遅れる、② pod 一覧の取得失敗の round は probe を行わず状態を捨てる（`:3578-3581`）→ `hb_since` も捨てる（fail closed）、③ 補充（C）の候補が非 Ready のとき、今の probe 対象外（上記）。
- NotReady だけで昇格する経路（NotReady 6 tick → dead key → failover）でも、昇格される側（後継）は Ready で probe 済み。NotReady なのは旧 master M。M に heartbeat が届くかは settle の条件ではない（M は止まる側）。

### 単体試験（`UnitTestsMasterTermVU.lean`）

`V-U6 entry: handleFailoverWithPromotion …`、`handleDrainWithPromotion …`（M は Proxy/Active のまま生きる）、`the drain guard demotes the master only together with a promotion`、`promoteMasterlessPartition seats a master`、`autoAssign (FSM step AfterAssignRoles …)`、`the TCP registration path … creates NO Master when p0 has residents`、`the TCP registration of the FIRST node … P0 master`、`Handover.apply (promoting)`、`the rollback map makes the OLD master Master/Active again`、`handleFailoverPure`・`demoteDuplicateMasters` は Master を作らない。

---

## V-U7: probe を heartbeat に置換できるか

### 結論

**変更つきで成り立つ。** `UnreachableNode.step` の意味（連続失敗の streak・全 node 不達のガード）は、**入力が同じ（key, 到達）の組であれば**変わらない。ただし今の probe は Ready な pod だけが対象で、heartbeat は全 node に送る（O4 の「全 member が operator に接触される」）ので、**`step` に渡す集合は今のまま（Ready かつ非 Terminating）にする**。さらに probe の周期は pass に束縛されており、settle・S の前提を満たさない。

### 事実（証拠）

**今の probe RPC**
- `Server.probeNodeReachable`（`Server/TcpClient.lean:90-134`）: TCP 接続 → `version\r\n` を送る → `VERSION ` で始まる 1 行を受ける。**connect・send・recv・shutdown が 1 つの単調時計の deadline を共有**。打切りは `UnreachableNode.monitorReadTimeoutMs = 1000` ms（`UnreachableNode.lean:44-45`、呼び出し `Main.lean:3586`）。flared 側の `version` は状態を持たない（`src/lib/op_version.h:57`）。
- 閾値 3・間隔 5 s は flarei の既定（`UnreachableNode.lean:39-43`）。

**毎 tick・全 node か**
- **いいえ**。`runReachabilityStep`（`Main.lean:3556`、呼び出し `:3973`）は、前回の probe から **5 s 以上**経った pass でだけ動く（`:3558-3563`）。pass の周期は `interval`（既定 5 s。`Main.lean:5610`）＋ **pass の所要**（handover 中は 200 ms 間隔で pass が回るが probe は 5 s の門で抑える）。pass には handover・node move・stats の exec が含まれ、`reconcile slow`（> 1 s）の記録がある（`Main.lean:5598`）。
- 対象は **Ready かつ非 Terminating かつ IP がある pod**（`:3583`）。NotReady（Prepare を含む）・Terminating は対象外。`downByReach` の NotReady だけ「戻った」確認の back-probe（`:3597-3601`。streak・verdict には使わない）。
- 並列: node ごとに `IO.asTask (prio := .dedicated)`（専用 thread）を全部起動してから順に wait（`:3585-3605`）。1 round の所要は最大 約 1 s（N に依らない。thread 数は N）。task のエラーは「到達」として数える（`:3608`）。pod 一覧が取れない round は probe を行わず、`unreachableDownRef`・`reachOkRef` を空にする（`:3578-3581`）。

**streak とガード（`step`）**
- `step`（`UnreachableNode.lean:58-67`）は `(key, 到達)` の組だけを見る。ガード = 「probe した全員が不達」。streak は `unreadyStreaks`、pod UID の同一性は `keepStreaksForSamePod`（`:73-81`）。`deferMasterDown`（`:92-105`）は slave の streak ≥ 1 で master の down を保留。
- 呼び出し元: 判定 `Main.lean:3614-3630`、`reachGuardRef`（`:3625`、`:4063`、`:4846`、metric `:4901`）。

**flared が既に出しているもの（`operator_seen_at` に使えるか）**
- `stats` の `node_map_version`（適用済み version。`src/lib/op_stats.cc:330`、`cluster.h:407`）。**これは map が変わったときだけ変わる**。operator は map を変更時と「全 node が Active になるまで」だけ配信する（`Main.lean:2608-2620`）ので、静止状態では何の信号も無い。
- `version` は状態を持たない。operator が flared に接触した時刻を持つ場所は**無い**。→ `operator_seen_at` には**新しい op（`repl_operator_heartbeat`）が必要**（設計どおり）。`node_map_version` は heartbeat の応答（V-U5 の `acked_version`）には使える。

### 設計への影響（変更）

1. **heartbeat の対象と `step` の対象を分ける**: heartbeat は **IP のある全 pod**（Ready・NotReady・Terminating）に送る。`step` に渡すのは今と同じ **Ready かつ非 Terminating** の結果だけ。理由（試験で固定）: 広げた集合を `step` に渡すと、Ready の全員が不達でも応答した NotReady が 1 つあればガードが外れる（`V-U7: widening the probed list …`）。逆に不達の NotReady が混ざるとガードが誤って立つ。
2. **heartbeat を pass から切り離す**: 今の周期は `5 s ＋ pass の所要` で上限が無い。§I-2.7 の `gap < S − 1 = 7 s` は「pass の所要 < 約 1 s（S−1−interval−RPC = 1 s）」を暗に要求する。pass が 2 s 以上続くと `hb_since` が戻り続け、**昇格が永久に settle を満たさない**（可用性の事故）。また T = 12 s の lease の更新も同じ周期に載るので、pass が長いと健全な master が止まる。→ heartbeat は **専用の周期処理（5 s 固定の timer。pod 一覧を自分で取得する）**とし、`step` はその round ごとに 1 回呼ぶ（意味は「連続 3 round の失敗」のまま。pass には最新の verdict を ref で渡す）。pod 一覧は今も round ごとに取っている（`:3574`）ので K8s API の呼び出し回数は変わらない。
3. **heartbeat の成功の定義**: 応答が有効な `HB ...` 行、または旧 flared の `op_error`（未知 op）なら「到達」（`version` が `VERSION ` を要求するのと同じ「flared が答えた」）。時間は 1 s の deadline のまま。
4. **Terminating の M にも送る**: 今の probe は除外（`:3583`）だが、除外のままだと lease が切れて drain guard が残した master が grace 内に止まる。
5. `deferMasterDown` と `unhealthyMastersKept` は変更なし（streak の意味が同じ）。

### RPC 予算（静的）

| 項目 | 今（probe） | 改訂 6（heartbeat） |
|---|---|---|
| 対象 | Ready ∧ ¬Terminating（N_ready） | 全 pod（N_all。NotReady・Terminating を含む） |
| 周期 | pass ごと（≥ 5 s ＋ pass 所要） | 専用 timer 5 s 固定 |
| 1 node あたり | 1 接続・1 往復（`version`） | 1 接続・1 往復（`repl_operator_heartbeat`）。要求は約 40 B ＋ Master なら partition ごとに約 25 B、応答は約 60 B ＋ partition ごとに約 20 B |
| 打切り | 1000 ms（connect〜shutdown 全体） | 同じ |
| 並列 | node ごとに専用 thread（N 個） | 同じ。wall ≤ 約 1 s |
| 10×（N = 100） | 20 接続/s（operator）、flared 1 台あたり 0.2 接続/s | 同じ（NotReady 分だけ増える） |
| N = 1000 | 200 接続/s、5 s ごとに専用 thread 1000 個の生成と破棄 | 同じ。**固定サイズの worker pool に替えると wall = N / pool × 1 s となり 5 s を超える**ので不可。専用 thread のまま（または非同期 socket）にする |
| M → member の resume poll | — | lease 失効中の M だけ: member 数（replicas − 1）× 1 RPC/s。打切り 1 s・並列 |

operator 側の追加 CPU は N に比例（thread 生成が支配的）。flared 側の追加は 5 s に 1 接続で無視できる。

### 単体試験

`V-U7: UnreachableNode.step takes only (key, reachable) pairs …`、`widening the probed list with a NotReady node that ANSWERS un-trips the guard …`、`… a failing non-Ready node can trip a guard …`、`the heartbeat gap does not change the streak: step counts ROUNDS`。既存の `unreachable …` の試験（`UnitTestsFailover.lean:113-152`）は変更していない。設計の数値: `design numbers: T = 12 and interval + RPC < S < T < threshold × interval`、`V ≥ P + RPC and W ≥ V + 1` と、gap の余裕 1 s。

---

## 実装前に残る確認（S2 で）

- heartbeat の応答の `map_version` が「適用済み」を意味する位置（`_set_node_map_version` の呼び出し位置、`cluster.h:663`）。
- `operator_seen_at` の更新が応答より前であること（新 op の実装で決める。E2E で確認）。
- 専用 timer の中の `step` と pass の `reachVerdict` 参照（ref の更新順序・`reachPodIdRef` との整合）。
- member ゲートの `Mem` の履歴の置き場所（in-memory。operator 再起動で失う → settle の後に再構築）。

---

## 改訂 8 の追記（reviewer の changes requested。P1 / P2）

- **P1（heartbeat の成功の定義）**: 上の V-U7 は「成功は有効な `HB` または旧 flared の `op_error`」としていたが、`op_error`（未知 op・引数不正）は node が `operator_seen_at` を更新する**前**に返りうる。よって「operator が到達した」と「node が fresh になった」は一致しない。改訂 8 は `reached`（生存。streak 用。今と同じ）と `freshEvidence`（`hb_since`・settle・resume の根拠。**node が更新した後に返し、更新後の age を載せた有効な `HB` だけ**）を分け、能力ゲート（`STAT lease_cap ≥ 1` が「検査→更新→応答」と `repl_lease_query` の宣言）、旧版の扱い（旧版が member の partition の M は再開しない／旧版の後継の昇格に settle を要求しない）、展開順を設計書 §I-3 O3.1・§I-2.7 に書いた。上の V-U7 の「probe は heartbeat に置換できる」は、**能力ありの node は HB、旧版は `version` の probe**に読み替える。
- **P2（member 集合）**: V-U5 の結論（O4.2 の member は M の map の p の master と slave のみ）に、設計書の §I-4.2.1 の部分分断 3・§I-3 O4.2-4（単独 master）が合っていなかったので統一した。
- 試験: `UnitTestsMasterTermHB.lean`（動作に未接続のモデル。operator 側の分類・検証・settle・resume の判定を固定する）。flared 側（HB handler の順序）は S2 の cutter test（設計書 §I-7.2 (6)）。
