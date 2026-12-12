# 計画的な切替の旧 master を作り直さず、新しい履歴の続きとして使う設計（P6、設計のみ・改訂 12）

Issue `flare-old-master-discard`（P6）。基準: ブランチ `fix/handover-window-s4-2` HEAD 6fa30a4a（窓プロトコル）。
このブランチの変更は本書だけで、コードは変えない。

**改訂 12（段 0 のコード検証 `docs/old-master-continuation-stage0.md`（基準 399f63a8）が示した、段 1 の前に直すべき事実の反映）**: 改訂 11 の不変条件（fail closed、R-NR、R-FROZEN、INV-LG、時計に頼らない）は**変えない**。変えるのは、設計が前提にしていた「今のコードの事実」が違っていた箇所だけ。

| 段 0 の発見 | 本書での扱い |
|---|---|
| V12（大）: `history_commit` は incarnation も copy_id も変えず、`master_id'` は通常 `left_master_id` と等しく、記録 v1 は 14 語で `partition`・`copy_id`・`gen`・時刻を持たない。改訂 11 の許可表（`incarnation' >`、`master_id' ≠ left`）は全ての窓を拒否する | **§3.1.2 の許可表を実際の commit に合わせて書き直し**: `incarnation' == succ_incarnation`、`master_id' == succ_master_id == left_master_id`（等しくない = commit が `cursor > seq` の分岐で再生成した = `h2_field_mismatch:master_id` で継続しない）、`copy_id'` は uuid・世代とも `succ_copy_id` と同じ（+0）。**R-D が全項目を束縛し続けることを再検査**（§3.1.2 末尾の「R-D の再検査」）。§3.4 の記録 v2 に `partition` を追加。§5 D7・D8 と §13.2 の E2E を更新 |
| V7（大）: `wal_pin_max_ms` は 120 秒の定数で設定の経路が無く、`wal_pin::decide` は 2 倍より先の deadline を信じない。§7.2・§12 の 30 分〜数時間の pin と両立しない | **§7.2 を書き直し**: replica の pin（`v1` marker、120 秒、2 倍の信頼上限）は**1 バイトも変えない**。旧 master の owner だけが、**owner ごとの lease（`left_pin_lease_ms`）と、marker に作成時刻から絶対値で記録する hard cap（`left_pin_hard_cap_ms`）**を持つ。renewal は owner の確認（H4）と grant に束縛された更新だけで、cap を超えない。どちらも §13.3 のレビュー済み定数（実行時の knob なし）。`decide()` の扱いは §7.2 の表。申告された cursor では pin を縮めない（V14） |
| V10/V17（中）: 書き込みの関所は `pre_proxy_write` では足りない（9 経路が通らない）。map の関所は tag なしの map と V1'（state だけの map。`_shift_node_role` を通らない）に効かない | **§4.2 の 4 か所を書き直し**: 書き込みの関所は **storage 層の 1 つのフラグ + drain**（flush_all・dump・orphan_purge・reaper・lazy expiry・apply・swap を含む W1〜W11）。map の関所は **`_reconstruct_node` の入口と `op_node_sync`**（tag の有無に依らない）。**INV-LG④（local read の拒否）は必須**（lazy expiry の読みが Delete を書く） |
| V13（中）: snapshot swap・staged switch は source の予約キーを消さない | **§4.2.1a**: 新しい予約キー（`copy_state`・`left_pending`・`left_rejoin`・…）を swap の restore batch と switch の batch で明示的に消す・書き直す。copy_id を変える全経路は `copy_state` の copy_id も同じ batch で書き直す。予約キー全件の棚卸しを cutter で縛る |
| V6（小）: `_emergency_reopen_empty` が identity を作らない（G1）。WAL apply と merging dump は copy_id を変えない | **§3.3**: G1 は段 1 で閉じる。非回転の例外 2 系統とその守りを明記 |
| V8/V9/V11/V18（実測が要る） | §13.1 段 0 に、stage-0 文書の「実測が必要なもの（計画）」を**参照**で置いた。結果は §13.3 の定数（新しい pin の 2 定数を含む）の根拠で、有効化の承認の前提 |

Q-B/K/M/N/O/P の状態は**変更なし**（ユーザー確認待ち）。設計の承認・実装の着手・有効化は別々の承認。

**以下の改訂 11 以前の表は履歴。現行の規則は本文が正。**

**改訂 11（reviewer の改訂 10 レビューへの対応: P1。方針の転換: unfence を取り下げ、fail closed）**: 改訂 10 は changes requested。ハイパーバイザーの一時停止で flared の全ての時計が止まると A-CLK が崩れ、`W` の実時間の経過を保証できず、遅延した release の commit が後継の公開後に旧 master を unfence しうる。クラウド VM・Kubernetes node は一時停止・live migration されうるので A-CLK は保証できず、flared の中から検出も測定もできない。**環境の保証を示す案ではなく、fail closed を選んだ**（Q-P の代替）。

| 改訂 10 への指摘 | 本書での扱い |
|---|---|
| P1. A-CLK の環境保証と実測を示すか、保証できない所の rollback / unfence を fail closed にする | **cross-failover の unfence を P6 から削除**。R-U1〜R-U5、nonce・`D`・`W`・`f`・`m`、`g'` の義務づけと `superseded`、3 時計の検査、それらの E2E・定数・V17 の時計の項を**全部削除**。**R-NR（§4.2.1b.2）に置換**: 継続の印のある窓で旧 master が fence を報告した後（operator 側は fence 点 = V1 intent の台帳記録以降と保守的に同視）、**P6 は release で Master の権限を戻さない**。flared は `fence_started` または marker `fenced` の間、Master の role・`promote`・自分を master にする map（V1' 型を含む）・release 型の命令を、**時計・世代・nonce・到着順に依存せず**拒否する。abort の後は旧 master を fenced（HOLD-A）のままにし、partition の master は通常の handover（fresh window）か failover が決め、旧コピーは fenced install か人の承認の rebuild だけで戻る |
| 可用性の費用を示す（fence 後の abort が旧 master に戻らない。窓の各経路で定量。今の abort-before-seal の V1' の扱い） | §4.2.1b.2 の **R-NR6**: 窓の各 rollback 経路の表（今 / P6）。**印の無い窓（legacy・有効化の前の全ての窓・`no-eligibility`）の今の rollback（V1'、successor の discard の確認の後に生きている旧 master へ）は変更しない**。**P6 の印のある窓は fence 点の後に V1' の経路を使わない**。書き込み不可の時間・旧コピーの rebuild（47 GB で 13〜30 分、300 GB で 1.4〜3.2 時間）・頻度を、既知の数値と未測定（V18）に分けて記述。fence 点より前の abort は今のまま（`left_pending_cancel` が記録だけを戻す） |
| E2E: fence → abort → release は受理されない。master は successor / fresh window から。旧コピーは Slave か HOLD | §13.2: `…-abort-after-fence-no-release`・`…-abort-after-fence-fresh-window`・`…-abort-after-fence-failover`（全時計の停止・跳びを注入）・`…-fenced-master-refused-restart`・`…-pre-fence-cancel`・`…-unmarked-rollback-unchanged`・`…-failover-fenced-no-wait`。R-U 系の `…-unfence-*` は削除 |
| Q-B/K/M/N/O と Q-P | Q-B/K/M/N/O は変更なし（**ユーザー確認待ち**）。**Q-P はこの選択で解消（ユーザー確認待ち）**（§14）。設計の承認・実装の着手・有効化は別々の承認 |

**以下の改訂 10・9 の表は履歴。R-U1〜R-U5・nonce・`D`・`W`・A-CLK は改訂 11 で取り下げた。現行の規則は §4.2.1b.2 の R-NR。**

**改訂 10（reviewer の改訂 9 レビューへの対応: P1）**: 改訂 9 は changes requested。R-U5 は `g'` の install が旧 master に届かないとき、`D + release_margin` を待つか「Pod の消滅を API で確認」すれば昇格してよいとしていた。**Pod が API から消えたこと（force delete、node / API の分断）は旧 process の終了の証明ではない**。旧 process が生きて nonce が未失効の間は、送信済みの release commit が遅れて届き、map の公開後でも flared の R-U1〜R-U4 を通りうる（operator の `superseded` の CAS は送信済みの commit を取り消さない）。次を直した。

| 改訂 9 への指摘 | 本書での扱い |
|---|---|
| P1. Pod の消滅を安全な短縮条件にしない。install の失敗後は nonce の発行から `D` + 余白を待つか、プロセス停止を証明する別の根拠を要求する。flared の時計が遅い場合の仮定を論証する。`D = 5 s` での費用 | **§4.2.1b.2 R-U5-3 を書き換え**。(1) **Pod の消滅・UID の変化・Terminating は短縮条件にしない（削除）**。(2) **待ちは「operator 自身が `g'` の CAS を完了した時点から `W = f·D + m`」を operator の単調時計で数える**（`f = 2`、`m = 1 s`、`D = 5 s` で **W = 11 s**）。起点を B の CAS 完了にする根拠: commit が送られうるのは台帳の `releasing` CAS の後で、その CAS は nonce の発行より後・B の `g'` CAS より前（CAS の全順序）。よって発行済みの全 nonce は B の起点より前に発行されている。(3) **flared の時計が遅い場合**: nonce の期限は flared の単調時計の `D`。flared の時計が実時間に対し最大 `f` 倍遅いとしても、実時間 `f·D` で必ず期限切れ。`f = 2` は CLOCK_MONOTONIC の NTP スルー上限（500 ppm）より 3 桁大きい保守値で、**仮定 A-CLK として明記**（§4.2.1b.2、V17-4 で測る）。flared は CLOCK_MONOTONIC・CLOCK_BOOTTIME・CLOCK_REALTIME の 3 つを発行時に記録し、**どれか 1 つでも `D` を超えて進んでいれば拒否**する（片側の跳びは拒否にしか働かない）。(4) **プロセス停止を証明する別の根拠はここには無い**（STONITH・node の隔離・ボリュームの detach を operator は持たない。kubelet が報告する container の terminated 状態は Pod の削除とは別物で証明になりうるが、分断の最中は得られない。P6 では採用せず、WAIT で足りる）。(5) **待ちが要るのは `releasing` の entry だけ**（commit が既に送られうる唯一の状態）。`fenced` / `rollingBack` なら B の CAS が以後の `releasing` CAS を拒否するので、commit は送られず**待ち 0**。費用は §4.2.1b.2 R-U5-6 |
| E2E: Pod が消えても旧 process が生存 → 遅延した release → 昇格の前後で拒否 | §13.2 に `…-unfence-after-podgone-*`（force delete・node 分断・SIGSTOP・時計の遅れ）を追加し、`…-unfence-after-failover-live` / `-race` を W に更新。Pod 消滅で待ちが**短くならない**こと自体を検査する |

**以下の改訂 9 の表は履歴。現行の規則は §4.2.1b.2 の R-NR（改訂 11）が正で、R-U5 と改訂 9 の表の中の「pod の消滅を API で確認」は取り下げた。**

**改訂 9（reviewer の改訂 8 レビューへの対応: P1）**: 改訂 8 は changes requested。R-U の `fenced_by_this_process` は**再起動**しか排除せず、旧 flared が生存したまま fence の後に未計画 failover で別の master が昇格し、その後に古い rollback release が届く競合を排除しない。`hid` / `copy_id` / E の一致は古い handover 試行への束縛で、**今の権限（lease / leader の世代）を証明しない**。次を直した（**P6 の中で解決**。P7 へは送らない。P7 の `master_term` にも依存しない）。

| 改訂 8 への指摘 | 本書での扱い |
|---|---|
| P1. release を現在の権限・lease 世代に原子的に束縛する。今の failover が世代を上げるか確認し、上げないなら上げさせる（または release が世代を運び、flared が検証する）。failover 後に旧 process が生存している場合に release を拒否する条件を定義 | **§4.2.1b.2 を R-U1〜R-U5 に置き換え**。(1) **コード確認**: 窓の世代 `g` は flared が `fence_install` で永続化し（`history_fence_install`）、`g < stored` は `stale_leader`。世代を採番・install するのは operator の **窓の開始**（`windowEnsureGen`、`Handovers.lean:849`）と **窓の takeover**（`windowTakeover`、同 1081-1087: 旧 master を含む全参加者へ install）の 2 か所だけ。**窓と無関係の未計画 failover（通常の reconcile の昇格）は世代を上げず、旧 master の node にも install しない**（grep で `windowEnsureGen` / `windowInstall` の呼び出しは上の 2 経路のみ）。したがって今のままでは「世代が一致するから release が通る」競合が残る。(2) **R-U1**: release は `g` を運び、flared が排他ロックの中で `g == stored_gen` を検査（`<` は `stale_leader`、`>` は `not_installed`、どちらも拒否）。(3) **R-U3**: flared 自身が fence の後に見た map（V1' 以外で、この partition の master を自分以外にするもの）で `authority_superseded`（メモリ、sticky）を立て、release を拒否。(4) **R-U4**: release を **2 段（begin → nonce → commit）**にし、flared が自分の単調時計で期限 `D` を数え、commit は **nonce・期限・世代・superseded なし**を排他ロックの中で原子的に検査。operator は begin と commit の間に台帳の世代を CAS で確認する。(5) **R-U5（operator への必須要件、新しい依存）**: 旧 master が fenced の partition を、窓の外の経路で別の master に昇格させる前に、failover は**新しい世代 `g'` を採番し、旧 master の node へ install する**。install できないなら `D` + 余白だけ待つか、pod の消滅を API で確認する。台帳に `leftCopy.superseded` を記録 |
| E2E: fence → 未計画 failover で別 master → 旧 process 生存 → rollback release → 拒否。旧 master は書き込み不可のまま、新 epoch の Slave として再合流 | §13.2 に `…-unfence-after-failover-*`（5 本）を追加。再合流は継続ではなく**今の経路（staged rebuild、人の承認つきの `left_*` の作り直し）**であることを明記 |
| P7 の term | **使わない**。P6 の世代は既存の窓の世代 `g` と、flared のメモリ上の `authority_superseded`、flared が数える `D` の 3 つで閉じる（P7 の `master_term` は別 Issue で、入れば R-U5 の operator 側の義務を置き換えられるが、P6 はそれを前提にしない） |
| Q-B/K/M/N/O/P と承認 | 変更なし。**ユーザー確認待ち**（Q-P は R-U の拡張に合わせて文面を更新、§14）。設計の承認・実装の着手・有効化は別々の承認 |

**改訂 8（reviewer の改訂 7 レビューへの対応: P1）**: 改訂 7 は changes requested。`kind=serving` は「最後に serving と記録された」履歴で、**現在の master 権限の証明ではない**。
通常の crash と「未計画 failover で別コピーが昇格した後の旧コピーの再起動」はどちらも `serving` を残し、`left_guard=ok` になる。次を直した。

| 改訂 7 への指摘 | 本書での扱い |
|---|---|
| P1. `serving` は権限の証明でない。API 不通・古い map で旧コピーが Master を受けても serve / write / promotion の拒否が保証されない。権限の鮮度ゲートか別の durable な fencing 根拠を定義すること。今の flared が再起動後に master として serve する前に何を検証するかをコードで確認すること | **§4.2.1b（新）**。(1) **`serving` はローカル DB の健全性（整合した状態記録）だけを意味し、権限を一切与えない**と明記し、§4.2.1a の表の「ふつうの master の再起動」を「ローカルに健全な master 記録」に改めた。(2) **今の flared の挙動をコードで確認**（§4.2.1b.1）: 再起動した flared は index（flarei / operator）への登録に成功し、その応答の map を受けるまで listen せず（K8s 版）、map が Master を割り当てれば `promotion_forbidden`（ローカルのコピーの健全性）と partition binding の検査だけを通って**新しい source epoch を発行して**書き込み可能になる。**他のコピー・epoch・map の鮮度との照合は flared には無い**。権限は index 側（flarei: down した master の role を proxy にする、preserve した master が戻っても別の master があれば proxy にする、operator: `lastMasterHistory` の分類）にだけ有る。つまり古い map / 誤った Master 割り当てを index が出せば、今の旧 master は書き込み可能になる。(3) **選択: 別 Issue（P7 案）に分離**（§4.2.1b.3）。未計画 failover 一般の権限鮮度ゲートは P6 と独立に今も存在する問題で、flarei / operator / map 形式にまたがるため。**P6 は今より弱くならず（P6 の追加はすべて拒否の方向）、P6 自身が権限を与える唯一の経路（rollback V1' の unfence）だけ再起動を跨がせない**（§4.2.1b.2）。P7 の設計スケッチは §4.2.1b.4 |
| E2E: 旧 master kill → 未計画 failover → 旧コピー再起動（API 不通・古い map・誤った Master 割り当て）で書き込み不可、正しい新 epoch の Slave としてのみ再参加 | §13.2 に追加。**今の挙動を固定する特性化試験**（API 不通 = listen も書き込みもしない、正しい map = Slave として再合流、継続が選ばれない）は P6 の段 1 で、**古い map・誤った Master 割り当てで「書き込み不可」を保証する試験は P7 の受け入れ試験**（P6 は今の挙動のまま、今の限界を隠さない）。P6 の unfence は再起動後に拒否する試験を追加 |
| Q-B/K/M/N と承認 | 変更なし。**ユーザー確認待ち**。設計の承認・実装の着手・有効化は別々の承認（§14）。P7 を起票するかもユーザー確認（§14 Q-O） |

**改訂 7（reviewer の改訂 6 レビューへの対応: P1 / P2）**: 改訂 6 は changes requested。次を直した。

| 改訂 6 への指摘 | 本書での扱い |
|---|---|
| P1. P-OR は健全でない（G1/G2 を失い降格記録の無い旧 master は、persisted Master + 一致する epoch + 後の切替記録なし、という点で ordinary と区別できない）。(a) 独立した権威のある現在の証明が無ければ unknown、(b) 区別不能な旧 master を作れない永続記録、のどちらか。API 不通・古い map・同名再作成でも fail closed | **(b) を採用、P-OR は廃止**（§4.2.1a）。全コピーが肯定の状態記録 `__flare_repl_copy_state`（kind = replica / serving / left_*、digest、seq_before・n_ops の seq 束縛、copy_id）を DB の予約キーに持ち、**role / fence の遷移と同じ synced WriteBatch**で更新（P0 は `serving → left_pending`）。分類は不在でなく肯定の記録から: `serving`+整合 = ふつうの master 再起動、`left_*` = 従来、**非空 DB で記録が無い（DB は読める）= `left_guard_unknown`**。ふつうの master の crash は遷移が無く記録が書き換わらないので P-OR を要しない。破損は paranoid_checks / verify_checksums で `broken`。残る限界（DB 全体の巻き戻し・failover は現行と同じ）を明記。**(a) は採れない**: node map は署名なし、flared は K8s API に接続せず、peer protocol に認証が無いため。外部入力（map・operator・後継・API）は権限を減らす向きにだけ効き分類に使わない。移行は writer 版 → V15（全コピーに記録）→ reader 版・有効化の 2 段 |
| P2. R-FROZEN が data_dir 全ファイルのバイト不変を主張するが、RocksDB の自動 compaction は SST を書き換える。論理不変とバイト不変を分け、どちらか 1 つを選ぶ | **論理不変を選択**（§4.2.0）。バイト不変は `DB::Open` 自体が MANIFEST / OPTIONS / WAL を作るので disable_auto_compactions でも成立せず、不変条件にしない。LS = `latest_sequence_number`、全 CF の全キー・全値、`COPY_ID` と marker のバイト列、状態記録。flared 起点の書き込み・flush・CompactRange・SetOptions は止め、RocksDB 内部の自動保守は許す（戻す手順は不要）。E2E `…-left-guard-frozen-db` を LS 比較に合わせ、他の「1 byte も変わらない」記述も論理状態に直した |
| Q-B/K/M/N と承認 | 変更なし。**ユーザー確認待ち**。設計の承認・実装の着手・有効化は別々の承認（§14） |

**改訂 6（reviewer の改訂 5 レビューへの対応: P1 の 2 点）**: 改訂 5 は changes requested。次を直した。

| 改訂 5 への指摘 | 本書での扱い |
|---|---|
| P1-1. §4.2.1（unknown で内部書き込み保留・install は HOLD-A = 旧コピー無変更）と §4.2.3 O5（broken / unknown でも replication を許す）が矛盾。受信 WAL の apply は DB を変える。受信だけか stream / apply までか、slave / proxy role・map の適用の永続変化も整理すること | **§4.2.0（新）R-FROZEN の 1 規則に統一**: `undecided` / `broken` / `unknown` / `fenced` / `hold:*` の間、旧コピーの永続状態（`data_dir` の全ファイル）は変えない。変えてよいのは完了する install の H5 の 1 batch と、人が承認した rebuild（**別の data_dir・別の copy_id**、旧ファイルに触れない）だけ。pull・stream・apply・snapshot は不可。**staging への「受信だけ」も v1 では不可**（理由を明記）。role / map はメモリ上の view にだけ反映し永続化しない、local read も拒否。O5 を書き直し（broken / unknown では replication を許さない）。V13 で role / map の永続状態を全部列挙。E2E `…-left-guard-frozen-db`（ハッシュ比較） |
| P1-2. G3 の「認証済み応答」の認証方式が未定義。認証のない偽の `none` が、G1/G2 を失った旧 master を解放しうる | **コードを確認した結果、使える認証は今の peer protocol に無い**（§4.2.1 に根拠のファイルを列挙: `external_follower.h`「NOT authentication」、`wal_standby.h`「no authentication」、`repl_continuation` は平文で署名なし、SASL opcode はコメントアウト、node map に署名なし）。**第 2 案を採用**: G3 を判定の根拠にしない。G1・G2 の両方が失われた master 形跡のコピーは、後継が何と答えても `left_guard_unknown`（fail closed、解除は人の承認 / rebuild のみ）。G3 は診断 probe（起動後・非同期）で、alert の文面にだけ使う。3 値の `none` / `named` / `unknown` は廃止。解除から「`none` の応答」を削除。E2E `…-left-guard-g3-forged`（偽の none / named / 再送）ほか。**ふつうの master の再起動を止めないための ordinary-restart 述語 P-OR と、その限界**（G1・G2 喪失かつ P-OR が真のコピーは区別できない、control plane の領域）を明記。V13 で P-OR が計算できなければ出荷しない |
| Q-B/K/M/N と承認 | 変更なし。**ユーザー確認待ち**。設計の承認・実装の着手・有効化は別々の承認（§14） |

**改訂 5（reviewer の改訂 4 レビューへの対応: P1 の追加 1 点 + open の順序 + E2E。G3 の 3 値の部分は改訂 6 で廃止）**: 改訂 4 は主要な P1 が解消とされ、承認は保留。次を直した。

| 改訂 4 への指摘 | 本書での扱い |
|---|---|
| P1. 後継の記録（G3）を起動時に probe するとき、後継が停止・接続不能・応答不正だと「記録なし」と「証拠を読めない」が区別されない | §4.2: G3 を 3 値（`none` / `named` / `unknown`）にし、**`unknown` は G4 と同じ fail closed**（`left_guard_unknown`）。「記録なし」と言えるのは、認証済みで完全な応答があったときだけ。`unknown` の間は role の Master 適用・map・promotion・client 書き込みを flared が拒否し、解除は「証拠の回復」か「人の承認」だけ（§4.2.2）。**ローカルの永続証拠の案も検討した結果、G1・G2（どちらも P0 で fence の前に durable）が既にそれで、クラッシュ・再起動に対しては完全**。残るのは両方が失われた場合（ディスク・人手の破壊）だけで、そこに限り G3 が必要なので、G3 を併用する理由を §4.2.1 に書いた |
| open の順序: left_guard が確定する前に内部 DB 書き込みも serve も始めない | §4.2.3（新）: 順序 O0〜O5。確定前は `undecided`（すべての関所が拒否）。listen・role/map の適用・レプリケーション・flared の内部書き込みはすべて確定の後 |
| E2E | §13.2: `…-left-guard-g3-unobservable`、`…-left-guard-g3-malformed`、`…-left-guard-open-order`、`…-left-guard-unknown-clear` を追加 |
| Q-B/K/M/N と承認 | 保守的な既定のまま、**ユーザー確認待ち**。**設計の承認・実装の着手・有効化は別々の承認**で、設計の承認は実装の着手も有効化も意味しない（§14 の冒頭に明記） |

**改訂 4（reviewer の改訂 3 レビューへの対応: P1 の 2 点 + 未決 4 点の保守的な既定）**: 改訂 3 は大きく改善とされ、承認は保留。次を直した。

| 改訂 3 への指摘 | 本書での扱い |
|---|---|
| P1-1. marker が無い・読めないコピーの promotion の防止が V10 の調査に依存している | §4.2 を全面的に書き換え。**flared 自身の不変条件 `left_guard`**: 証拠（DB の予約キー `__flare_repl_left_pending`・marker・後継の記録）のどれかがあるコピーは、marker が無い・読めないとき**書き込みも promotion（master の役割の受け入れ）も flared が拒否**する。検査の場所は 4 か所（open、role の適用、map の適用、書き込みの関所）、応答、解除の条件（完了した install か、人が承認した discard / rebuild だけ）を明記。operator の分類は追加の層で、根拠にしない。V10 は検査の網羅の確認に格下げ |
| P1-2. digest の比較の境界（H2 が再掲する項目、後継 binding の許可される変化） | §3.1.2（新）: **1 つの規則**（束縛項目の写しは d01 の生の値と項目ごとに比較、commit 時の項目は d2 に入れる、d2 は記録の全項目を覆う）と項目の一覧。H0〜H2 の間に許される後継 binding の変化の列挙表（それ以外は拒否）。§3.1.1 の digest の表を更新 |
| E2E | §13.2 に追加: marker 欠落・破損 → 書き込みと promotion を flared が拒否（`…-left-guard-*`）、d01 と違う H2 の重複項目 → 拒否（`…-h2-dup-field-*`、`…-succ-binding-*`） |
| 未決 Q-B / Q-K / Q-M / Q-N | 保守的な既定を本書の既定として書いた（**ユーザー確認待ち**）: Q-B は §8.2・§14、Q-K は §13.3・§14、Q-M は §6.2・§14、Q-N は §6.2・§8.1・§14 |

**改訂 3（reviewer の改訂 2 レビューへの対応、5 点）**: 改訂 2 は方向性は妥当だが実装承認不可とされた。次の 5 点を直した。

| 改訂 2 への指摘 | 本書での扱い |
|---|---|
| 1. LEFT_FENCE が fence の成立・応答より後 | §4.1: marker を **fence 応答の前に durable**。marker 無しの再起動は継続も書き込みも fail closed（§4.2） |
| 2. H4〜install の間の再切替 | §6.2: 後継側の確認 latch で**計画的な再切替を線形化**。計画外の failover は防げないので、install 後の状態と HOLD の意味を精密に定義（§8.1）。「HOLD は旧コピー無変更」を二種に分けた |
| 3. digest の正準化 | §3.1.1: ドメイン分離・長さ前置の正準符号化、H0〜H2 の全項目、各者が**生の項目から再計算**して比較する対象の表 |
| 4. Q-A は厳密な latest_seq == L のみ | §4: `L_final` の例外を**削除**。必要になりうる場合の条件は非既定の付録 §4.A に分離 |
| 5. operator/API 不通 → grant 無しで HOLD、pin owner 拡張は必須依存、段 0 実測まで無効 | §3.5・§8.2（不通は sticky HOLD、自動の再合流・discard なし）、§7.0（必須依存）、§13.3（フラグなしで off に保つ形） |

E2E 一覧（§13.2）に、上の順序・競合の試験を追加した。

**改訂 2（reviewer の必須条件の反映）**: 改訂 1（1b5aaf0b）は「L = S（後継の seal と旧 master の最終位置の一致）と
旧 master の WAL 接尾の走査」を根拠にしていた。reviewer の設計レビューで、これだけでは足りないとされた
（同じ sequence の別コピー、別の窓・別の履歴の記録の流用、再起動後の判定、WAL の purge 競合を塞げない）。
改訂 2 は次を足し、旧版の該当箇所を置き換えた。**reviewer が承認したのは設計を続けることで、実装ではない。**

| reviewer の必須条件 | 本書での扱い |
|---|---|
| 証拠鎖（hid / epoch / binding） | §3 |
| 回転する durable copy_id | §3.3 |
| 起動後 latest_seq == L と fenced install | §4（==L の扱い）、§6（fenced install） |
| L+1 以降の WAL pin（owner と期限） | §7 |
| boot_id は鮮度のみ | §3.1、§5 |
| 不一致・lease/epoch 変化・gap/purge・再切替は HOLD + alert | §5（決定表）、§8 |
| E2E 一覧 | §13.2 |
| 300 GB・10 倍負荷の評価 | §12 |

前提として読んだ文書とコード:

- `docs/design-handover-window-100ms.md`（改訂 1・2）、`docs/handover-window-flared.md`、`docs/handover-window-operator.md`
- `docs/design-handover-history-continuation.md`（replica の継続: prepare / arm / commit）
- `docs/design-wal-standby-chain.md`（外部 follower の継続: 継続の記録と probe `repl_continuation`）
- コード: `src/lib/op_repl_sync_wal.cc`、`handler_wal_follower.cc`、`handler_reconstruction.cc`、`storage_rocksdb.cc`
  （`history_commit`、`standby_continue_chain`、`continuation_probe`）、`storage_rocksdb_handover.cc`、`chain_continuation.h`、
  `flare_operator/.../StateMachine/{Handover,HistoryContinuation,PromotionEvidence,RedundantCopy}.lean`
- 実測の根拠: 本番の入替の事後分析（47 GB のコピー、staged rebuild 1 台 13〜30 分、ディスク使用量 2 倍、300 GB への外挿）

---

## 0. 結論（改訂 2）

1. **旧 master を作り直さずに続けられる。ただし「L = S」では足りない。** 続けてよいのは、
   hid（窓）・epoch（E→E'）・binding（旧コピーの copy_id・master_id・incarnation、後継の binding、operator の世代）を
   1 本の**証拠鎖**（§3）に束縛でき、鎖の全リンクが旧 master・後継・operator の 3 者で一致するときだけ。
   L が同じだけでは、同じ sequence の別内容のコピー、別の窓の記録の流用を排除できない。
2. **旧コピーの同一性は durable な copy_id**（§3.3）。既存の `__flare_repl_copy_id`（DB の予約キー + `COPY_ID` ファイル）は
   process の再起動を跨いで残り、stage・restore・snapshot swap・reset で `new_copy_identity` により回転する。
   再合流の install 自身も世代（`:n`）を進めるので、同じ証拠の再利用（二度目の install）はできない。
3. **起動後は厳密に latest_seq == L を確認し（例外なし）、DB / WAL にどんな追加書き込みも許す前に、fenced install を行う**（§4、§6）。
   その前提の `LEFT_FENCE` marker は **fence の応答より前に durable** にする（§4.1）。
   fenced install は「旧 master が自分でラベルを付け替える」のではなく、**operator の grant（現在の世代・map version・
   hid・copy_id・L・S に束縛、1 回限り、期限付き）+ 後継（現 master）の確認 + 旧 master 自身の検査**の 3 者が揃ったときだけ
   1 回の synced batch で行う。operator / API が不通なら grant が無いので再合流せず、**HOLD（sticky、旧コピー無変更、自動の再合流・discard なし）**（§8.2）。
4. **後継の WAL は、旧 master が追いつくまで S+1 から pin する**（§7）。既存の `wal_pin`（`data_dir/WAL_PIN`、DB open 前に読む、
   TTL 10 年・リサイクル無しで開く）を、**owner と lease の期限を持つ複数 owner の pin** に拡張する。
   pin は後継の commit の中で（旧 master が起動する前に）取られ、確認時に同じロックの中で検証されるので、
   「いま WAL がある」だけを見る TOCTOU を作らない。**この owner 拡張は本機能の必須の依存**で、先に入って検証済みであることを
   段 2 の前提にする（§7.0）。
5. **証拠の不一致・lease/epoch の変化・WAL の gap/purge・起動中の再切替は HOLD + alert**（§8）。HOLD は旧コピーに
   何も書かず（install 後の HOLD は H5 の metadata だけが変わった E' の遅れた follower で、ユーザーデータは不変。§8.1）、
   旧 master を書き込み可能にも master にも戻さない。boot_id は fence の報告の鮮度にだけ使い、
   再起動後の一致条件には使わない。**fence の後の abort でも旧 master を release で Master に戻さない**（改訂 11、§4.2.1b.2 の R-NR。時計に安全性を頼らない）。
6. **規模**: 継続のコストはデータ量によらず「停止時間 × 書き込み量」の WAL だけ。ただし 10 倍の負荷では、その WAL が
   数十〜百 GB 級になりうるので、pin の期間・上限・追いつけないときの行き先を §12 で数値で扱う。
7. 実装は 5 段（§13）。段 0 は前提の実測と確認だけで、挙動は変えない。**挙動のフラグは置かない**。機能は、operator が
   段 0 の実測を reviewer がレビューし、ユーザーが承認した後のリリースに入る**定数**（容量・admission の上限、§13.3。実行時の設定ではない）が出荷されるまで grant を出さず、窓を「継続の対象」と印も付けないので、
   今の経路のまま動く（§13.3）。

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
確かめる必要がある（§13.1 の確認 V5）。


---

## 3. 証拠鎖（hid / epoch / binding に束縛する）

L = S は「後継は L まで追った」ことしか言わない。再合流に必要なのは「**この旧コピーが、この窓の、この履歴の、この後継の
binding の上で、L までで止まっていた**」ことの、3 者が独立に読める鎖である。

### 3.1 鎖のリンク

| リンク | 書く者・場所（durable） | 内容 | 前のリンクへの束縛 |
|---|---|---|---|
| H0 intent | operator: `status.handovers[]` の entry（窓の既存の intent CAS） | `hid`、partition、`gen`、`leaderEpoch`（operator の世代）、`map_version`、E、旧 master の **binding**（pod UID、boot_id、master_id、incarnation、`copy_id`）、後継 binding、**継続の対象である印 `continuation`（§13.3 の承認済みの定数を含むリリースだけが付ける）** | 起点 |
| H1 fence 報告 | 旧 master（V1 の `fenceStable` の二読一致: L、boot、incarnation、master_id に **copy_id** を加える）。**応答の前に `LEFT_FENCE` marker が durable（§4.1）** | `hid`、L、`copy_id`、`incarnation`、`master_id`、`boot_id`（鮮度のみ）、`in_flight == 0`、`marker_durable = true` | `hid`・binding が H0 と一致 |
| H2 seal / 継続の記録 v2 | 後継: `__flare_repl_continuation`（commit の 1 つの synced batch） | `hid`、`partition`、E→E'、S、`caught_up`、`completed`、`left_*`（master_id・incarnation・**copy_id**）、L、`master_id'`、`incarnation'`、`copy_id'`、`gen`、`leader_epoch`、`map_version_c`（commit 時）、`committed_at_ms`、`prev_digest` | `prev_digest = d01`（§3.1.1）: seal の引数に H0・H1 の生の項目を載せ、後継が `d01` を再計算して記録に含める |
| H3 grant | operator: `leftCopy.grant`（CAS）と、旧 master への `left_rejoin_grant` コマンド | `hid`、`leaderEpoch`、`map_version`、`copy_id`、L、S、E'、`d2`、`dg`、`grant_id`、`expires_ms` | `d2`（§3.1.1 の `dg` を載せる）。発行の直前に operator が現世代・現 map・現 master の epoch を再確認 |
| H4 後継の確認 | 後継（現 master）: `repl_left_confirm` の応答 | H2 が今も有効（E' の master、epoch・incarnation 不変、`stale` でない）、pin の owner が有効、`grant_id` と `d2` のエコー、**鮮度の nonce**（後継の boot_id はここだけ）、確認 latch の期限（§6.2） | H3 の `grant_id`・digest |
| H5 install 済み | 旧 master: 予約キー `__flare_repl_left_rejoin`（install の batch に同居） | `hid`、`grant_id`、`d2`、E、E'、S、L、旧 `copy_id` → 新 `copy_id`（世代 +1） | H3・H4 |

#### 3.1.1 鎖の digest（正準・ドメイン分離）

digest は**生の項目から各者が再計算して比べる**ためのもので、受け取った digest をそのまま信用する経路は作らない。

**符号化 `enc`**: ① 先頭にドメイン分離の接頭辞（ASCII、NUL 終端、digest の種類ごとに別）、② スキーマ版 1 byte、
③ 項目を**固定の順序**で、各項目を `tag(1 byte) ‖ len(u32 BE) ‖ value` の形で並べる（順序・tag は表で固定、項目の欠落・追加は版を上げる）。
整数は u64 BE（8 byte）、真偽は 1 byte（0 / 1）、文字列と ID は UTF-8 のバイト列そのまま（正規化なし、大文字小文字は区別）、
copy_id は `uuid ‖ ":" ‖ 世代（10 進）` の文字列。**任意項目は無い**（値が無い項目は `len = 0` で必ず現れる）。未知のスキーマ版・
tag の欠落・余りは `chain_broken`（HOLD）。SHA-256。

**3 つの digest（それぞれ接頭辞が違うので、別の種類の入力を取り違えても一致しない）**:

| digest | 接頭辞 | 項目（この順） |
|---|---|---|
| `d01`（H0・H1 の束） | `flare/old-master-continuation/d01/v1` | `hid`、`partition`、`gen`、`leader_epoch`、`map_version`、`E`、`L`、旧 `left_copy_id`（世代込み）、`left_master_id`、`left_incarnation`、後継の `succ_master_id`、`succ_incarnation`、`succ_copy_id`（いずれも H0 で束縛した値） |
| `d2`（H2 の記録） | `flare/old-master-continuation/d2/v1` | **記録の全項目**（§3.1.2 の表の全行。束縛項目の写しも含む）を記録の保存順で。すなわち `d01`、記録の版、`hid`、`partition`、`gen`、`leader_epoch`、`E`、`L`、`left_copy_id`、`left_master_id`、`left_incarnation`（束縛項目の写し）、`E'`、`S`、`caught_up`、`completed`、`master_id'`、`incarnation'`、`copy_id'`、`map_version_c`、`committed_at_ms`。**記録に載る項目で d2 の外にあるものは無い**（項目を足すときは d2 の版を上げる） |
| `dg`（H3 の grant） | `flare/old-master-continuation/dg/v1` | `d2`、`grant_id`、`leader_epoch`、`map_version`、`expires_ms`、旧 `left_copy_id`、`hid` |

`boot_id`・pod UID は digest に入れない（再起動・pod 作り直しで必ず変わり、旧 master が自分で再計算できないため。§3.1 の boot_id 参照。
台帳には診断用に記録する）。H4 の nonce は digest ではなく、`d2` と `grant_id` と一緒に往復する単発の値。

**各者が何を比べるか（生の項目から再計算し、32 byte を完全一致で比べる）**:

| 者 | 持っている生の項目 | 再計算・比較するもの | 不一致 |
|---|---|---|---|
| 旧 master | durable な `LEFT_FENCE` marker（H1 の項目 + fence 命令で受けた H0 の束縛。§4.1）、probe で読んだ後継の記録の生の項目、grant | marker から `d01` を作り、記録の `prev_digest`（= `d01`）と比べる。**記録の束縛項目の写しを marker の生の値と項目ごとに比べる（§3.1.2 の R-D1）**。記録の生の項目から `d2` を作り、記録の `d2` と grant の `d2` に比べる。grant の生の項目から `dg` を作って比べる | HOLD `chain_broken` / `h2_field_mismatch:<項目>` |
| 後継 | 自分の記録（生の項目 + `d2`）、seal の引数（`d01` の生の項目）、自分の commit 前の binding | seal で引数から `d01` を再計算して operator の渡した `d01` と比べ、**束縛項目の写しを引数の生の値と項目ごとに比べ、commit 時の項目が §3.1.2 の許可表を満たすことを確かめてから**記録を書く。confirm で、旧 master が送る `d2`・`grant_id`・`left_copy_id` を、自分の記録から作った値と比べる | seal 失敗（rollback）／confirm 拒否 |
| operator | H0 の intent、H1 の報告、probe で読んだ記録の生の項目 | `d01` を作って H1 と突き合わせ、**記録の束縛項目の写しを H0・H1 の生の値と項目ごとに比べ、commit 時の項目を §3.1.2 の許可表で検査し**、記録の生の項目から `d2` を作って記録の `d2` と比べ、grant に `dg` を載せる | grant を出さない（`hold:chain_broken` / `hold:h2_field_mismatch:<項目>`） |

どのリンクも L の数値だけでは通らない: 同じ L・S でも `copy_id`・`hid`・`gen`・`leader_epoch`・`map_version` が違えば `d01` が違い、
`d2` も `dg` も違う。試験（§13.2）は、**全項目について 1 つだけ変えると不一致になる**こと、digest の種類を取り違えると不一致に
なること、固定の golden ベクトル（flared の cutter と operator の単体で同じファイルを読む）で言語間の符号化が一致することを縛る。

**boot_id の位置づけ**: H1 の報告が「いまの」fence の応答であること（古い応答の使い回しでないこと）と、H4 の nonce の鮮度に
だけ使う。pod の再作成と再起動で boot_id は必ず変わるので、**再起動後の一致条件には使わない**（旧版も同じ。pod UID も同様）。
再起動を跨ぐ同一性は copy_id（DB の中）と incarnation で取る。

#### 3.1.2 H2 が再掲する項目の境界（1 つの規則）と、後継 binding の許される変化

H2（後継の記録）は H0・H1 で束縛した値を**もう一度**載せる。この写しが d01 とずれたまま通ることを塞ぐため、次の**1 つの規則**で境界を閉じる。

**規則 R-D（全項目に 1 つ）**: 記録の**どの項目も**、次の 2 種類のどちらかに分類される（分類されない項目は記録に載せない）。
- **束縛項目の写し**（H0・H1 で既に束縛した値の再掲）: 3 者はそれぞれ、写しを**自分が持つ H0・H1 の生の値（旧 master は marker、後継は seal の引数、operator は intent と H1）と項目ごとに完全一致で比べる**（R-D1）。さらに、写しから `d01` を再計算して `prev_digest` と比べる（R-D2）。不一致は `h2_field_mismatch:<項目>`。
- **commit 時の項目**（commit が新しく決めた値）: 下の許可表を満たすことを 3 者が検査する（R-D3）。
- **d2 は記録の全項目を覆う**（R-D4、§3.1.1）。これで、記録のどの項目を 1 つ変えても `d2` が変わり、写しの食い違いは R-D1 でも別に検出される（二重）。

| 記録の項目 | 種類 | 比べる相手と規則 |
|---|---|---|
| `hid`、`partition`、`gen`、`leader_epoch` | 束縛項目の写し | H0 / H1 の値と**完全一致**（`leader_epoch` が違えば operator の世代が変わったので窓ごと拒否） |
| `E`（= from_epoch）、`L`、`left_copy_id`（世代込み）、`left_master_id`、`left_incarnation` | 束縛項目の写し | H1（marker）の値と完全一致 |
| `prev_digest` | 束縛の digest | 写しから再計算した `d01` と一致（R-D2） |
| `E'`（to_epoch） | commit 時 | `E' ≠ E`、後継が名乗る現在の epoch と一致。operator が V2 の commit の引数で渡した値と一致 |
| `S`、`caught_up`、`completed` | commit 時 | `S > 0`、`caught_up = 真`、`completed = 真`（D7） |
| `master_id'`、`incarnation'`、`copy_id'`（改訂 12: commit が変えないので **`succ_*` の写し**。H0 の `succ_master_id`・`succ_incarnation`・`succ_copy_id` と項目ごとに完全一致） | 束縛項目の写し（R-D1） | 下表（変化なしの 3 行）。`d01` が `succ_*` を含むので R-D2 でも二重に縛られる |
| `map_version_c`、`committed_at_ms` | commit 時 | 下表の許される変化と、`committed_at_ms` の範囲 |
| 記録の版 | commit 時 | v2 のみ（v1 は D6 skip、未知の版は `chain_broken`） |

**後継 binding の H0 → commit の間に許される変化（これだけ。表に無い変化は拒否）**。H0 は後継の commit 前の binding（`succ_master_id`、`succ_incarnation`、`succ_copy_id`）、`gen`、`leader_epoch`、`map_version` を束縛する。

| 項目 | 許される変化 | 理由と検査 |
|---|---|---|
| master_id | **変化なし**: `master_id' == succ_master_id`（H0 で束縛した commit 前の値）`== left_master_id`。operator が H3 の直前に後継の probe で読んだ値とも一致 | **段 0 の V12（改訂 12）**: successor は旧 master の WAL を follow する replica で、seal は `get_master_id() == left_master_id` を要求し（`handover.cc:531`）、commit は `master_id := p.master_id`（= seal の時点の `get_master_id()`）を書く。**新しい uuid になるのは `cursor > 自分の sequence` の分岐（`:566-570`、`:3640-3643`）だけ**。したがって通常は等しい。等しくない記録は「commit が master_id を再生成した」異常で、`h2_field_mismatch:master_id`（HOLD-A。継続せず、窓自体は V2 まで進める）。再生成した値を許す枝は設けない |
| incarnation | **変化なし**: `incarnation' == succ_incarnation`（H0 の値）。operator の probe の値と一致 | **段 0 の V12**: commit は incarnation を書かない。open が `p.incarnation = get_incarnation()` を記録し（`handover.cc:316`）、seal・commit は変わっていれば `refused:incarnation` にする（`:535`、`:3802`）。記録の `incarnation` は現在の値（`:3848`）。窓の間の後継の入れ替わりは、等しい値の検査・copy_id の uuid と世代・pod UID（診断）・既存の `refused:incarnation` で見る。厳密な増加は要求しない（commit では増えない） |
| copy_id | **uuid・世代とも `succ_copy_id` と同じ**（変化は拒否。世代の +0 だけ許す） | **段 0 の V12**: commit は `kCopyIdKey` にも `COPY_ID` ファイルにも触れない（試験: 不変）。世代 +1 は使われないので許可表から外した（広げない）。uuid・世代が違えば後継が窓の間に入れ替わった |
| map_version | `map_version_c ≥ H0 の map_version`。operator が自分の台帳の V2 の map version と一致を確かめる | 窓の V1・V2 の map 書き込みで増える。operator の台帳に無い値は拒否 |
| leader_epoch / gen | **変化なし**（完全一致） | operator の世代が変われば窓は無効 |
| partition、E、L、left_* | **変化なし**（完全一致） | 束縛項目 |
| pod UID、boot_id、IP | 変化してよい（digest の外、診断用に台帳に記録するだけ。§3.1.1） | 再作成・再起動で必ず変わる |
| `committed_at_ms` | H0 の intent の時刻（operator の台帳）以上、検査者の現在時刻 + `clock_skew`（既定 60 秒、段 0 で確定）以下 | 未来・窓より前の時刻の記録の流用を拒否 |

後継の role は commit 前の replica から master に変わるが、これは窓の定義どおりで、記録の項目ではなく後継自身の確認（H4）で見る。

**R-D の再検査（改訂 12、段 0 の V12 の後。許可表を「後継 binding は変わらない」に直したので、束縛が弱くなっていないことを確かめた）**:

1. **何が後継の入れ替わりを見分けるか**: `master_id'`（= `left_master_id`）は、旧 master と後継が同じ履歴を共有していることを言うだけで、後継の**入れ替わり**の証拠にはならない（等しいことが正常になった）。入れ替わりは `copy_id'`（uuid・世代）、`incarnation'`、窓の間の `refused:incarnation`、H4 の確認（pod UID は診断）が見る。**`master_id'` を独立した束縛として数えない**。
2. **全項目が R-D のどちらかに分類されたままか**: 記録 v2 の全項目 = {`hid`、`partition`、`gen`、`leader_epoch`、`E`、`L`、`left_copy_id`、`left_master_id`、`left_incarnation`（束縛の写し）、`master_id'`、`incarnation'`、`copy_id'`（`succ_*` の写し）、`prev_digest`（束縛の digest）、`E'`、`S`、`caught_up`、`completed`、`map_version_c`、`committed_at_ms`、記録の版（commit 時）}。**どれも分類され、`d2` の項目と一致**（§3.1.1 の `d2` の項目 = この集合から `d2` 自身を除いたもの。`partition` は v1 に無かったので v2 で足す: §3.4）。
3. **v1 に無かった項目を v2 が持つこと**（段 0 の V12: v1 は 14 語）: `left_copy_id`、`copy_id'`、`gen`、`partition`、`prev_digest`、`committed_at_ms`（§3.4）。これらが無い記録は v1 で、D6 で skip。v2 の語数・順序・未知の版は cutter（golden ベクトル）で縛る。
4. **試験**（§13.2 `…-succ-binding-changes`）: 許可表の 3 行（master_id・incarnation・copy_id）は「**変化なし**」だけが通り、`master_id' ≠ succ_master_id`（再生成）・`incarnation'` の増減・`copy_id'` の世代 ±1 や uuid の変化は 3 者のどれでも拒否。この試験は、**実際の `history_commit` の出力**（段 0 の試験 `test_v12_…` と同じ入力）から作った記録が通ることを**肯定の試験**としても縛る（許可表が全窓を拒否する状態の再発防止）。

### 3.2 何が何を守るか

| 攻撃・事故 | 塞ぐもの |
|---|---|
| 同じ sequence の別コピー（PVC の作り直し、別 pod のコピー、restore、stage の取り込み） | `copy_id`（H1・H2・H3・H5）、回転（§3.3） |
| 別の窓・過去の記録の流用 | `hid`、`gen`、`leader_epoch`、`map_version`、`grant_id`（1 回限り・期限）、後継の記録が `stale` でないこと（H4） |
| 別の履歴（E→E'' など複数 hop、failover） | E / E'、後継の epoch・incarnation の確認（H4）、`prev_digest` |
| 旧 master が fence の後に書いた | `latest_seq == L`（§4）、予約キーだけの接尾の走査 |
| 後継が S+1 を失った | pin（§7）、`NEXT base == S+1` |
| operator の世代交代・古い operator の grant | `leaderEpoch` と `map_version` を grant・確認の両方で照合 |

### 3.3 durable copy_id（再起動を跨ぎ、stage / reseed / DB swap で回転する）

**現状（コードで確認）**: `storage_rocksdb::kCopyIdKey`（`__flare_copy_id`）は予約キーで、DB の中と
`copy_fs::kCopyIdFile` の 2 か所に `<uuid>:<世代>` を持つ。`new_copy_identity(why)` が uuid を新しくし、
呼ばれるのは: staging copy の作成、RESTORED marker の restore、identity の無い copy の初回 open、**snapshot swap**
（`storage_rocksdb.cc:5025`）、**reset**（空コピー、quarantine 後）。`bump_copy_generation` が世代だけ進める。
DB と ファイルの一致は `copy_identity_consistent` で見え、不一致は「別のコピー」扱い。つまり
**process の再起動で値が変わらず、コピーを置き換える操作では必ず変わる**性質は既にある。

**再合流に必要な要件**:

1. R-id1: 旧 master は V0（窓の前）の binding で copy_id を operator に渡し、H1 で再読して二読一致させる。
2. R-id2: 起動後の再合流の判定は、**DB の中の copy_id と `COPY_ID` ファイルの一致**（`copy_identity_consistent`）かつ
   H2 の `left_copy_id` との完全一致（世代込み）。不一致・不整合は HOLD。
3. R-id3: copy_id を回転させる操作は、**内容を別の系列に変えるすべて**: stage・restore・snapshot swap・reset・（新設）
   staged rebuild の切替・reseed。段 0 で `new_copy_identity` / `bump_copy_generation` の呼び出し元を全部列挙し、
   「DB の内容を別の系列に差し替える経路で回転しないもの」が無いことを単体試験で縛る（確認 V6）。
   **段 0 の V6（改訂 12）の結果**: 回転する経路は上の列挙のとおり試験で確認済み。**回転しない経路は次の 2 系統だけで、どちらも「同じ系列の続き」または別の止め方を持つ**。D8・R-id5 は「同じ copy_id = 同じ内容系列」と**読んではいけない**:
   - **WAL / forward の apply**（`apply_wal_batches`・`apply_forwarded_change`・`apply_batch`）: 同じ系列の続き。cursor・epoch・master_id・incarnation で守られる。旧 master は R-FROZEN で apply しない。
   - **merging full dump**（`handler_reconstruction.cc:482-556`。`copy.partial` を書き、key ごとに `set(behavior_dump)`、最後に `set_master_id`）: copy_id は**そのまま**で内容が変わる。止めるのは **D1 の `copy_partial`**（`promotion_forbidden`）と、dump が `latest` を動かすことによる **D12**。`master_id` が peer のものに変わることは**判別に使わない**（改訂 12 の V12 のとおり、peer = 後継の master_id は通常 `left_master_id` と等しいため）。fenced の間は R-FROZEN で dump を受けない。
   **ギャップ G1（段 0 の V6）を段 1 で閉じる**: `_emergency_reopen_empty`（`storage_rocksdb.cc:5545-5573`）は DB を消して空で開き直すが identity を作らず、`_swap_in_verified` の emergency 分岐（`:4879-4883`）はメモリ上の copy_id を**消えたコピーの id のまま**にして、次の open が mint する（`:2123`）まで続く。段 1 は `_emergency_reopen_empty` の中で `new_copy_identity` を呼び、`copy_state`（§4.2.1a）を `replica` で同じ batch に書く。段 0 の cutter `test_v6_copy_id_rotation_call_sites_are_the_audited_ones` の「`_emergency_reopen_empty` が mint しない」の表を同時に更新する（新しい経路が増えると失敗して判断を強制する、という仕組みはそのまま）。G1 が閉じるまでの安全は D12（空のコピーは `latest ≠ L`）。
4. R-id4: install の batch が `kCopyIdKey` の世代を 1 つ進める（`:n` → `:n+1`）。その後は同じ H2 / H3 の証拠で
   二度は通らない（冪等は H5 の予約キーで `already`）。DB と ファイルの更新の間で落ちたときは
   `copy_identity_consistent == false` になり、再合流は HOLD（§8）。
5. R-id5: **同じ sequence・別 copy_id は常に拒否**: 判定は latest_seq ではなく copy_id が先（決定表 D8）。

### 3.4 後継の記録 v2（`__flare_repl_continuation`）

v1 の項目（`hid, from_epoch E, to_epoch E', seq S, left_master_id, left_incarnation, master_id', incarnation,
old_last_lsn L, caught_up, leader_epoch, map_version, completed`）に、末尾へ足す:

| 追加項目 | 理由 |
|---|---|
| `left_copy_id` | 旧コピーの同一性（§3.3） |
| `copy_id'` | 後継自身のコピー（H4 の確認で後継の入れ替わりを見る） |
| `gen`（窓の世代。legacy は 0） | 窓の記録だけを初版の対象にする |
| `partition`（改訂 12。v1 に無い） | D9 の「記録の partition = 割り当ての partition = コピーの binding」と `d2` の項目（§3.1.1）に必要。段 0 の V12: 現在の v1（14 語）は `partition`・`copy_id`・`gen`・時刻を持たない |
| `prev_digest` | H0・H1 の digest（§3.1） |
| `committed_at_ms` | 再合流の有効期間の上限（wall clock）。期限切れは `expired` |

v1 の記録を読んだ旧 master は `record_v1` で再合流せず今の経路へ進む。追加項目は末尾なので、外部 standby の parser は
v1 として読み続けられる（cutter で確かめる）。

### 3.5 operator の台帳と grant（`status.handovers[]` の `leftCopy`）

台帳は**証拠の一部**（H0・H3）であり、改訂 1 の「根拠ではなく観測だけ」を改める。grant が無ければ再合流しない。

| 項目 | 内容 |
|---|---|
| `leftCopy.binding` | 旧 master の pod UID、boot_id（記録のみ）、incarnation、copy_id、master_id（窓の前に束縛した値） |
| `leftCopy.L / E / E' / S / master_id' / hid / gen / chain` | H1・H2 の値と `d01`・`d2`・`dg`（§3.1.1） |
| `leftCopy.grant` | `grant_id`、`leaderEpoch`、`map_version`、`expires_ms`、`state: none→issued→consumed`／`revoked`／`expired` |
| `leftCopy.state` | `recorded → granted → installed → caught_up`／`abortedAfterFence`（fence 点の後の abort。grant は出ない。R-NR3）／`hold:<reason>`／`refused:<reason>` |

運用規則:

- **機能の入口は H0 の `continuation` の印と grant の 2 つだけで、挙動のフラグは無い**（§13.3）。印が無い窓は v1 の記録になり
  （§3.4）、旧 master は今の経路のまま動く。印が付くのは、段 0 の実測が承認され、その定数を含むリリース（§13.3）が出た後だけ（実行時の設定ではない）。
- **grant は 1 回限り・期限付き**（既定 30 分、`left_rejoin_max_ms` 以内）。発行は、旧 master が Slave/Prepare に座った後の tick で、
  現世代の operator が `leaderEpoch`・`map_version`・後継の epoch を再確認して CAS で書く。
- **同じ partition で次の handover を始める intent の CAS が、未消費の grant を `revoked` にする**（既存の intent 書き込みに
  同乗。窓の中に新しい API 書き込みは足さない）。operator は未完了の `leftCopy`（`installed` で追いつき前、`granted`）がある partition の
  次の handover を、上限時間まで待たせる。**ただし、この待機と revoke は安全の根拠にしない**: revoke は旧 master に届かないことが
  あり、並行する failover は operator が止められない。H4 から install までの再切替の線形化は後継側の確認 latch（§6.2）で行い、
  防げない場合の状態と HOLD の意味は §8.1 で定義する。
- **operator が落ちている・API が不通のとき（印が付いた窓）**: grant が無い。旧 master は `left_grant_wait_ms`（既定 10 分、段 0 で確定）だけ
  wait し、超えたら **HOLD（`no_grant`）**。旧コピーは無変更、自動の再合流も、自動の rebuild / discard もしない（§8.2）。
  HOLD の後に grant が届いても flared は無視する（sticky）。API の復旧後に続ける・作り直す・捨てるのは、人の承認だけ。
- 書き込みはすべて窓の後の既存の status 書き込みに同乗する。CRD の schema は同じ変更で足し、読み戻しを試験する
  （`handoverFence` の schema 欠落で値が消えた事故の再発防止）。

### 3.6 旧 master 自身（予約キー `__flare_repl_left_rejoin`）

`v2 <hid> <grant_id> <d2> <E> <E'> <S> <L> <old copy_id> <new copy_id>`。`is_reserved_key` に加える（`__flare_repl_left_pending` も）。
再合流が済んだ証拠と冪等性（2 回目は `already`）に使う。

---

## 4. latest_seq == L（厳密）と、`LEFT_FENCE` marker の順序

要求は **latest_seq == L**（等号のみ、例外なし）。

**現実**: RocksDB の sequence は DB 全体（全 CF）で 1 本。予約キーを別の column family に移しても、書けば sequence は進む。
「予約キーの書き込みを別 CF に逃がす」「sequence の勘定から除く」では `latest == L` を作れない。作れるのは
**fence で L を決めた後は DB に何も書かない**ことだけ。そこで、L を決める**前に**、予約キーを含む DB への書き込みを
すべて止め（gate）、L をその後に読み、L と marker を durable にしてから応答する。

### 4.1 順序（reviewer 指摘 1 への対応）

**P0（V0 の `prepare`、窓の前。L を決める前なので `latest == L` を損なわない）**: 継続の印のある窓の `prepare` を受けた旧 master は、
DB の予約キー **`__flare_repl_left_pending`**（`hid`、`copy_id`、E、`master_id`、`incarnation`。synced batch）と、`data_dir` の
`LEFT_FENCE` marker の `state = pending` を書く。これは §4.2 の `left_guard` の**第 2 の証拠**（DB の中にあり、marker のファイルを失っても残る）で、
marker とは別の媒体に同じ hid・copy_id を持たせる。P0 が済まないと `prepare` は失敗し（窓は始まらない）、継続の印の無い窓では何も書かない。

旧 master の V1 fence 命令（`hid`、H0 の束縛、`continuation` の印を持つ）の処理順:

```
F0  印が無い窓は何もしない（今の fence のまま。marker も write suppression も無い）
F1  書き込み gate を閉じる（メモリ）: **storage 層の 1 つのフラグ**（§4.2 の④。`_db` への全ての書き込みが通る 1 か所で見る）を閉じ、
    **gate の内側にいる書き込みの drain（カウンタが 0）まで待つ**。ユーザーの書き込みだけでなく、**内部の書き込み**（incarnation、
    clean-stop の記録 `__flare_count_record`、耐久カウンタ、reaper の chunk、lazy expiry の Delete、flush_all、dump、orphan_purge、
    世代・identity の Put など予約キーを含むもの）も gate が止める。**whole-lock の排他では足りない**（段 0 の V1: 世代・identity 系は
    whole-lock を取らない）ので、F3 で L を読む前に drain する。gate の後に DB へ書くものは無い
F2  in_flight == 0 まで待つ（既存の fenceStable）
F3  L = latest_sequence_number を二読一致で読む（F1 の後なので、以後 latest は動かない）
F4  `LEFT_FENCE` marker を durable にする（下記）:
      { v, hid, partition, gen, leader_epoch, map_version, E, L, copy_id（世代込み）, master_id, incarnation,
        H0 の後継の束縛（succ_*）, state = fenced, crc }
F5  H1 の応答を返す（marker_durable = true を載せる）
```

**応答（F5）の前に marker が durable であること**が不変条件。したがって「fence は応答されたが marker が無い」状態は作れない。
F1〜F4 の途中で落ちたとき: 応答していないので operator は H1 を受け取っていない。**ただし印のある窓では、fence 点（V1 intent の台帳への記録）の後なので V1' も release も送らない**（応答の喪失と未実行を operator は区別できず、F4 が durable になっている可能性があるため。§4.2.1b.2 の R-NR1）。再送の fence が冪等に完了するか、abort → `abortedAfterFence`（HOLD-A）。
marker があっても L は後継の記録（H2）と照合されるので、応答が失われただけなら同じ fence の再送は**冪等**（marker の L を返す。
二読一致を再度行い、`latest == L` を確認する）。

**marker の書き方と費用**: marker は DB の外、`data_dir` 直下。`tmp` に書き → fsync → rename → ディレクトリの fsync（`WAL_PIN` と同じ）。
窓の中（V1〜V2）の同期書き込みが 1 回（数 ms 見込み、未測定）増えるので、段 0 の **V9** で窓の予算（`design-handover-window-100ms.md`）に
収まるかを測る。収まらなければ、V0（窓の前）に固定長の領域を確保しておき、F4 を **1 回の fdatasync**（2 つの slot と crc で
torn write を判別）にする。どちらでも「応答の前に durable」は変えない。

**fence の後に unfence は無い（改訂 11）**: F1 を始めた hid の marker と P0 の記録は、完了した install（§6）か人が承認した discard / rebuild（§4.2.2）でしか消えない。rollback（V1'）の unfence（改訂 8〜10 の `left_fence_release`、R-U1〜R-U5）は、旧 process の時計の進みの仮定（A-CLK）に安全性を置いており、VM の一時停止・live migration で成り立たないので取り下げた（§4.2.1b.2）。**fence の前**に窓が終わったときの `left_pending_cancel` だけが P0 の記録を戻す（§4.2.2 の 3。Master の権限に関与しない）。
F0' **F1 は P0 の記録を要する**: fence 命令は、同じ hid の P0 の記録（`left_pending`、marker `pending`）が無ければ `refused:no_p0`。F1 の入口で flared は `fence_started(hid)` をメモリに立てる（排他ロックの中）。

### 4.2 `left_guard`: marker が無い・読めないコピーの書き込みと promotion を flared 自身が拒否する（設計の不変条件）

**不変条件 INV-LG**: *旧 master であった証拠を持つコピーは、その証拠に対応する `LEFT_FENCE` marker が有効に読めないかぎり、flared が
書き込みも master の役割の受け入れも拒否する。* これは operator の分類・割り当て・段 0 の調査に**依存しない**（それらは追加の層）。
改訂 3 の「V10 で確かめ、確認できなければ規則を足す」は、条件つきの規則だったので削除し、**常に有効な規則**にした。

**旧 master の証拠（`left_guard` を立てる条件。どれか 1 つで立つ。起動時に全部を読む）**:

| # | 証拠 | 媒体 |
|---|---|---|
| G1 | `LEFT_FENCE` marker（`pending` / `fenced` / `hold:*` のどれでも）が存在する | `data_dir`（DB の外） |
| G2 | DB の状態記録 `__flare_repl_copy_state` の `kind = left_*`（P0、§4.1、§4.2.1a。**遷移と同じ batch で書く肯定の記録**。記録が無いことは証拠なしではなく、§4.2.1a の表で扱う） | DB（G1 と別の媒体） |
| G3 | **診断だけ**（改訂 6）。現 master の継続記録が自分の copy_id を `left_copy_id` として名指しているかを、起動後に 1 回 probe できる。**peer protocol に認証が無いので、結果は `left_guard` の状態に使わない**（解除にも立てるのにも使わない。stats と alert の文面だけ。§4.2.1） | 後継の DB（未認証の観測） |
| G4 | 証拠の媒体のどれかが**読めない・破損している**（marker のファイルの I/O エラー・crc 不一致・ディレクトリの不整合、状態記録 `__flare_repl_copy_state` の読み取りエラー・checksum / digest 不一致） | — |

G4 は「証拠があるかどうか判らない」を「ある」と扱う（fail closed）。証拠が **1 つも無い**（G1〜G4 のどれにも当たらない）コピーは、ふつうのコピー
として今の規則のまま。disk ごと失って G1・G2 が共に消えたコピーは copy_id も消えており（DB が空か別の copy_id）、別のコピーとして D8 と今の規則で扱う。

#### 4.2.0 R-FROZEN: HOLD-A の間、旧コピーの永続状態は変わらない（改訂 6、reviewer 指摘 1）

改訂 5 の §4.2.1 は「unknown では内部の書き込みを保留し、install は HOLD-A（旧コピー無変更）」とした一方、§4.2.3 の O5 は
`broken` / `unknown` でも replication を許すと読めた。受信した WAL の apply は DB を変える。**この矛盾を、1 つの規則で解消する。**

**R-FROZEN**: *`left_guard` が `undecided` / `broken` / `unknown` の間（および `fenced`、`hold:*` の間）、flared は旧コピーの永続状態を一切変えない。*
旧コピーの永続状態 = その `data_dir` 内の全ファイル（RocksDB の SST / WAL / MANIFEST、`LEFT_FENCE` marker、`COPY_ID`、予約キーを含む DB の内容）。
変えてよいのは次の 2 つだけ: (1) 完了する install（§6 の H5 の 1 batch。`left_guard` が満たされ、grant・confirm・D0〜D17 が通った後だけ）、
(2) 人が承認した discard / rebuild（旧コピーを retained にし、**別の data_dir・別の copy_id** で新しいコピーを作る。旧コピーのファイルは書き換えない）。

R-FROZEN の個別の帰結（表は実装の検査項目で、規則は上の 1 文）:

| 行為 | `undecided` / `broken` / `unknown` / `fenced` での扱い |
|---|---|
| 後継からの WAL の pull・stream・**apply** | しない（replication client を起動しない）。DB を変えるので、`broken` / `unknown` でも許さない |
| snapshot の受信・reseed | しない |
| **受信だけ**（別の staging 領域に受けて apply しない） | **v1 では許さない**。staging が旧 `data_dir` の外でも、(a) 受けた内容を後で旧コピーに載せる経路は install（H5、証拠が満たされた後）以外に無く、事前に受ける利点が無い、(b) 領域の取り違え・容量・pin の期間の分だけ検査が増える。必要なら別の設計 |
| role の割り当て（Slave / Proxy / Prepare / Master） | Master は拒否（`left_guard_refused`）。それ以外は**メモリ上の view**にだけ反映し、永続化しない・stream を起動しない。再起動で消え、operator が再送する。role が永続化される経路があれば、その永続化を `ok` になるまで遅らせる（段 0 の V13 で、role / map の適用が書く永続状態を**全部列挙**し、遅らせられないものがあれば `left_guard_check()` の対象に足す） |
| map の適用 | map の受け取りと、自分が master でないという解釈だけ（メモリ）。map のキャッシュや version を `data_dir` に書く経路は `ok` まで保留 |
| client の user 書き込み | `left_guard_refused`（④） |
| **local read** | しない。旧 master のコピーは後継より遅れており（L < S）、古い値を返さない。client 要求は Proxy として現 master へ転送するか、転送できなければエラー |
| flared の内部の書き込み・background（incarnation、clean-stop、耐久カウンタ、reaper、expire、**flared 起点の** flush / manual compaction の発行を含む flared 起点の書き込みと保守） | 保留・停止。**RocksDB 自身の自動 flush / compaction は止めない**（論理不変の下で許す。次の「論理不変と物理不変」） |
| 診断・通知（stats・alert・外向きの read） | してよい（旧コピーの永続状態に触れない） |

**論理不変と物理不変（改訂 7、reviewer 指摘 P2。選択: 論理不変だけを保証し、物理（ファイルのバイト）の不変は保証しない）**:

- 改訂 6 の「`data_dir` の全ファイルがビット単位で不変」は**取り下げる**。RocksDB の自動 compaction は SST を書き換える。さらに `DB::Open` 自体が新しい MANIFEST / OPTIONS /
  WAL / LOG を作る（recovery の再生・flush も）ので、`disable_auto_compactions`（open 時に CF option で指定しても、`SetOptions` で後から止めても）でも物理の不変にはならない。
  止められないものを不変条件にしない。
- **採る不変（論理状態 LS）**: (1) `latest_sequence_number`（flush / compaction は sequence を割り当てない。V13 で実測確認）、(2) 全 CF の**全キー・全値**（予約キーを含む。snapshot の順序つき走査の
  digest）、(3) `COPY_ID` ファイルと `LEFT_FENCE` marker の**バイト列**（flared 自身が所有するファイルで、flared が書かなければ不変。RocksDB は触らない）、(4) 状態記録の値。
  frozen の間 LS は変わってはならない。比べるのは LS だけで、SST / WAL / MANIFEST / OPTIONS / LOG のバイト・ファイル数・サイズは**比べない**（変わってよい）。
- **何を止めるか**: **flared 起点**の書き込み・flush・manual compaction（`CompactRange`）・`SetOptions` による設定変更・`DeleteFile` 等はすべて止める（R-FROZEN）。RocksDB 内部の
  自動 flush / compaction（バックグラウンド）は止めず、`disable_auto_compactions` を frozen の仕組みに使わない（したがって「解除時に元へ戻す」手順も要らない）。
  意味を変えない書き換えなので LS は不変。
- 帰結: frozen の間に起きる物理の書き換えは、LS の検査（E2E `…-left-guard-frozen-db`）で**同じ LS**と確認される。install の前提 D12（`latest == L`）・D8（同じ sequence の別コピーの
  検出）は LS の (1)(4) で判定し、ファイルのバイトには依存しない。

HOLD-A（旧コピーを無変更のまま、人の判断を待つ）の意味はこの規則で定義する。HOLD-B（install 後の崩れ）は旧コピーが既に変わっているので別（§8.1）。

#### 4.2.1 `unknown` の定義（改訂 6: G3 は判定に使わない）と、ローカル証拠で足りるか

**flare の peer protocol に、G3 の応答を認証する仕組みは今のコードに無い**（確認した範囲。段 0 の V14 で最終確認）:

- `src/lib/external_follower.h`: 「このクラスは**認証ではない**。listed peer のコストを bound するだけ」（peer はアドレスの一致で識別するだけ）。
- `src/lib/wal_standby.h`: 外部 standby は master へ接続し「no authentication」と明記。
- `repl_continuation <from_epoch>`（`src/lib/op_repl_continuation.h`、`wal_standby.cc` の F1 の probe）は平文のテキスト命令で、応答に署名・MAC・challenge は無い。
  `src/flared/external_follower_dial.cc` の `allowed[]` は接続後の**命令名**の許可で、相手の身元の確認ではない。
- `src/lib/binary_header.h` の SASL の opcode は client 向けの binary protocol の定数で、`src/flared/op_parser_binary_node.cc` では**コメントアウト**。
  `zookeeper_coordinator.cc` の認証は ZooKeeper の session のもので、peer の応答の身元・partition・epoch・保持範囲には効かない。
- node map は flarei から来る（署名なし）。TLS を peer の経路に張る仕組みも無い。

したがって、後継を名乗る相手の「記録なし」は**偽造・再送・取り違えで作れる**。偽の `none` で、G1・G2 を失った旧 master を「ふつうのコピー」として解放してしまう。
改訂 5 の「`none` は認証済みの完全な応答のみ」は、認証の方式を定めていなかったので、**採らない**（reviewer 指摘 2 の第 2 案）。認証付き応答を足す（credential が
peer・partition・epoch・保持範囲を束縛し、否定試験を持つ）のは peer protocol の別の設計・実装で、本書の範囲外。足された場合も、その改訂で別に議論する。

**改訂 6 の規則（G3 を判定の根拠にしない）**:

- **判定に使う入力は、ローカルの永続証拠だけ**: G1（marker）、状態記録 `__flare_repl_copy_state`（G2。**肯定の記録**）、G4（読めない）。master の形跡・ordinary-restart 述語は**使わない**（改訂 7、§4.2.1a）。
- **状態記録が欠けた（DB は読めるが `__flare_repl_copy_state` が無い非空のコピー）**は、後継が何と答えても、**`left_guard_unknown` で fail closed**（§4.2.1a の表）。解除は人の承認か rebuild のみ（§4.2.2）。
- **G3（後継の継続記録が自分の copy_id を名指すか）は診断だけ**: 起動後に 1 回、外向きの read として probe してよい（期限 `left_probe_deadline`、非同期、O5 の後）。
  結果は stats と alert の**文面**に出す（「名指しあり（未認証の観測）」→ alert の重大度を上げて人に急いで知らせる。「なし」・不通・不正は何もしない）。
  **どの結果も `left_guard` の状態を変えず、解除にもならない**（`none` は信頼されない。`named` でも状態は同じ）。偽の応答で変えられるのは alert の文面だけ。

**改訂 7: ordinary-restart 述語 P-OR は廃止する**（reviewer 指摘 P1）。「persisted な role が Master・epoch 一致・後の交代記録なし」は、
G1・G2 を失った旧 master も同じ形になり（交代記録を後から書く媒体が無い）、**不在から「ふつう」を導く**述語だった。ローカルの値が読めること（V13）は
鮮度・完全性・取り違えを保証しない。そこで次の (b) を採る。

#### 4.2.1a 選択: (b) 状態記録を role / fence の変更と同じ batch に置く（(a) は採らない）

**(a) を採らない理由**（reviewer の問いへの答え）: (a) は「独立した権威のある現在の map / grant による新しい証明」を要する。**今は無い**:
node map は flarei から来る署名なしの値（§4.2.1 前半）、grant は operator が K8s API 経由で書く status で、**flared は K8s API に接続しない**（grant は operator → 後継 /
旧 master への命令に載って届き、flared が API を引いて検証する経路は無い）、peer protocol に認証が無い。したがって (a) は v1 では成り立たない
（認証つきの経路を足すのは別の設計）。**そのため、ordinary / unknown の分類に外部の入力を一切使わない**: map・operator・後継・API は、権限を**減らす**方向
（拒否・HOLD）にだけ効き、`unknown` を解くことも「ふつう」と判定することもできない。API の不通・古い map・同名の再作成は、この規則の下では分類を変えない
（下記「境界」）。

**(b) 状態記録 `__flare_repl_copy_state`（DB の予約キー、`is_reserved_key` に加える）**: 全コピーが**常に 1 つだけ**持つ**肯定の記録**。不在を「ふつう」の根拠にしない。

```
v1 <copy_id> <kind> <E> <gen> <hid|-> <seq_before> <n_ops> <digest>
kind ∈ { replica | serving | left_pending }   （fenced / hold の別は marker が持つ。DB の記録は P0 の値のまま）
digest = H("flare/copy_state/v1" ‖ 上の全項目)   （§3.1.1 の符号化と同じ。各者が生の項目から再計算）
```

- **すべての role / fence の遷移は、この記録の更新と同じ `WriteBatch`（synced）で行う**。記録の更新が durable になる前に、その遷移の効果（Master として serve・fence の応答・
  Slave として apply）を外へ出さない。
  - Master の割り当て（`serving`, E）: 記録の put が durable → その後で role を有効にする（Master になる前の副作用は無い）。role を DB の外のファイルにも
    持つ経路があっても、**分類に使うのはこの記録だけ**（外のファイルは信頼しない。V13 が列挙し、記録の後に書く）。
  - 継続の印のある `prepare`（P0、§4.1）: `serving → left_pending` を、marker `pending` の前に **1 つの synced batch**で書く（§4.1 の `__flare_repl_left_pending` はこの記録の
    `kind = left_pending`・`hid` に統合し、別キーは持たない。以後 G2 = この記録の `left_*`）。P0 は窓の前・L を決める前で `latest == L` を損なわない。
    F4 の marker は `fenced`（hid・copy_id・E・L・digest）。DB の記録は `left_pending` のまま（fence 後に DB へ書かない）。
    「DB の `left_pending` + 有効な marker `fenced`」が満たされた状態。
  - install（H5）: `left_* → replica`（新しい copy_id・gen+1）を H5 の 1 batch に含める。fence 前の取消（`left_pending_cancel`、§4.2.2 の 3）: `left_pending → serving`（同じ E、gen+1）を取消の batch で。**fence 後に `serving` へ戻る遷移は無い**。
  - ふつうの master の crash・再起動: 記録は `serving`（E）のまま。**遷移が起きていないので、書き換えも不在もない**。
- **seq 束縛**: `seq_before` は記録を書く batch の直前の `latest_sequence_number`、`n_ops` はその batch の操作数。遷移は書き込み gate の内側（または Master になる前で他の書き込みが
  無い時）で行うので `seq_before` は確定する。open の検査: `latest >= seq_before + n_ops`（満たさない = 記録より古い状態に巻き戻っている疑い → `broken`）、
  digest 不一致・copy_id が `COPY_ID` ファイルと不一致 → `broken`。
- **記録を DB のレプリケーションに載せない**（予約キーとして stream・snapshot の対象外。snapshot / reseed / DB swap は新しい copy_id と `replica` の記録を**新しいコピー側の batch**で作る。
  master の `serving` が slave に複製されて「ふつうの master」に見える事故を防ぐ。V13 で全経路を確認）。
- **snapshot swap・staged switch は source / staging の予約キーをそのまま移す（改訂 12、段 0 の V13。上の「複製されない」は stream だけの話）**: stream では replica の `wal_decoder` が予約キーを内容ごと捨てる（`:7139-7152`）が、`_swap_in_verified`（restore batch `:4979-5016`）は `last_lsn`・`source_epoch`・`reason`・`incarnation`・`restore_done`・`rebuilt_from`・`partition_binding`・`restored_unverified` だけを書き直し・消し、`switch_to_staging`（batch `:1189-1191`）は `restored_unverified`・`partition_binding` だけを消す。**他の予約キーは source のものが live になる**。したがって新しい予約キーは**明示的に**扱う:
  - **swap の restore batch と switch の batch に、`copy_state` の書き直し（新しい copy_id・`replica`・`E`・seq 束縛を、新しいコピーの batch として）と、`left_pending`・`left_rejoin`（および `copy_state` に統合しなかった将来の `left_*` キー）の delete を足す**。同じ synced batch。これが無いと replica が別のコピーの状態記録（`serving` や `left_*`）を持ち込み、§4.2.1a の分類（「`serving` が slave に複製されて「ふつうの master」に見える事故」）が起きる。
  - **copy_id を変える全経路は、`kCopyIdKey` を書く batch に `copy_state` の copy_id の書き直しを同居させる**（`new_copy_identity`、`bump_copy_generation`（`truncate` の世代 +1）、`_swap_in_verified`、`hard_reset`、`quarantine_reset`、G1 を閉じた `_emergency_reopen_empty`）。`COPY_ID` ファイルとの間の落ち方は R-id4 のまま。これが無いと `copy_state` の copy_id と `COPY_ID` が不一致になり `broken`（§4.2.1a の表）になる。
  - **予約キーの棚卸しを cutter で縛る**: `is_reserved_key`（`:112-121`）の全キーについて、swap の restore batch と switch の batch が「delete / 書き直し」か「持ち越してよい（理由つきの許可リスト）」のどちらかに分類していること。**新しい予約キーが増えて分類されないと失敗する**。既存の継続関連キー（`continuation`・`pending_history`・`continued`・`handover_done`・`standby_continuation`・`bulk_chain`・`count_record`）は今 swap で消えずに移っている（段 0 の V13）。**この棚卸しは段 1 で一緒に行い、持ち越すのか消すのかを各キーについて決める**（本書は新しいキーの規則だけを決め、既存キーの扱いは変えない）。
- **破損の検出**: open は RocksDB の `paranoid_checks = true`、記録の読み取りは `verify_checksums = true`。Corruption は G4（`broken`）。

**新しい分類（`unknown` の定義を置き換える）**:

| 記録 | G1（marker） | 結果 |
|---|---|---|
| `serving`（digest・copy_id・seq 束縛が整合）・E が自分の最後の leader_epoch と一致 | 無い | **ローカルに健全な master 記録**（P-OR は使わない）。**これは権限の証明ではない**: 「最後に serving と記録された」だけで、現在も master であることは言っていない。Master として serve / write / promote するかは今の flared と同じ経路（map の割り当て、§4.2.1b.1）で決まり、本書は何も足さない・何も緩めない |
| `serving` | **有る** | `broken`（不一致） |
| `left_pending`（整合）| marker 有効（`fenced` / `hold:*`）| `left_guard` 満たされる（従来、§4.3） |
| `left_*` | 無い・読めない・不一致 | `broken`（従来） |
| `replica`（整合） | 無い | ふつうのコピー（G1 が有れば `broken`） |
| 記録が**無い** | DB が空で `COPY_ID` も無い（新しいコピー） | 新規。最初の遷移の batch で記録を作る |
| 記録が**無い** | DB が空でない、または `COPY_ID` が有る | **`left_guard_unknown`**（「DB は読めるが記録が欠けた」。後継の応答に**関わらず**） |
| 記録が読めない・digest / copy_id / seq 束縛が不整合 | 任意 | `broken` |

「G2 が欠けた」は、(b) では**キーの削除か巻き戻しでしか起きない**: 予約キーはユーザー命令・`flush_all` 等で消せない（V13 で DB を消す経路を全部列挙し、
`left_guard` / 記録の保護を足す）。残る経路は (1) 媒体の破損（paranoid / checksum で `broken`）、(2) 手作業の改ざん・別コピーへの DB 差し替え（copy_id が `COPY_ID` と不一致 →
`broken`、`COPY_ID` も無ければ新コピー）、(3) 古い一貫した DB への巻き戻し（下記の限界）。

**ふつうの master の crash が P-OR を要しないこと**: crash した master の DB は `serving` の記録を持ち、`left_pending` への遷移が無かったので記録は書き換わっていない。
digest・copy_id・seq 束縛は crash の前後で整合する（記録の batch は synced で、crash は後続の batch の末尾だけを失いうる = `latest >= seq_before + n_ops` は保たれる）。
よって (i)「今も master」は記録の**肯定**で確定し、(ii) 切替で fence された旧 master は記録が `left_*`（または `replica`）なので `serving` に見えることは**作れない**。

**境界（保証すること・しないこと）**:

- **保証**: 継続の印のある窓に参加した（P0 が成功した）旧 master が、`left_*` の記録・marker・`COPY_ID` のうち、`serving` に見える・「ふつう」に見える状態になる経路は、
  **DB 全体の巻き戻し**以外に無い。
- **しない（限界）**: DB 全体を、P0 より前の一貫した状態（同じ copy_id・同じファイル群）へ戻された場合は、局所の値だけでは検出できない。守りは (a) snapshot / restore / DB swap 経路が必ず
  copy_id を回転する（V13 で全経路を確認）、(b) install は `latest == L`・H2 との copy_id 一致を要し、巻き戻したコピーは L に届かず D12 で HOLD、(c) 既存の epoch の検査と control plane。
- **failover（旧 master が応答しない）**: 旧 master が停止して別が master になった場合、旧コピーは `serving` の記録のままで、局所には区別が無い（`serving` は権限の証明でない: §4.2.1b）。これは**現行と同じ**
  （既存の `epoch_mismatch` の rebuild / discard 経路が受け持つ。継続の対象外で、本書は悪化させない: 継続の install は grant・G1・`left_*` の記録を要するので、`serving` のコピーは継続されない）。
- **API の不通・古い map・同名の再作成**: 分類に使わない（上記 (a) の理由）。API 不通は §8.2 の sticky HOLD。古い map は、自分を master にしない方向にだけ効く（②③）。
  同名の再作成された pod / PVC は別の copy_id（空 DB なら「新規」、DB が有って `COPY_ID` / 記録が合わなければ `broken` / `unknown`）で、grant は copy_id・UID に束縛されて効かない。

**移行（記録が無い既存の DB）**: 記録を書かない既存のコピーは、強制を入れた版で一律 `unknown` になってしまう。そこで **2 段のロールアウト**にする（§13.3）:
(1) **writer 版**: 記録を書くだけ（強制なし）。起動時に記録が無い非空のコピーへは、**role を operator から受けた後に**（Master の割り当ては既存の epoch の検査を通ったもの）
`serving` / `replica` を書く。この版では `left_guard` は動かず、継続の印も出ない。(2) **有効化の前提 V15**: 全 partition の全コピーに有効な記録が有ることを operator が一覧で確認してから
reader（強制）版・有効化に進む。記録が無いコピーが残っていれば有効化しない。これは有効化の承認（別の承認）の前提で、実行時の knob ではない。


**`left_guard_unknown` のとき**（`broken` と同じ 4 か所、同じ関数 `left_guard_check()`、同じ応答。理由の表示だけ `unknown:<why>` で区別）:
role の Master / promote の適用拒否、map で自分を master にしない、client 書き込みと local read は `left_guard_refused`、内部の書き込みと replication は R-FROZEN で停止、
install（D18）の前提は HOLD-A `left_evidence_unknown`（旧コピー無変更）。stats `left_guard=unknown:<why>`、alert を出す。

#### 4.2.1b `serving` は権限の証明でない: 権限の鮮度と、P6 の範囲（改訂 8、reviewer 指摘 P1）

**0. 規則（明記）**: `__flare_repl_copy_state` の `kind=serving` が意味するのは **「このコピーのローカル DB は整合している（digest・copy_id・seq 束縛が合い、`left_*` でも `broken` でもない）」** だけで、
**「このコピーが今も master として serve / write / promote してよい」という権限の証明ではない**。通常の crash と、未計画 failover で別コピーが昇格した後の旧コピーの再起動は、
どちらも `serving` を残し、**局所の値では区別できない**。したがって `left_guard=ok` は「継続・fence の証拠が欠けていない」ことだけを言い、
**`left_guard` も `serving` の記録も、Master として listen・write・promote する根拠に使わない**。使うと権限を**増やす**ことになるので、本書は使わない。

**1. 今の flared は、再起動した旧 master に何をするか（コード確認、基準 `kjob/flare-p6-design-8` の `src/`）**:

| 段階 | 今の挙動 | 場所 |
|---|---|---|
| 起動・登録 | `startup_node` は index（flarei / operator）へ接続して `node add` に成功しなければ**起動を失敗させる**（`return -1`）。接続不能のとき process は終了する（再起動ループ）。例外は operator が `first_build_approval_pending` と答えたときの待機だけで、その間も listen しない | `cluster.cc:318-` `_first_index_attempt` 449-、`flared.cc:344-361` |
| listen | K8s 版は**登録の応答を適用した後**にだけ listen する。非 K8s 版は先に listen するが、この時点の role は proxy（map 無し）で master として何も受けない | `flared.cc:353-357`、`flared.cc:289-293` |
| 最初の map | 応答の map を `_reconstruct_node` で適用する。**最初の map（version 0）は無条件に受理**し、自分の role が proxy 以外なら boot shift を予約する。`node_map_version` が現在より古い map は無視する（それ以降の単調性だけ） | `cluster.cc:1553`、`1584-1585`、`flared.cc:454` |
| Master の role | boot shift（proxy → master）は `_shift_node_role` を通る。ここで flared が自分で見るのは **`promotion_forbidden`（コピーの健全性: discard 済み・switch 未解決・rebuild 中・partial・quarantine・copy identity 不一致）と partition binding だけ**。通れば `history_on_promotion` / `advance_source_epoch("promotion")` で**新しい source epoch を発行**し、state が active なら再構築を飛ばして master になる | `cluster.cc:2958-2979`、`3045-3060`、`3082` |
| 書き込みの関所 | `pre_proxy_write` / `pre_proxy_read` は、map の partition の master が自分で、`_promotion_refused` でなければ通す。**他のコピー・epoch・term・map の鮮度との照合は無い** | `cluster.cc:2128`、`2286-2300` |
| slave 側の epoch 検査 | `epoch_mismatch` は slave が**master の WAL を引くときの**検査で、master が自分に role を適用するときの検査ではない | `op_repl_sync_wal.cc:266`、`handler_reconstruction.cc:1211` |
| **state だけが変わる map（改訂 12、段 0 の V10 M5・V16）** | master/down → master/active（V1'）は role が変わらないので `_shift_node_role` を通らず、`_shift_node_state` は何もしない。flared 側の検査は **tag 付きのときの `history_map_gate` だけ**（tag なしは無検査）。P6 の ③ は `_reconstruct_node` の入口でこれを止める（§4.2.3） | `cluster.cc:1697-1701`、`:2965-2975` |
| 権限の源 | **index 側だけ**。flarei は down した node の role を proxy にし、master を preserve した node が戻っても別の master がいれば proxy にする（`cluster.cc:886-`、`1038`）。operator は割り当て前に `lastMasterHistory` で旧コピーを分類する（`PromotionEvidence.lean` ほか）。flared 側に独立の鮮度の検査は**無い** | 同左 |

**結論（今の事実）**: 未計画 failover の後に再起動した旧 master は、(a) **index が不通なら今も書き込めない**（起動しない・listen しない）、
(b) index が正しい map（別コピーが master、自分は proxy / slave）を返せば slave として再同期する（`_shift_node_role` の slave 分岐、truncate を伴う full dump）、
(c) **index が古い map・誤った Master 割り当てを返せば、flared はそれを止めずに新しい epoch で書き込み可能になる**。(c) は **P6 と無関係に今の flare にある**。

**2. P6 の範囲と「今より弱くならない」こと（選択: 別 Issue に分離 + P6 は権限を足さない）**:

- **P6 の追加は拒否・停止の方向だけ**: `left_guard`（§4.2）、R-FROZEN（§4.2.0）、状態記録の `broken` / `unknown`、fenced install の前提。いずれも Master の割り当てを**通す**方向には働かない。
  `serving` の旧コピーに Master の role が来たときの経路は**今と同一**（上の表のとおり。P6 は挙動を変えない）。したがって (a)(b)(c) は P6 の前後で変わらず、P6 は今より弱くならない。
- **P6 が足すもの**: (i) 継続の印のある窓で fence された旧 master（`left_*`）が、marker / 記録を失っても Master にも promotion にもならず、writes を受けない（`left_guard`）。(ii) その旧 master を、grant・後継の確認・`latest == L`・
  pin の 3 者の証拠で Slave として継続させる（作り直さない）。**(ii) は Slave の role を与える経路で、Master の権限は与えない**。
- **P6 は Master の権限を戻す経路を一つも持たない（改訂 11。unfence の取り下げ）**: 改訂 8〜10 は rollback（V1'、`left_fence_release`）の unfence を P6 が与える唯一の権限とし、R-U1〜R-U5（世代・同一 process・権限喪失の観測・nonce の 2 段・failover の `g'` の義務づけと `W` の待ち）で守った。**この守りは、旧 process の時計が実時間に対し `1/f` 以上の速さで進む（A-CLK）という仮定に依存する**。クラウド VM・Kubernetes node は一時停止・live migration されうる。flared の全ての時計（MONOTONIC / BOOTTIME / REALTIME）が止まり補正もされない場合、`W` の実時間の経過は保証できず、遅延した release の commit が後継の公開後に旧 master を unfence しうる。この仮定は flared の中から検出も測定もできず、環境の保証も得られない。**時計・lease・nonce の期限・世代のどれにも安全性を頼らず、fail closed にする**（改訂 10 の Q-P の代替）。R-U1〜R-U5・nonce・`D`・`W`・`f`・`m`・`g'` の義務づけ・`superseded`・3 時計の検査と、その E2E・定数・V17 の時計の項は**全部削除**した。

  **R-NR（fence の後は release で権限を戻さない）**:

  **R-NR1（fence 点。operator、台帳）**: 継続の印のある窓の **fence 点 = `demoting` entry（hid・gen・binding・V1 intent）を台帳に書く CAS**（既存の順序: V1 の publish より前に書く）。operator は fence 点の後、旧 master を**「fence 済みかもしれない」**と扱う。H1 を受け取ったか（応答の喪失、F4 は durable で F5 だけ失った場合）、fence 命令が処理されたかを区別しない（区別できない状態を安全側に倒す。fence を報告した場合は必ずこれに含まれる）。fence 点より前の abort は R-NR2 の `left_pending_cancel`（§4.2.2 の 3）の範囲で、旧 master は fence されていない。

  **R-NR2（flared。durable かつ局所、時計を使わない）**: `fence_started(hid)`（メモリ。F1 の入口で立てる）または marker が `fenced` / `hold:*` の間、flared は次を**無条件に**拒否する（旧コピーの LS は不変、`left_fenced_refused` を返す、stats と alert）:
  (a) Master の role の割り当て・`promote`（`left_guard_check()` の②）。(b) 自分をこの partition の master とする map（**V1' 型の tagged map を含む**。`g`・`map_version` の大小に関わらない。③）。(c) release 型の命令（廃止した `left_fence_release` / begin / commit は存在しない命令として `refused:release_unsupported`）。(d) user write・local read（④、従来）。
  **解除は完了した install（§6）か人が承認した discard / rebuild（§4.2.2 の 1・2）だけ**。判定が見るのは durable な marker（再起動をまたぐ）と、この process のメモリ（`fence_started`）だけで、flared の排他ロックの中で評価される。**時計・lease・世代・nonce・メッセージの到着順や遅延のどれにも依存しない**: 一時停止・分断・再送・順序の入れ替えで任意に遅れた V1'・release・Master の map は、いつ届いても同じ状態に当たって拒否される。`fence_started` で F4 が未完のまま process が落ちると、再起動後は marker `pending` で `left_guard_broken`（§4.2.3。人の承認）。process が生きていれば再送の fence が冪等に完了する。

  **R-NR3（operator。fence 点の後の abort の扱い）**: 印のある窓が fence 点の後に abort する（下の R-NR6 の表の各経路。takeover の `recover` の roll back の行を含む）とき、operator は:
  (i) **V1' も release も送らない**（`runHandovers` の V1' の唯一の関所 `act == .send`（`Handover.rollbackDue`）に guard を足す。印の無い窓・legacy には何もしない）。
  (ii) successor の `discard g hid` を**今と同じに確認する**（discard の成功はその hid の commit を永久に不可能にする。discard が確認できなければ entry は halt し、再度問う）。
  (iii) 台帳 `leftCopy.state := abortedAfterFence`（この hid の証拠は死んだ。grant は出ない。`PromotionEvidence` はこの旧 master を昇格の候補にしない）。alert。
  (iv) partition の master は**通常の経路**が決める: (iv-a) successor（または次の候補）が ready なら、既存の `windowReHandover`（旧 hid の記録を discard → 新しい hid・E' の fresh window。V1 は保たれ、旧 master は fenced のまま）。**fresh window はこの旧コピーに継続の印を持たない**（P0 は fence 後の DB 書き込みで L が動くので不可。hid を跨ぐ marker の付け替えは P6 の範囲外）。(iv-b) ready な候補が無ければ entry は halt（何も送らない）し、**通常の failover の規則**が決める（P6 は待ちも世代の義務も足さない）。
  (v) 旧コピーは HOLD-A（`aborted_after_fence`。新しい master の記録の hid・L と marker が合わず D9 `other_window` でも止まる。sticky、R-FROZEN で無変更）。**戻る道は 2 つだけ**: 継続の fenced install（committed な窓の記録が旧コピーを名指すとき。この hid は discard 済みで commit しないので、abort の後に使える継続は無い）、または人の承認の rebuild（別の data_dir・別の copy_id、§4.2.2・§8.2。Q-B）。

  **R-NR4（未計画 failover と P6）**: 旧 master が fenced の partition の未計画 failover は**今のまま**（世代の採番・install・待ちを足さない）。別の master が昇格しても、旧 process が生きていて古い V1'・Master の map・release を後から受け取っても、R-NR2 で拒否される。旧コピーは R-NR3 (v) と同じ（HOLD → 人の承認の rebuild）。

  **R-NR5（残る限界、隠さない）**: P6 が足すのは拒否だけで、Master の権限の出どころは今と同じく index の map（§4.2.1b.1 の (c)、P7）。**fenced のコピー**は R-NR2 で (c) の影響を受けない（`serving` のコピーには残る）。

  **R-NR6（可用性の費用。fence の後の abort は旧 master に戻らない）**: 窓のプロトコル（`handover-window-operator.md`）の rollback / abort の各経路で、今と P6 の違い。

  | 経路（V1' の送信元） | 今（**印の無い窓**。**変更しない**） | 印のある窓、fence 点の後（P6） |
  |---|---|---|
  | 窓の中の fence / re-validation / seal（`tail_behind` を含む）/ replica gate の失敗（`windowSeq` → `.rollBack`） | `rollingBack` → successor の discard を確認 → **V1' を全 pod へ**（`rollbackPublishMs` = 5 s 以内）→ 旧 master が Master に戻る → 後の retry | discard を確認 → **V1' は送らない** → `abortedAfterFence` → fresh window（re-handover）または halt → failover。旧 master は fenced のまま、旧コピーは人の承認の rebuild |
  | 窓の中の re-arm の失敗（V2 の前） | 同上 | 同上 |
  | V2 が昇格の gate に拒否される（replica の commit の前、`aborted` + `.send`） | 同上 | 同上 |
  | takeover の `recover`: sealed + 旧 master が生存・期限超過 / open・none で旧 master が V1 / discarded（いずれも roll back の行） | V1' | **re-handover（既存の `reHandover` の分岐）または halt**。V1' は送らない |
  | takeover: committed（V2 を先へ）/ sealed で旧 master が不在・期限内（V2 を続ける）/ 旧 master が Terminating・UID 不一致（re-handover または abandon） | V1' ではない | **変わらない**（V1' を使わない行は P6 でも同じ） |
  | fence 点より前の abort（windowPre の失敗。V1 を送っていない。`requested` → abandon） | V1 が無いので V1' も無い（successor の discard だけ） | **変わらない**。P0 済みなら `left_pending_cancel`（記録の取消だけ。旧 master は Master のまま） |
  | legacy の ordered handover・replica の継続・印の無い窓（有効化の前は全ての窓） | V1' の rollback | **変わらない**（印が無いので guard は何もしない） |

  **費用の定量**（数値は未測定のものを V18 で測る。仮の値を事実として書かない）:
  (1) **partition の書き込み不可の時間**: 今は abort で `T_discard + rollbackPublishMs（≤ 5 s）` の後に旧 master が戻る。P6 は fresh window の完了（`T_discard + T_re-open + fence_report + seal + V2`）までで、**re-open（E' の発行・gate の事前計算）が書き込み停止の中で走る**（今は窓の前の「時間が自由」な pre-window で行う）。この差は未測定（V18-2）。候補が ready でなければ halt → failover まで master 不在が続く（今は 5 s 以内に戻る）。
  (2) **旧コピーの rebuild**: 今の abort は旧 master が Master のまま残り rebuild は無い。P6 は人の承認つきの rebuild（47 GB で 1 台 13〜30 分・ディスク 2 倍、300 GB で 1.4〜3.2 時間、§12）。その間 Active な slave が 1 つ少ない。**ただし今の窓が成功した場合も旧 master は rebuild されるので、「abort の後の旧コピー」が今の「成功した窓の後の旧 master」と同じ扱いになる**（abort だけが rebuild を増やす）。
  (3) **頻度**: 影響を受けるのは**印のある窓が fence 点の後に abort した場合だけ**。窓は pre-window で検証されてから V1 を送るので多くない見込みだが、abort の頻度はこのリポジトリでは未測定（V18-1）。
  (4) **下げる手段**（採否は段 3 で決める。安全の根拠ではない）: operator は、fence 点の前の確認（successor が Ready、R4 の gate、replica の追従）が揃っている窓にだけ継続の印を付ける。partition ごとに印を付けない（今の経路のまま、今の rollback を保つ）ことも可能。

  **release が戻る条件は無い**。fence の後に旧 master が Master に戻る経路は、P6 には存在しない。


- **P6 は P7 に依存しない**: P6 は Master の権限を与える経路を持たない（R-NR）ので、P7 の `master_term` も権限の鮮度ゲートも前提にしない。P6 の有効化・段の順序は P7 を待たない。ただし **P7 が無い間、(c) は `serving` のコピーに残る**ことを §14 と E2E に明記する。

**3. 別 Issue（P7 案）「flared の master 権限の鮮度ゲート」**: 未計画 failover 一般の問題（旧 master の再起動・古い map・誤った Master 割り当て）。P6 から切り離して起票する（**起票はユーザー確認待ち**、Q-O）。
P6 の設計書はここに概要だけを置き、P7 の承認・実装を前提にしない。

**4. P7 の設計スケッチ（採否は別 Issue の設計で決める。P6 はこれに依存しない）**:

- **durable な fencing 根拠 = partition ごとの単調な `master_term`**。index（flarei / operator）が **master が変わるたび**（failover・計画的 handover・割り当て）に増やし、map の各 partition に載せる。
  flared は `max_master_term_seen` を `__flare_repl_copy_state` の記録に**同じ synced batch で**持つ（role の適用と同じ batch。§4.2.1a の規則をそのまま使う）。
- **ゲート**: flared は、map の自分の partition の `master_term` が `max_master_term_seen` **以上**で、かつ**今回の起動で index から得た新しい応答**に由来するときだけ、
  Master として listen / write / promote する。`term` が自分の記録より**小さい**（index が古い状態から戻った・古い map）なら `authority_refused`（`left_guard` と同じ 4 か所の関所、R-FROZEN と同様に旧コピーは無変更）。
  term が無い map（旧 index）は今の挙動（互換、段階移行）。
- **新鮮さ**: 登録の応答に起動ごとの nonce を載せて往復させる（署名なし・鎖は使わない。「今回の起動のあとに index が答えた」ことだけを言う）。API 不通・応答が無いときは今と同じく起動しない。
- **peer の照会（reduce-only）**: Master になる前に、同じ partition の peer（slave）に source epoch / role を問う。**自分より新しい epoch の master を名乗る peer が 1 つでも有れば拒否**する。
  peer protocol に認証は無いので、応答は**権限を減らす方向にだけ**使う（偽の応答は DoS に留まり、偽の「問題なし」は何も許可しない）。
- **限界**: index が `term` ごと誤った割り当て（operator の不具合）を出す場合は止められない（control plane）。term が無い旧 index・全 index の状態の巻き戻し（term も戻る）は、
  `max_master_term_seen` を持つ flared にだけ検出される（巻き戻しの検出は flared が一度は新しい term を見ていることが前提）。
- **移行**: map 形式の追加は後方互換（旧 flared は無視）。writer（flared が term を記録）→ index が term を出す → reader（強制）の 3 段。有効化は別の承認。

**5. この節の E2E と検証**: §13.2 の `…-restart-after-failover-*`（今の挙動の特性化と、P7 の受け入れ試験の区別）、`…-abort-after-fence-*`、`…-fenced-master-refused-restart`、`…-pre-fence-cancel`（R-NR1〜R-NR6）。V16（新、段 0）: 上の表のコード確認を、実際の flared の
ログ・統計で再確認する（失敗時の挙動、boot shift の順序）。

#### 4.2.2 `left_guard_unknown` の解除（これ以外では消えない）

1. **人の承認**（唯一の解除）: 既存の `FlareCopyDiscardApproval` と同じ型（UID 束縛・期限・1 回限り。対象は copy_id と、理由 `why`）の承認で、次のどちらか。
   (a) discard / rebuild（旧コピーを retained にして**別の data_dir・別の copy_id** で新しいコピーを作る。§4.2 の解除 2 と同じ。**既定・推奨**）、
   (b) 「証拠なしと扱う」の承認（`accept_unknown_evidence`）。人が自分で後継の状態を確認した場合の手段で、承認の記録（承認者・期限・copy_id）を
   DB の予約キーに durable に残し（承認の消費は旧コピーへの書き込みなので、R-FROZEN の例外として、承認を消費する 1 回の書き込みだけを許す）、alert を出す。
   リスク（旧 master だった証拠を人が見落とすと継続が壊れる）は人の責任として明記する。
   承認がない限り、時間の経過・再起動・operator の再割り当て・後継の応答（G3）では解除されない。
2. **媒体の復旧（G4 の `broken` のみ）**: G1 / G2 が読めなくなっていた原因（I/O エラー）が直り、有効に読めるようになった場合。
   `unknown`（記録が欠けた）は復旧する証拠が無いので、この経路では解けない。flared 自身の再 open の判定で決める（operator の申告では解けない）。

#### 4.2.3 open の順序（`left_guard` が確定する前に、書き込みも serve もしない）

`left_guard` の状態は `undecided`（起動直後）→ `ok` / `broken` / `unknown` のいずれかに**一度だけ**確定する（その後の変化は §4.2.2 など上の解除だけ）。
`undecided` では ①〜④ のすべてが `broken` と同じく拒否する（既定で閉）。判定の入力は**ローカルの証拠（G1・状態記録・G4）だけ**で、
外部への問い合わせは入らない（期限待ちも無い）。

```
O0  プロセス開始: left_guard = undecided。R-FROZEN（§4.2.0）がそのまま効く: listen しない（client・replication・operator の受付なし）、
    role / map の適用を受けない（メモリの view も作らない）、レプリケーションの stream・pull・snapshot を張らない、flared の内部の書き込み
    （incarnation、clean-stop の記録、耐久カウンタ、reaper の chunk、copy_id の初期化など予約キーを含む DB 書き込み）を一切しない
O1  storage を開く。RocksDB の recovery が行うこと（WAL の再生・manifest）以外の書き込みを flared は行わない
    （recovery は新しい sequence を作らないことを段 0 の V13 で確認。作る経路があれば、その書き込みを証拠の読み取りの後に回す）
O2  G1（marker）と G2（予約キー）を読む。読めない・crc 不一致は G4
O3  状態記録の digest・copy_id・seq 束縛を検証する（§4.2.1a）。paranoid_checks / verify_checksums の Corruption は G4
O4  §4.2.1 の判定表で `ok` / `broken` / `unknown` を確定し、メモリと stats に出す
O5  確定の後で初めて listen と、状態に応じた serve を許す:
    - `ok`: 通常。保留した内部の書き込み（incarnation 等）をここで行う
    - `broken` / `unknown`: R-FROZEN が効いたまま。operator / stats / 承認の受付（読み取りと承認の消費だけ）と、Proxy としての転送だけ。
      Master への変更・client の user 書き込み・local read・内部の書き込み・replication・role / map の永続化は行わない
    診断 probe（§4.2.1）は O5 の後に 1 回だけ、外向きの read として非同期に送る。結果は stats / alert の文面だけで、判定に使わない
```

O0〜O4 のあいだに flared が DB に書く経路があれば不合格（E2E `…-left-guard-open-order`）。

**`left_guard` が有効（満たされている）条件**: G1 の marker が crc まで有効に読め、`state` が `fenced` / `hold:*` で、marker の `hid`・`copy_id`・E・L が
G2（があれば）と一致する。**証拠があるのに満たされない**（marker 無し・読めない・crc 不一致・G2 と不一致・`state = pending` のまま窓が終わっている）
状態を `left_guard_broken` と呼ぶ。

**`left_guard_broken` のとき flared が必ず行うこと（検査の場所は 4 か所、すべて同じ関数 `left_guard_check()` を呼ぶ。1 か所でも迂回があれば試験で落とす）**:

| 場所 | 検査 | 応答・結果 |
|---|---|---|
| ① open（起動時、storage を開く前後） | 証拠 G1〜G4 を全部読み、`left_guard` の状態を**メモリと stats に確定**する。読めない媒体は G4。この前に serve を始めない | 状態が `broken` なら、以降の ②③④ が拒否。stats `left_guard=broken:<why>`、alert |
| ② role の適用（operator の割り当て・`set_role` / partition の割り当てを受ける経路） | Master（および master になる遷移）への変更を、`broken` / `unknown` なら**適用しない**。Slave / Proxy / Prepare も **メモリ上の view としてだけ**受け、永続化しない・replication client / 受信 / apply を起動しない（§4.2.0 の R-FROZEN） | 命令に `left_guard_refused` を返し、role は現状（Proxy）のまま。`master`／`promote` の要求は常に拒否。Slave の割り当ては「受けた」と返すが、何も起動しない（再合流は install の前提 D9 が `broken` / `unknown` を HOLD にする） |
| ③ map の適用（node map の更新で「自分が master / active」と読める場合。**置き場所は `cluster::_reconstruct_node` の入口と `op_node_sync`。tag（`_fence_gen != 0`）の有無に依らない**。改訂 12） | `broken` / `unknown` / `fence_started` / `fenced` / `hold:*` なら自分を master として扱わない（ルーティングも master の処理も立てない）。判定は `history_map_gate` の `is_master_in_map = role_master && active` と同じ述語を**tag なしの map にも**適用する | map の更新自体は受けるが、自分の entry は変えず（メモリ上の view のまま）、`left_guard_refused_master_map` を数え alert。`op_node_sync` は `left_fenced_refused` を返す。**V1'（master/down → master/active）は role が変わらず `_shift_node_role` を通らない**ので、④ でなく ③ がここで止める。起動時の登録応答（version 0 の map は無条件に受理される M2）も `_reconstruct_node` を通るのでここで止まる。operator が map を誤って自分を master にしても、flared は master にならない |
| ④ 書き込みの関所（**storage 層の 1 つのフラグ**。`pre_proxy_write` には置かない。改訂 12） | `broken` / `unknown` / `undecided` / `fence_started` / `fenced` / `hold:*` なら、`_db` への**あらゆる書き込み**（user key・予約キー・世代・identity・CF の作成と drop・DB の削除を伴う入れ替え）を storage に渡さない。`left_guard` が満たされていても、`fenced` の間は（§4.3）拒否のまま。**local read も拒否**（INV-LG④の読み側: 下の「必須」） | user の set / delete は `left_guard_refused`（既存の write 拒否と同じ形のエラー）。内部の書き込みは保留・失敗（`latest` を動かさない）。許す書き込みは **gate の許可トークンを持つもの**（install の H5 の batch、`left_pending_cancel` の batch、承認の消費の 1 回の書き込みだけ。R-FROZEN の例外と同じ） |

**④ を storage 層に置く理由と、列挙する経路（改訂 12、段 0 の V10・V4）**: 段 0 は master の役割を受ける経路と user key を書く経路を全部列挙した（`docs/old-master-continuation-stage0.md` の表 V10-1・V10-2）。`pre_proxy_write` を通るのは W1〜W3（set 系・delete・incr/decr）だけで、**次の経路は通らない**ので `pre_proxy_write` の検査では保護できない。`flush_all` は今 replica のときだけ拒否で、master/down・proxy は通る。

| 経路 | 入口 | 今の拒否 | ④ での扱い |
|---|---|---|---|
| W4 flush_all（`truncate`） | `op_flush_all.cc:114-147` | replica だけ | gate が止める（`truncate` を含める） |
| W5 dump（key を書く側）・reconstruction の merging dump | `op_dump.cc:393` | なし | gate |
| W6 orphan_purge | `op_orphan_purge.cc:122` | partition 無しだけ | gate |
| W7 reaper | `handler_reaper.cc:109` → `reap_expired` | active な master だけ（chunk ごと） | gate（chunk の途中の競合も drain で閉じる） |
| W8 get の lazy expiry | `storage_rocksdb.cc:2481-2497`（`get` → `remove`） | `_lazy_expiry_delete`（降格で下りない） | gate が Delete を止め、**local read の拒否（下）が読みを止める** |
| W9 WAL / forward の apply | `apply_wal_batches`・`apply_forwarded_change`・`apply_batch` | cursor・epoch | gate（R-FROZEN） |
| W10 snapshot の受け取り・staged switch・`hard_reset` / `quarantine_reset` / `discard_copy` | 各 op | `reserve_restore` 等 | gate（swap の restore batch の書き直しは §4.2.1a） |
| W11 restore / backup / `copy_discard` / `wal_pin` / `history` | 各 op | op ごと | gate（許可トークンを持つ install・cancel・承認の消費だけ通す） |
| 世代・identity・open / close（`advance_source_epoch`・`set_master_id`・`_write_count_record` 等） | whole-lock を取らない | なし | gate（**ロックでは作れない**。flag と drain） |

**ゲートの形（段 1。flared の挙動として規則を固定し、実装の細部は段 1）**: `_db->Put/Delete/Write/CreateColumnFamily/DropColumnFamily` を**直接呼ばず**、1 か所の内部関数を通す。その関数が (a) gate が閉じていれば許可トークンの有無を見て拒否、(b) 通すものは `inflight` カウンタを持って実行する。F1 は閉じてから `inflight == 0` を待つ。RocksDB の `StackableDB` ラッパは段 1 で比較する案（未検証）。**直接呼びが残っていないこと**は、`left_copy_tail` / V6 の監査と同じ cutter（`storage_rocksdb*.cc` の `_db->` 書き込み呼び出しの grep と許可リストの照合。**新しい書き込み経路が増えると失敗して判断を強制する**）で縛る。clean 停止の `_write_count_record`（`__flare_count_record` の Put、count が不明なら Delete。段 0 の V1: これが clean 停止が書く唯一の予約キーで `latest` を L+1 にする）も同じ関所で止まる。

**必須: INV-LG④ の読み側（local read の拒否。段 0 の V4）**: 旧 master が master/down に降格しても `_lazy_expiry_delete` は真のまま（role が master のまま）で、**期限切れの key を読むと `get` が user key の Delete を書く**（試験: `latest` が +1、tail は `tail_has_user_ops`）。書き込みの関所だけでは `get` の中の `remove` の**呼び出し元の読み**は返ってしまうので、(i) gate が Delete を止めるだけでなく、(ii) `fence_started` / `fenced` / `broken` / `unknown` の間の local read は拒否し、Proxy として現 master へ転送する（§4.2.0 の表のとおり。旧 master は後継より遅れており古い値も返さない）。(i)(ii) のどちらも要る（(i) は多重防御、(ii) は古い値の拒否）。

**map の関所の置き場所（段 0 の V10 の表 V10-1。M1〜M5）**: `node sync` → `reconstruct_node`（M1。tag があるときだけ `handover_map_gate`）、起動時の登録応答（M2。ゲートを通らない）、boot shift（M3）、`_shift_node_role`（M4。role / partition が変わるときだけ。`promotion_forbidden` と partition binding のみ）、**state だけが変わる map（M5 = V1'。`_shift_node_state` は何もしない）**。role の関所（②）は M4 だけを止め、**M1（tag なし）・M2・M5 は ③ を `_reconstruct_node` の入口に置くことで止める**。operator の通常の map 更新（failover・scale・reconcile）も旧 master を Master に戻しうるが、これは V1' ではなく R-NR4 / `PromotionEvidence` の範囲で、**R-NR2（flared 側の ③）が最後の砦**。

加えて、**install（D18）の前提**にもする: `broken` / `unknown` は D9 `no_left_fence`（marker 無し・読めない）／`left_guard_broken`（G2 との不一致）で HOLD。
旧 master を「たぶん fence されていた」と推定して続けることはしない。

**解除（`left_guard_broken` / `fenced` / `hold:*` の証拠が消える条件。これ以外では消えない）**:

1. **完了した install**: H5 の batch（§6、`__flare_repl_left_rejoin`）が durable になったとき。install の batch が G2 の予約キーも削除する
   （同じ batch）。その後で marker を `released_by_install`（hid つき）にして削除する。batch と marker の削除の間で落ちたときは、
   H5 の予約キー（hid・grant_id 一致）が有るので install 済みと判って marker を片づける（G1 だけが残っても、H5 が有れば満たされる）。
2. **人が承認した discard / rebuild**: 既存の `FlareCopyDiscardApproval`（UID 束縛・期限・1 回限り、§8.2）の承認で、旧コピーを retained にして作り直す、
   または捨てる。新しいコピーは `new_copy_identity` で別の copy_id を持つので、G1〜G3 は新しいコピーに対して立たない。承認が無い限り flared は自分では消さない。
3. **（改訂 11 で置換）fence の後の窓の rollback による解除は無い**。`fence_started` 以降に marker・G2 を戻す命令は存在しない（`left_fence_release` は取り下げた。受け取っても `refused:release_unsupported`）。fence の後の解除は上の 1（完了した install）と 2（人が承認した discard / rebuild）だけ。
   **fence の前に窓が終わった場合だけ**（marker が `pending` で、この process が `fence_started` を立てていない）、hid つきの operator 命令 `left_pending_cancel` が P0 の記録（`left_pending → serving`、同じ E・gen+1）と `pending` marker を取り消す。これは**記録の取消で、Master の権限を戻す操作ではない**（fence 前の旧 master は map のとおり Master のままで、cancel はその権限に何も足さない）。順序は「記録を `serving` に戻す batch → marker を削除」。どこで落ちても marker か記録が残り、`serving` + marker の不整合は `broken`（§4.2.1a の表、人の承認）で安全側。cancel と fence は flared の排他ロックの中で全順序になる: cancel が先なら後の fence は `refused:no_p0`、fence が先なら cancel は `refused:fence_started`。hid が違う cancel・fence 後の cancel は拒否。`pending` の上の新しい P0（`fence_started` が無いときだけ）は上書きできる。
   **marker が無い・読めないコピーには効かない**（対象が信頼できないので、上の 1 か 2 だけ）。


**operator の分類は追加の層**: operator は引き続き、`lastMasterHistory` が E' の master と違う旧コピーを promotion の候補にしない（`PromotionEvidence`、
段 3 の単体）。しかしそれが破れても（誤った割り当て・別の operator・手動の操作）、flared が ②③④ で拒否する。逆に、flared の拒否を operator が
「再試行・別の経路」で回避しようとしても、解除は上の 3 つに限られる。

**V10 の位置づけ**: 段 0 の V10 は、②③④ 以外に master の役割を受ける・user key を書く経路（例: 管理用の直接書き込み、特殊な restore 経路）が
**無いことの網羅の確認**に格下げする。見つかった経路には `left_guard_check()` を足す（設計の規則は変えない）。
**段 0 の V10 の結果（改訂 12）**: 列挙の結果、④ を `pre_proxy_write` に置く実装は**誤り**（W4〜W11 が通らない）で、置き場所を storage 層に、③ を `_reconstruct_node` / `op_node_sync` に直した（上の ③④ と表）。保護は V10 の結果に依存しない、という規則は変わらず、**置き場所の誤りを試験で検出する**: E2E `…-left-guard-all-gates` は W1〜W11 と M1〜M5 を seam で直接要求する。

**DB への書き込み**: `broken`（特に marker の無い再起動）では内部の書き込みを保留するが、保留できずに `latest > L` になっても
継続を損なうだけ（D12 → HOLD）で、データは壊れない。

### 4.3 起動後の確認と write suppression

- marker がある間（`fenced`）、flared は open 時と停止時の**予約キーを含む DB への書き込み**（incarnation の更新、clean-stop の
  記録、耐久カウンタ等）を保留し、必要な記録は marker 側に持つ。**具体的には**（段 0 の V1）: 既存コピーの起動は DB に何も書かない（書くのは「その状態が無いとき」だけ）。
  clean 停止が書くのは `_write_count_record` の **`__flare_count_record` の Put 1 個（count が不明なら Delete）だけで、`latest` が L+1 になる**。これも §4.2 ④ の関所で止める
  （`_count_record_on_close` を偽にする経路と同じ効果。保留できない書き込みは見つからなかった）。保留は**ロックでは作れない**ので 1 つのフラグで見る（§4.1 F1）。保留できない書き込みが段 0 の V1 で見つかった場合は、
  **その書き込みを F1〜F3 の前（L を決める前）に済ませる**ように fence の順序を直す。**比較の方を緩めない**（§4.A）。
- 再合流の最初の検査は `latest_sequence_number == L`（等号）と copy_id 一致（`copy_identity_consistent`）。等号を満たせば、
  接尾が空であることが同時に分かるので走査は要らない（走査は診断用に残す）。
- `latest ≠ L` は決定表 D12 のとおり HOLD。`< L` は電源断などで末尾を失った、`> L` は fence の後の書き込みの疑いで、
  ユーザーキーがあれば `write_after_fence`（CRITICAL）。「予約キーだけだから許す」という分岐は無い。
- clean 停止・kill -9 のどちらでも、gate と write suppression のおかげで `latest == L` のまま（kill で page cache は残る。
  電源断で失った末尾は `< L` で HOLD）。

### 4.A 付録（非既定・採用しない提案）: `L_final` の例外

**既定は §4.3 の厳密な `== L` のみ。この付録は採用しない。** 私見でも不要: 保留できない書き込みが見つかっても、直すのは
比較ではなく順序（F1 で止める、または書き込みを L の前に済ませる）。reviewer が例外を求める場合に限り、次の全部を満たすときだけ検討する。

- **予約書き込みの列挙**: 段 0 の V1 が全キーを列挙し、固定の許可リスト（候補: incarnation の更新、clean-stop の記録、耐久カウンタ。
  実際の集合は V1 で確定）に入るものだけ。ユーザーキー・meta の label 行・`kCopyIdKey`・epoch・cursor の変更は**不可**。
- **完全性の durable な証明**: 書く**前に**、書く内容（キーと値の digest）と書いた後の位置 `L_final` を marker に fsync してから
  書く（write-ahead）。書いた後に marker の `state = reserved_done(L_final, suffix_digest)` を更新する。途中で落ちたら
  `reserved_pending` が残り、HOLD（`latest` が marker の予測と一致していても許さない）。
- **照合**: `latest == L_final` かつ `(L, L_final]` の WAL がすべて許可リストのキーだけで、digest が marker と一致、marker の
  hid・copy_id・E・L が記録と一致。後継の記録の L は変えない。
- 例外を使った再合流は alert に `l_final_used` を出し、E2E（§13.2 の `…-l-final`）を別に持つ。これらが揃わない限り入れない。

---

## 5. 旧 master が証明すること（決定表）

純関数 `decide_left_copy`（`chain_continuation.h` の `decide_chain` と同じ作り。入力の全組合せを数える試験で
「continue は全条件が揃う 1 通りだけ」を縛る）。上から順に評価し、最初に当たった行が結果。

結果の種類:

- **skip**: この機能の対象外。今の経路（`epoch_mismatch` → staged rebuild）へ。alert なし。
- **wait**: 観測不足。上限付き。コピーは変えない。
- **HOLD**: 安全の根拠が崩れた。コピーに**何も書かず**、旧 master を書き込み可能にも master にもせず、alert（§8）。
  自動で作り直しへは進まない（§8 の解除規則による）。
- **continue**: fenced install（§6）へ。

| # | 条件 | 結果 | reason |
|---|---|---|---|
| D0 | 割り当てが Slave/Prepare でない、または後継の記録が継続の印（§3.5）を持たない（機能は印と grant で入るので、フラグは無い） | skip | not_eligible |
| D1 | コピーが健全でない: `copy_partial`・`rebuild_in_flight`・`rebuild_parked`・`switch_unresolved`、quarantine、restored_unverified、bulk pending、**`copy_identity_consistent` が偽** | HOLD（identity 不整合）／skip（その他） | copy_unhealthy / copy_identity_inconsistent |
| D2 | 自分の epoch が現 master の epoch と同じ | 通常の follow | same_epoch |
| D3 | master の識別（epoch・incarnation・master_id・copy_id'・reason）を最後まで読めていない、または probe の前後で変わった | wait | unobservable |
| D4 | master の epoch の reason が `continued` でない | skip | not_continued |
| D5 | probe の記録が無い・読めない・`from_epoch` が自分の epoch でない・`to_epoch` / master_id / incarnation / copy_id' が現 master と違う（**stale: 後の切替・再構築・再切替**） | HOLD（自分の `LEFT_FENCE` / grant が有って epoch が進んでいる＝再切替）／skip（記録も grant も無い） | re_switched / stale / no_record |
| D6 | 記録が v1（`left_copy_id`・窓の印なし） | skip | record_v1 |
| D7 | 記録が `completed` でない、`caught_up` でない、L または S が 0、`to == from`、`prev_digest` が窓の H0・H1 と合わない、**束縛項目・`succ_*` の写しが d01 の生の値と違う（§3.1.2。`master_id' ≠ succ_master_id`＝commit が master_id を再生成した、`incarnation'`・`copy_id'` の変化を含む）** | HOLD | not_completed / not_caught_up / bad_record / chain_broken / h2_field_mismatch:<項目> |
| D8 | **`left_copy_id` ≠ 自分の copy_id（世代込み）**、`left_master_id` ≠ 自分の master_id、`left_incarnation` ≠ 自分の incarnation | HOLD | identity_mismatch（**同じ sequence の別コピーはここで止まる**） |
| D9 | 記録の hid・partition ≠ 割り当ての partition ≠ コピーの partition binding、**`LEFT_FENCE` が無い・読めない・crc 不一致、または G2 との不一致＝`left_guard_broken`**（§4.2。INV-LG: 書き込みと promotion も flared が拒否）、`LEFT_FENCE` の hid・E・L・copy_id・`d01` が記録と違う、marker が `hold:*`（sticky） | HOLD | other_partition / other_window / no_left_fence / left_guard_broken / sticky_hold |
| D10 | grant が無い・期限切れ・`consumed`・`revoked`、または grant の hid・`leaderEpoch`・`map_version`・`d2` / `dg` が記録・現在の operator の世代と違う（operator / API の不通はここに現れる） | `left_grant_wait_ms` まで wait → 超えたら **HOLD（sticky。以後に届いた grant は無視、§8.2）** | no_grant / grant_expired / grant_mismatch |
| D11 | `committed_at_ms` から `left_rejoin_max_ms`（既定 6 h）超過 | HOLD | expired |
| D12 | **`latest_sequence_number` ≠ L**（§4: 厳密な等号、例外なし）。`< L` は電源断などで末尾を失った、`> L` は書き込みの疑い | HOLD（`> L` でユーザーキーがあれば CRITICAL） | behind_old_last / ahead_of_fence / write_after_fence |
| D13 | L が自分の WAL の batch の境界でない | HOLD | l_not_boundary |
| D14 | probe の `NEXT` がまだ読めない | wait | next_unknown |
| D15 | `NEXT` の base > S+1（後継の WAL が S+1 を失った）または ≤ S | HOLD | wal_gap / overlap |
| D16 | 後継の確認（H4）が拒否: pin の owner を取れない・期限切れ・`stale`・世代の不一致・lease/epoch の変化・確認 latch を取れない（後継が再切替の途中、§6.2） | HOLD（install 前なので旧コピー無変更） | confirm_refused:<why> |
| D17 | 排他ロックの中で D2・D8・D12 をもう一度確かめて 1 つでも変わっている、または確認 latch の期限（§6.2 の install 期限）を過ぎている | HOLD（install 前なので旧コピー無変更） | changed_under_lock / confirm_expired |
| D18 | すべて満たす | **continue**（§6） | continued |

改訂 1 の「rebuild」は、**証拠が崩れた行では HOLD** に変えた（HOLD の意味は §8.1: install の前は旧コピーの論理状態（§4.2.0 の LS）を変えない）。理由: 証拠が崩れた旧コピーを無言で作り直し（= 旧コピーを
retained にして新しいコピーを作る）へ流すと、原因の調査が消える。skip は「この機能の対象でない」だけで、今と同じ。

予約キーの集合は `is_reserved_key` と同じ（§4 の write suppression が効いていれば、接尾に予約キーも出ない）。
`left_rejoin_max_ms` は記録から再合流までの上限で、旧 master の owner の hard cap `left_pin_hard_cap_ms`（§7.2、改訂 12）以内にする（定数表の検証で `left_rejoin_max_ms ≤ left_pin_hard_cap_ms` を縛る。replica の pin の `wal_pin_max_ms` = 120 秒とは別の定数）。
D8 は「`left_master_id` = 旧コピー**自身**の master_id」の検査で、後継の `master_id'` とは無関係（改訂 12: `master_id'` は通常 `left_master_id` と等しい）。D8 の `copy_id` の検査は「同じ copy_id = 同じ内容系列」を意味しない（§3.3 の非回転の 2 系統は D1・D12 が止める）。

---

## 6. fenced install（再合流の手順）

再合流は「旧 master が自分でラベルを付け替える」操作ではなく、**現世代の下の fenced な操作**。3 者の同意が要る。

```
旧 master (flared)                     後継 = 現 master                      operator
  │ D0〜D9, D11〜D15 を評価（読み取りのみ）                                      │
  │ ── LEFT_FENCE・copy_id・latest == L を確認（§4）                              │
  │                                                                  grant を CAS（H3, 現世代・map_version 再確認）
  │ <──────────── left_rejoin_grant（hid, grant_id, d2, dg, expires）──────────────│
  │ ── repl_left_confirm(hid, grant_id, d2, copy_id, L) ─────────────────────────▶ │
  │                                     記録 H2 が有効か（epoch・incarnation 不変、stale でない）
  │                                     pin の owner `left:<copy_id>` を S+1 から確保・lease 延長（§7）
  │                                     **確認 latch を取る**（§6.2: この間は後継は新しい handover の fence をしない）
  │ <───── confirm ok（nonce、pin lease、latch 期限、現在の latest）────────────── │
  │ 排他ロック → D12/D8/D2 と latch 期限を再確認（D17）→ 1 つの synced WriteBatch:
  │   source_epoch := E'、reason := continued、master_id := M'、repl_last_lsn := S、
  │   rebuilt_from := (M' E' E')、`__flare_repl_left_rejoin`（H5）、**G2 の `__flare_repl_left_pending` の削除（§4.2 の解除 1）**、copy_id の世代 +1
  │ メモリ更新（_superseded_epoch := E、bump_follow_generation）→ 同じロックの中
  │ ── repl_left_installed(hid, grant_id) ───────────────────────────────────────▶ │ latch を解く
  │ ── `_try_wal_reconstruction`（cursor S の増分）─▶ 通常の replica と同じ
  │                                                                  stats から leftCopy.state := installed → caught_up
```

要点:

1. **grant は書き込みの権限**であり、flared が単独で install することは無い（grant が無ければ D10 で wait → HOLD）。
   grant は `leaderEpoch`・`map_version`・`grant_id` を持ち、後継の確認でも同じ値を照合する。operator の世代が
   変わったら grant は無効（再発行は新しい世代が H2 を再検証してから）。
2. **後継の確認（H4）は pin の確保と確認 latch で、後継の DB は変えない**（pin の marker と latch はメモリ + 後継の `data_dir` の marker）。
   確認は install の**直前**に行う。H4〜install の間の再切替の扱いは §6.2（reviewer 指摘 2）。
3. install の batch は**ユーザーのデータに触れない**。旧版と同じく epoch・master_id・cursor・rebuilt_from に加え、
   H5 と copy_id の世代を同じ batch で書く。DB と `COPY_ID` ファイルの更新の間の落ち方は §3.3 R-id4。
4. 書き込みの拒否: 旧 master の role は V2 の Proxy → 割り当てで Slave。install の前後で **user write は拒否**のまま
   （fence の後の write が通らないことは E2E で縛る）。install は role にも map にも触れない。master になる経路は
   今のまま（R3 の分類・昇格の gate は、`rebuilt_from = (M', E', E')` + `continued` を replica と同じに読む）。
5. 追いつき: install の後は通常の follower。**追いついた（follower の cursor が後継の latest に十分近づき、後継が pin の owner を
   release するまで）**を `caught_up` とし、それまで §7 の pin を保つ。追いつく前に旧 master が master 候補になることは
   無い（operator の昇格の gate は R3 と catch-up の既存の規則。段 3 で単体）。

### 6.1 原子性と途中の落ち方（各 phase）

| phase | 落ちた・不通のとき | 結果 |
|---|---|---|
| 判定中（読み取りのみ） | どの kill でも何も書いていない | 起動し直して同じ判定（`LEFT_FENCE` が有る間は DB へも書かない） |
| grant の CAS の前後 | operator の kill・API 不通 | grant 無し → wait → 上限で HOLD、旧コピー無変更。grant が書かれていて未配達なら、期限で失効 |
| confirm の前後 | 後継の kill | 後継の記録は DB の永続キーで残る。再起動後に確認をやり直し。pin の marker は open 前に読まれる |
| install の batch の前 | 旧 master の kill | E のまま、grant は未消費、同じ判定をやり直す |
| batch の後・メモリ更新の前 | 旧 master の kill | E'・cursor S の通常の follower として再開（H5 で `already`） |
| batch と `COPY_ID` ファイルの間 | 旧 master の kill | `copy_identity_consistent == false` → HOLD、alert |
| 追いつき中 | 旧 master・後継の kill | 通常の follower の再開。後継が再起動したら pin は marker から復帰 |
| fence の F1〜F4 の途中（§4.1） | 旧 master の kill | 応答していない。operator は H1 を受け取らないが fence 点の後なので V1' は送らない（R-NR1）。marker（`pending`）が残っても、process が生きていれば冪等な再 fence で完了。再起動後の `pending` は `broken`（人の承認）。abort なら `abortedAfterFence`（HOLD-A） |
| fence の F4（marker durable）と F5（応答）の間 | 旧 master の kill・応答の喪失 | marker は durable。再送の fence は marker の L を返す。marker 無しで応答した状態は作れない |
| confirm の後・install の前（§6.2） | 後継の kill・failover・latch の期限切れ・旧 master の停止 | install 前に期限を過ぎれば HOLD（無変更）。期限内に install して後で epoch が進めば `reswitch_after_install`（§6.2 の表、データ不変） |
| API 不通（grant 前〜HOLD） | operator / API | wait → HOLD `no_grant`（sticky、無変更、§8.2） |

「中間状態が見える」phase は無い（install は 1 回の synced batch）。

### 6.2 H4（後継の確認）から install までの再切替（線形化と、防げない場合の状態）

**問い**: 後継が確認 ok を返した後、旧 master の install より前に epoch が E'→E'' に進んだら何が起きるか。operator の「次の handover を待たせる」・
grant の revoke だけでは足りない（revoke が旧 master に届かない場合や、並行する failover は operator が止められない）。

**まず、install が主張することは、後の再切替で偽にならない**: install の batch が書くのは「このコピーは E' の履歴の cursor S の位置にある」
という内容の事実だけで、**E''に属するとは主張しない**（epoch := E'）。E'' が E' の継続（計画的な切替）でも failover でも、
旧 master の最初の `repl_sync_wal` は `epoch_mismatch` になり（§1.2、cursor は epoch の空間で比べる）、既存の規則で止まる。
E' の履歴が E'' で切り詰められても、コピーが「E'の S 以降を適用済み」という事実は E' の空間では真のまま。したがって再切替は**
データの食い違いを作らず**、問題は旧 master が **E' の遅れた follower として残り、継続できない**ことだけ。

**計画的な再切替は線形化して防ぐ（確認 latch）**:

1. 計画的な再切替（E'→E'')は、現 master（= 後継）の flared が V0 `prepare` / V1 `fence` を受け付けることで始まる。後継は
   `repl_left_confirm` を処理する**同じ排他ロックの中**で、(a) 記録が有効、(b) pin を確保、(c) **確認 latch**（`grant_id`、`nonce`、期限
   `confirm_ttl`、既定 30 秒）を取る。latch が有る間、後継の flared は新しい handover の `prepare` / `fence` を `left_confirm_busy` で拒否する
   （operator は intent を再試行するだけで、窓の中の処理ではない）。逆に、既に `prepare` / `fence` が進行中なら確認を拒否する（D16）。
   これで「確認」と「再切替の開始」は後継のロックの上で**全順序**になる。
2. latch は `repl_left_installed(grant_id)` で解く（旧 master が install の後に送る）。届かなければ期限で解ける。
   **Q-M の既定（ユーザー確認待ち）**: latch が新しい計画的な handover を止めるのは**最大 `confirm_ttl`（30 秒）まで**。期限が過ぎたら latch は解け、
   新しい handover は進む。その場合、旧 master の install は D17 `confirm_expired` で拒否され、旧 master は **HOLD-A**（旧コピー無変更）に落ちる。
   新しい handover を `confirm_ttl` を超えて待たせる経路は無い（operator は intent を再試行するだけ）。
3. 旧 master の install は latch の期限内に**開始**しなければならない: 期限は旧 master の**自分の単調時計**で、confirm の要求を送った時刻 +
   `confirm_ttl` − `install_margin`（既定 10 秒。fsync の停止の上限として段 0 で測る）。排他ロックの中で期限を再確認し、過ぎていたら
   install せず HOLD（D17 `confirm_expired`、旧コピー無変更）。旧 master の時計の起点は要求の送信時刻なので、後継の latch の開始より
   前（= 旧 master の期限は後継の期限以前）。よって期限内に始めた install は latch の中に収まる。
4. **残る隙間**: (i) 計画外の failover（後継が死に、operator が別の replica を promote）は latch で防げない、(ii) install の fsync が
   `install_margin` を超えて止まる。この 2 つは起きうる。そのときの状態は次のとおり。

**install の後に epoch が進んだときの状態（`reswitch_after_install`）**:

| 項目 | 状態 |
|---|---|
| コピーの内容 | ユーザーデータは install で**論理的に変わっていない**（物理ファイルは RocksDB の保守で書き換わりうる、§4.2.0）。変わったのは H5 の batch が書く metadata（`source_epoch := E'`、`reason := continued`、`master_id := M'`、`repl_last_lsn := S`、`rebuilt_from`、H5 の予約キー、copy_id の世代 +1）だけ。その後に追いつきで適用した E' の WAL があれば、それは E' の履歴の接頭辞（正しい） |
| コピーの意味 | **E' の履歴の位置 c にある、遅れた follower**（通常の replica が failover で取り残されたものと同じ）。E'' の履歴の位置は主張しない |
| 書き込み・master | 不可。role は Slave/Proxy のまま、promotion の候補にならない（epoch が現 master と違う）。HOLD の marker（`LEFT_FENCE` の `state = hold:reswitch_after_install`、DB の外）が残る |
| 以後 | 自動の継続・rebuild・discard はしない（§8.2）。E'' が E' の計画的な継続なら、通常の replica と同様に `prepare` されていない copy は継続の対象でなく、続けるには staged rebuild（人の承認、§8.2）か discard-before-copy（§11）。**E'' への再継続は初版の対象外**（Q-J）。**HOLD-B からの再継続は v1 では行わない**（Q-N の既定、ユーザー確認待ち）: 人が承認した rebuild（§8.2 (a)(b)）だけ |
| 「HOLD は旧コピー無変更」との整合 | §8.1: install **前**の HOLD は旧コピー全体が無変更。install **後**の HOLD は「HOLD 自体はデータも metadata も変えない」ことを保証し、コピーは install が作った E' の follower の状態のまま止まる。**不可逆点は install の batch**で、HOLD の定義をこの 2 つに分けた（不可逆点は動かさない。動かすと、後継の確認だけで旧コピーを書き換えることになり、安全の根拠を増やす） |

不可逆点を動かさない理由: install の前に旧コピーを書き換える（例: 確認の前に label を付ける）と、確認が拒否された場合の「無変更」を失う。
install の後でも内容は E' の接頭辞で真のままなので、HOLD-B で足りる。

---

## 7. 後継の WAL の pin（S+1 から、追いつくまで、owner と期限つき）

**番号の対応**: reviewer の「L+1 以降」は旧 master の sequence 空間の話。後継の WAL は E' の空間で、旧 master の cursor は
S（= L に対応する後継の位置、`caught_up` で確認済み）になる。したがって pin するのは**後継の S+1 以降**。

### 7.0 必須の依存（reviewer 指摘 5）

**`wal_pin` の owner 集合 + lease への拡張（§7.2）は、本機能の必須の依存**。任意の最適化でも、本機能の中で後から足す部分でも無い。

- 先に（別の PR / 段 1 として）入れ、既存の `wal_pin` 単体が全部通り、replica の pin の意味（S を越えたら解放）が変わらないことを
  段 0 の V7 と単体で縛る。**これが検証済みでなければ段 2 以降に進まない**。
- 依存が満たされない状態では、後継の seal が `left:<copy_id>` の owner を取れないので、記録は継続の印を持たない（v1 になる、D0 skip）。
  つまり owner が無ければ継続は**始まらない**（今の経路）。pin 無しで継続する経路は設計に無い。
- 後継の確認（H4）は pin の確保を条件にする（D16）。pin が失われた後に再合流を続ける経路も無い（§7.4）。
- Q-E（別 Issue か）は、**別の先行 PR として入れ、本 Issue はそれに依存する**で閉じる。

### 7.1 なぜ「いま WAL がある」では足りないか

probe の `NEXT base == S+1`（D15）は確認の時点のスナップショット。その後 `purge`（TTL 24 h・10 GiB の既定、free space の floor、
再起動時の archive の整理）が S+1 を消すと、旧 master は install の後に `lsn_purged` になる。確認と pin が別の操作だと
その間に purge が入りうる（TOCTOU）。だから **確認の中で pin を確保し、同じロックの中で検証する**。

### 7.2 既存の仕組みとその拡張

既存（`wal_pin.h`、`op_wal_pin`、`storage_rocksdb::wal_pin_set` / `wal_pin_tick`）:

- marker は `data_dir/WAL_PIN`（DB の外。open の前に読む）。`hid`・`seq`・`deadline_ms`・`requested_deadline_ms`。
- pin 中は WAL を archive に残し（TTL 10 年・サイズ上限なし、リサイクル無し）、`DisableFileDeletions` で保つ。
- release の条件: 全 prepared follower が S を越える、期限（`wal_pin_max_ms` で上限を切る）、free space が floor を下回る（CRITICAL）。
- **marker は 1 つ・owner は hid 1 つ**（別 hid は `refused:another_pin`）。読めない marker は fail closed。

後継の commit は、すでに prepared follower のために pin を取っている（`history_commit` の経路）。**拡張**:

| 拡張 | 内容 |
|---|---|
| owner の集合 | marker を `v2` に拡張し、owner ごとに `{kind, id, seq, lease_deadline_ms, cap_ms}` を持つ。`owner` は replica の `follower:<id>`（今の `v1` の pin と同じ意味）と旧 master の **`left:<copy_id>`**。**marker は旧 master の owner があるときだけ `v2` で書く**（replica だけの pin・印の無い窓は今の `v1` のまま、バイトも同じ）。**旧形式は 1 owner として読む**。全 owner が release か期限切れで初めて解放。**注意（段 0 の V7）**: 今の `seq` は保持の下限として**使われていない**（pin 中は archive の全ファイルが残る）。保持量は `w × T_pin` に加えて pin 時点で archive にあるもの。`seq` を保持の下限に使う最適化はしない（本設計の必須の依存を増やさない） |
| 取る時点 | 旧 master の owner は **successor の `history_commit` の中**で、**commit の batch の前**に取る（段 0 の V7: 今の `wal_pin_set` は commit の batch の前で、commit が失敗したら release する `:3746-3787`、`:3909`。設計の「seal の中」ではなく**この位置**に揃える）。`left:<copy_id>` は successor の owner と**同じ marker の書き込み 1 回**で取る（commit の batch の後に別 owner を足すと、その間に落ちたとき保護が無い）。これで旧 master が起動する前から S+1 は保持される。`left_copy_id` は seal の引数で既に渡るので、追加の往復は無い。commit 失敗時は両 owner を一緒に release |
| lease と hard cap（改訂 12） | **owner ごとに 2 つ**: (1) `lease_deadline_ms`（短い。更新で延びる）、(2) **`cap_ms`（絶対時刻。owner を取った時刻 + `left_pin_hard_cap_ms`。marker に書き、更新で延びない）**。初期の lease は `now + left_pin_lease_ms`、**更新**は「`min(now + left_pin_lease_ms, cap_ms)`」にだけ延ばせる（cap の後は延びない）。**更新できるのは** (a) 確認（H4）= grant（`grant_id`・`d2`・`copy_id` のエコー）に束縛された `repl_left_confirm`、(b) install の後の追いつきの間の `left_pin_renew <hid> <grant_id> <d2> <copy_id>`（旧 master の flared が lease の 1/3 ごとに送る）。**更新で縮められることはない**（lease は短くしない）。`left_pin_lease_ms`・`left_pin_hard_cap_ms` は §13.3 の**レビュー済みの定数**（候補: lease 30 分、hard cap = `left_rejoin_max_ms` の 6 h。V8・V11 の実測で確定。**実行時の knob も ini の経路も作らない**）。replica の pin の `wal_pin_max_ms`（120 秒）は**変えない** |
| 進捗の追従（**取り下げ**） | 改訂 11 までの「旧 master の cursor を source が見て owner の `seq` を進める」は**採らない**（段 0 の V14: peer protocol に認証が無く、`repl_sync_wal` に要求側の identity が wire に無いので owner を特定できず、偽の申告で pin を縮められる）。申告された cursor で pin を縮めも release もしない。**更新（延長）は偽の申告で受けても cap で止まる**（可用性の費用が disk の保持だけで、安全には効かない） |
| release | **operator の `wal_pin release <hid> <owner>`**（今と同じ。operator が stats の `caught_up`・全継続 replica が S を越えたことを見て出す）、または期限（lease か cap の早い方）、または free space の floor。flared は follower の進捗を見て release しない（今と同じ） |
| 失効 | lease の期限・**hard cap**・floor・marker の不整合で owner が消えたら、source は `pin_lost` を stats に出す。旧 master は次の fetch が `lsn_purged` になり HOLD（§8）。**黙って再利用はしない**。floor では**旧 master の owner を先に外す**（replica の pin を守る） |
| 別 owner の影響 | owner の追加は、replica の pin の意味（S を越えたら解放）を変えない。単体で縛る（既存の `wal_pin` 単体 `test_wal_pin_*` 9 件ほかが**変更なしで**全部通る。旧形式の marker の読み・書きを含む） |

**`wal_pin::decide()` の扱い（改訂 12、段 0 の V7）**: 今の `decide` は deadline が `now + wal_pin_max_ms × 2` より先のとき**信じない**（遠い未来の deadline で WAL を永久に保持する事故を避ける）。この規則は**owner の種類ごとに自分の上限で**適用する:

| owner | `decide` が信じる範囲 | 信じないとき |
|---|---|---|
| replica（`follower:*`、`v1`） | **今のまま**: `deadline ≤ now + 2 × wal_pin_max_ms`（= 240 秒） | 今と同じ（期限切れ扱い。`v1` の挙動を一切変えない） |
| 旧 master（`left:*`、`v2`） | `lease_deadline_ms ≤ now + 2 × left_pin_lease_ms` かつ `cap_ms − created_ms ≤ left_pin_hard_cap_ms`（marker が定数より長い cap を**主張できない**）。有効期限は `min(lease_deadline_ms, cap_ms)` | **その owner だけ**を無効（期限切れ）として扱う（他の owner と marker 全体には影響しない）。marker 全体の parse 失敗は今と同じ `invalid`（全 WAL を保持して開く = fail closed。承認つきの `release_invalid`） |

`decide` は owner ごとの純関数に分け（入力: owner・`now`・定数）、cutter で縛る: replica の既存の全ケースが同じ結果、`left:*` の lease 超過・cap 超過・cap の主張が定数より長い・wall-clock の跳び（`now` が戻る・進む）。**時計の跳びは pin を早く外す方向にも長く保つ方向にも働きうるが、どちらも安全には効かない**（pin が外れれば `lsn_purged` → HOLD、長く保てば disk の費用が cap まで。cap は絶対時刻で、`now` が戻っても `cap_ms − created_ms` の検査が長い主張を拒否する）。**旧 flared が `v2` を読むと `invalid`（全 WAL を保持）**: ロールバック時は承認つきの `release_invalid` が要る（安全側。手順に書く）。

### 7.3 確認の順序（TOCTOU を閉じる）

`repl_left_confirm` は後継の WAL のロック（`_mutex_wal_pin` と whole lock の読み）の中で:
(1) 記録 H2 が今も有効、(2) owner `left:<copy_id>` が valid で `seq <= S`、(3) S+1 の batch が実在（`NEXT base == S+1`）、
(4) lease を延長して marker を fsync、をこの順に行い、全部通ったときだけ ok を返す。ok を返した時点で S+1 は pin されており、
以後の purge は pin が解けるまで S+1 を消せない。

### 7.4 追いつけないとき（pin の期間内に終わらない）

§12 で数値を扱う。規則:

1. 進捗が正（cursor が前進し、推定の完了時刻が pin の上限以内）なら lease を延ばし続ける（§7.2 の更新。**`left_pin_hard_cap_ms` の総上限まで**。replica の `wal_pin_max_ms` ではない）。
2. 推定が上限を超える、または進捗が無いときは、**install の前なら** confirm を拒否して HOLD（`catchup_infeasible`）。
   install の後なら、追いつけない見込みを alert にして、上限まで続ける。
3. HOLD になった旧 master の owner は lease の期限まで保たれ、その後に解かれる（HOLD の間 WAL を永久に pin しない。保持量の上限は `left_pin_hard_cap_ms` × w + pin 時点の archive）。上限・floor で pin が失われたら `lsn_purged` → HOLD。旧コピー（E' の途中の位置）は残るが、書き込み可能にはならない。
   後に残る選択肢は今の staged rebuild（§11）か、operator の判断（§8）。

---

## 8. HOLD（安全が崩れたときの状態）と alert

### 8.1 HOLD の定義（install の前と後で分ける）

HOLD は再合流を中止し、旧 master を **master / 書き込み可能にしない**（role は Slave/Proxy のまま、user write 拒否）状態。
状態は DB の外の marker（`LEFT_FENCE` の `state = hold:<reason>`）に持ち、HOLD 自体は DB に何も書かない。**sticky**（再起動を跨ぎ、自動では解けない）。
「旧コピーを変えない」の意味は、HOLD に入った時点で次の 2 つに分かれる（reviewer 指摘 2）:

| 種類 | いつ | コピーの状態 |
|---|---|---|
| **HOLD-A（install 前）** | 決定表 D1〜D17 の HOLD、確認の拒否、期限切れ、no_grant | **旧コピー全体の**論理状態が変わらない**（内容・label・epoch・cursor・copy_id。§4.2.0 の LS。RocksDB 内部の物理の書き換えは除く）。flared 起点の DB への書き込みはゼロ（§4 の write suppression） |
| **HOLD-B（install 後）** | `reswitch_after_install`、`pin_lost` / `lsn_purged`（install 後の追いつき中） | **ユーザーデータは HOLD で変わらない**。コピーは H5 の batch が作った **E' の遅れた follower** の状態（metadata は H5 が書いたもの、追いつきで適用した E' の WAL があればそれも）。HOLD はそれ以上書かない。E'' の位置は主張しない（§6.2） |

どちらも、master にならず、書き込めず、自動で捨てられない。不可逆点は install の batch だけ。

次の契機で HOLD になる:

| 契機 | reason 例 |
|---|---|
| 証拠の不一致（hid・copy_id・master_id・incarnation・`d01` / `d2` / `dg`・partition）、marker 無し | identity_mismatch / other_window / chain_broken / no_left_fence |
| lease / epoch の変化（operator の世代、`map_version`、後継の epoch、grant の失効、確認 latch の期限） | grant_mismatch / confirm_refused:epoch_changed / confirm_expired |
| WAL の gap / purge（`NEXT` ≠ S+1、pin の失効、`lsn_purged`） | wal_gap / pin_lost / purged |
| 起動中の再切替（同じ partition で E'→E'' が進んだ） | re_switched（HOLD-A）/ reswitch_after_install（HOLD-B） |
| `latest ≠ L`（厳密）、ユーザーキーの接尾 | behind_old_last / ahead_of_fence / write_after_fence |
| `copy_identity_consistent` が偽 | copy_identity_inconsistent |
| operator / API の不通で grant が来ない（§8.2） | no_grant |

### 8.2 operator / API の不通と HOLD の解除（自動の再合流・discard は無い）

1. **不通は grant が無いこと**として現れる（D10）。`left_grant_wait_ms` を超えたら HOLD-A（`no_grant`）。**旧コピーは無変更**。
2. **HOLD の後に grant が届いても flared は無視する**（sticky）。API が復旧したから自動で続ける、という経路は無い。
3. HOLD は自動では解けない。解除は次のどれかを**人が承認**したときだけ。**承認は既存の `FlareCopyDiscardApproval` と同じ型**（UID 束縛、期限つき、
   1 回限り。承認の対象は旧コピーの copy_id・pod UID・hid・HOLD の reason に束縛）。HOLD の間は alert を出し続け、**自動の解除はしない**
   （**Q-B の既定、ユーザー確認待ち**）。HOLD-B からは (a)(b) だけ（(c) は HOLD-A かつ証拠が有効なときだけ、Q-N）:
   (a) 旧コピーを retained にして staged rebuild、(b) discard-before-copy（§11、旧コピーを捨てる、§11 の条件を満たすとき）、
   (c) 証拠が今も有効なら、新しい grant で再合流をやり直す（`left_rejoin_max_ms` 内）。
4. **自動の staged rebuild はしない**（改訂 2 の `hold_to_rebuild_ms` 24 h を削除）。operator は HOLD を status と alert に出し続ける。
   冗長度は 1 つ減ったままになる（operator の status に出す）。自動で進めるのは「旧コピーを使わないだけで済む」ことが証拠で確定している
   場合の提案までで、実行は人の承認。理由: 不通や一時の不整合を理由に旧コピーを作り直し・破棄へ流すと、調査の根拠が消え、
   300 GB・10 倍負荷の rebuild が収束しないおそれ（§12）まで勝手に引き受けることになる。
5. HOLD のコピーは決して master の候補にならない（operator の分類で forbidden）。一時的な観測不足（`unobservable` / `next_unknown`）は
   wait であって HOLD ではない。

**alert**: metric `flare_left_rejoin_hold{reason}`、operator の Event `FlareOldMasterHold`（reason・hid・`d2`）、
`write_after_fence` は CRITICAL（ACK 済み書き込みの損失の疑い）。HOLD の間、partition の冗長度は 1 つ減っている
ことを operator が status に出す。

---

## 9. ケース別の扱い

| ケース | 扱い |
|---|---|
| **fence の後に旧 master が書いた**（あってはならない） | D12 で検出（`latest ≠ L`、ユーザーキー）→ HOLD + CRITICAL。F1 の gate が内部の書き込みも止め、L は gate の後に読む（§4.1）。reaper の 1 chunk などが gate の外に残らないことを段 0 で測る（V2）。見つかれば順序を直す（§4.3）。**例外で許さない** |
| **L の不一致** | 旧 master の latest < L（電源断で非同期書き込みの末尾を失う）、L が batch の境界でない、後継の `caught_up` が偽 → すべて HOLD。process の kill では page cache が残るので latest は変わらない |
| **同じ sequence の別コピー** | D8（copy_id が先に判定される）→ HOLD。PVC の作り直し・restore・stage・swap・reset は copy_id が回転済み |
| **後継の WAL が S+1 を失った** | 載せ替え前は D15 / D16 で HOLD、載せ替え後は pin の失効 → `lsn_purged` → HOLD（§7、§8） |
| **旧 master の停止中に落ちた** | 窓の最中（V1〜V2）は既存の takeover の規則（`recover`）。V2 の後の clean 停止は §4.3（`LEFT_FENCE` により DB へ書かない）。kill -9 後も `latest == L` でなければ HOLD（例外なし） |
| **marker が無い・読めないまま再起動した** | 継続しない（D9 `no_left_fence` / `left_guard_broken`）。**書き込みと promotion は flared の `left_guard` が拒否**（open・role の適用・map の適用・書き込みの関所、§4.2）。role や operator の分類には依存しない。解除は完了した install か人が承認した discard / rebuild だけ。marker 無しの応答は F5 の順序で作らない（§4.1） |
| **再合流の前にもう一度切替が起きた** | 後継の記録が E'→E'' に上書き → D5 `re_switched` → HOLD-A（旧コピー無変更）。grant は intent の CAS で `revoked`（ただし安全の根拠にしない）。operator の待機は防止の補助。複数 hop の継続は初版は対象外 |
| **H4 の後・install の前の再切替** | 計画的なもの: 後継の確認 latch が新しい handover の fence を拒否（§6.2）。計画外の failover: install 前に期限切れ・epoch 変化を見れば HOLD-A、見なければ次の行 |
| **install の後に再切替** | 旧 master は E' の follower のまま `epoch_mismatch` → **HOLD-B**（`reswitch_after_install`）。データは不変、E' の遅れた follower、書き込み可能にはならない（§6.2、§8.1） |
| **operator / API の不通** | grant 無し → wait → HOLD-A（`no_grant`、sticky、無変更）。自動の再合流・rebuild・discard なし（§8.2） |
| **後継が commit 後に落ちた・再起動した** | 記録と pin の marker は永続。epoch が変わらない限り有効。failover で別の master が立てば D5 で HOLD |
| **後継が commit する前に旧 master が座った** | master の epoch が E のまま（D2 通常の follow）、または識別が読めず wait。上限を超えれば今の経路 |
| **legacy（窓なし）の切替** | v1 の記録 → D6 skip（今と同じ）。初版は窓の記録だけ（§14 Q-C） |
| **tmpfs**（pod を消すとコピーが無い） | 空のコピー → 対象外（今と同じ）。コンテナの再起動だけなら残るので再合流できる（§14 Q-D） |
| **同じ PVC で pod を作り直す（rolling）** | 主な対象。pod UID・boot_id・IP は変わるが、copy_id・incarnation・`LEFT_FENCE` は残る。判定は copy_id と `latest == L` で、pod の同一性には依存しない |
| **PVC が作り直された・別のコピー** | 空、または copy_id / incarnation が違う → D8（HOLD または空なら skip） |
| **replica が欠損している**（Active な slave が足りない） | 再合流の判定には影響しない（旧コピーは冗長度を増やす）。HOLD の解除は人の承認（§8.2）で、discard-before-copy は Active な slave 2 つ以上が必要（§11）。足りなければ HOLD のまま alert、**discard しない** |
| **abort（fence の後）で旧 master が master に戻る** | **戻らない**（改訂 11）。継続の印のある窓が fence 点の後に abort しても、operator は V1' も release も送らず、flared は `fenced` の間 Master の role・自分を master にする map（V1' 型を含む）・release 型の命令を拒否する（R-NR2、時計を使わない）。旧コピーは fenced のまま（HOLD-A）、master は fresh window か failover が決め、旧コピーは fenced install か人の承認の rebuild だけで戻る（§4.2.1b.2 の R-NR3・R-NR6）。**印の無い窓の rollback（V1'）は今のまま** |
| **fence の前に窓が終わった** | 旧 master は fence されておらず Master のまま。P0 済みなら `left_pending_cancel` が記録だけを戻す（権限に関与しない。fence と排他ロックで全順序、§4.2.2 の 3） |
| **旧 master が rejoin 中に再起動** | install の前なら同じ判定をやり直す。後なら通常の follower（H5 で `already`） |
| **staged rebuild が既に始まっている** | D1 で再合流しない（skip）。再合流が HOLD になった後の rebuild は §8 の規則 |

---

## 10. 安全性の論証（要約）

- **Q1 内容の一致**: §2 の命題（P-a〜P-d）を、証拠鎖（§3）と `latest == L`（§4、P-a・P-b）、後継の `caught_up`（P-c）、
  pin と `NEXT`（P-d）で満たす。copy_id が、命題の「このコピー」を特定する（改訂 1 の弱点）。
- **Q2 ACK の損失 0**: L 以下の ACK は後継と旧 master の両方にあり、S より後は pin された後継の WAL から取る。
  旧 master に独自の書き込みがあれば `latest ≠ L` で HOLD。失敗の行き先は HOLD で、旧コピーは最後の手段として残る。
- **Q3 履歴は 1 本**: install の後、旧 master は E' の follower。E の古い stream の group は stale として落ちる。
- **Q4 fenced**: install は grant（現世代・map_version・1 回限り）+ 後継の確認（latch で計画的な再切替と線形化、§6.2）+ 自己検査の 3 者。
  operator の世代交代、再切替、grant の失効は HOLD。fence の marker は応答の前に durable（§4.1）。
- **Q5 原子性**: install は 1 回の synced batch + ロックの中の再確認。ファイルとの間の落ち方は identity 不整合で HOLD。
- **Q6 fail closed**: 決定表のどの行も「何も書かない」か「書く前に止める」。HOLD は旧 master を書き込み可能にしない。marker が無い・読めない再起動も、
  継続しない・書き込めない・master にならない（**flared 自身の INV-LG**、§4.2）。install 後の HOLD も、データ不変の E' の遅れた follower（§8.1）。
- **Q7 新しい権限が無い**: master を作らず map も変えない。**fence の後に旧 master を Master に戻す経路も無い**（改訂 11、R-NR）。昇格・割り当ての規則は不変。operator の grant は再合流の許可で、
  master の許可ではない。

**守らないもの**: 旧 master の「replica だけが持つ補助状態」とのずれ（確認 V5）、再合流の後の通常の replica の障害、複数 hop。

---

## 11. 代替: discard-before-copy（継続が使えないときの経路）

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
4. 再合流が対象外（skip）、または HOLD の人の承認（§8.2）に達した後であること。**継続できるなら捨てない**。
5. 実行は人の承認（§8.2）か、既存の `RedundantCopy` の grant の規則のまま。本書は自動の discard を新しく足さない。容量が足りるなら
   旧コピーを残す方が安全（retained）。

効果: ディスクのピークは 1 コピー + staging の増分（旧コピー分が要らない）。時間は変わらない。
起動時の全 key 走査（47 GB で約 10 分、300 GB で約 60 分）は、捨てると決まっているコピーには不要だが、flared は
open する前に捨てるかどうかを知らない。省くには、operator が旧 master が Proxy で動いている間（pod を消す前）に
discard を指示する順序にする（今の parked staged rebuild の grant は起動後）。これは本書の範囲外（別 Issue）。

位置づけ: **継続（本命）が使えないとき**（対象外・HOLD の解除・WAL が purge された）の経路。継続が既定で有効になっても残す。
HOLD の解除で discard を選ぶ承認（§8.2）は、この条件（Active な slave が 2 つ以上）を満たすときだけ有効。

---

## 12. 規模の評価（47 GB / 300 GB、10 倍負荷）

作り直しの数値は本番の実測（1 コピー 47 GB、13〜30 分、ディスク 2 倍、約 26〜60 MB/s）をデータ量に比例して伸ばした見積り。
継続の数値は設計上の見積りで**未実測**（段 0・4 で測る）。書き込み量 r（mon の現在の WAL 量）は**このリポジトリでは未測定**
なので、下は説明用の仮の値（実測ではない）。段 0 で mon-prod の WAL 量（`rocksdb_wal_*`、archive の増加）を測って埋める。

### 12.1 基本（47 GB と 300 GB）

| 項目 | 47 GB | 300 GB | 備考 |
|---|---|---|---|
| 今の staged rebuild の時間 | 13〜30 分（実測） | 約 1.4〜3.2 時間 | コピー中の書き込みを WAL で追う量が負荷に比例し、**収束しないおそれ** |
| 今のディスクのピーク | 約 93 GB（実測） | 約 600 GB 以上 | 旧コピーを残すため 2 倍 |
| 継続の判定 | 1 秒未満（probe + 確認 + 1 回の fsync） | 同じ | データ量によらない |
| 継続の catch-up | 停止中の WAL の再生 | 同じ | 書き込み量 × 停止時間（§12.2） |
| 継続のディスクのピーク | 1 コピー + pin した WAL | 同じ | staging なし |
| 起動時の走査 | クリーン停止で約 1 分（見積り） | 約 7〜8 分（見積り） | 継続も作り直しも払う。別 Issue |

### 12.2 pin の期間 × 10 倍の書き込み = 必要な WAL の保持量

保持量 = w × T_pin（w: 書き込み量 MB/s、T_pin: 旧 master の pin が必要な時間）。
T_pin = 旧 master の停止・再起動（pod 再作成 + 300 GB の起動走査で約 10 分）+ 判定・確認（数秒〜数分、grant 待ちを含め
上限 5〜10 分）+ catch-up（backlog / (A − w)）。A は旧 master の WAL 適用速度（未測定）。**A ≤ w なら追いつかない**。

仮の値の表（w = mon の r × 10 のとき。r を 1 / 5 / 10 MB/s と仮定）:

| 10 倍の w | T_pin 15 分 | T_pin 30 分 | T_pin 1 時間 |
|---|---|---|---|
| 10 MB/s（r = 1） | 9 GB | 18 GB | 36 GB |
| 50 MB/s（r = 5） | 45 GB | 90 GB | 180 GB |
| 100 MB/s（r = 10） | 90 GB | 180 GB | 360 GB |

比較: 作り直し（300 GB・1.4〜3.2 時間 = 5,000〜11,500 秒）の backlog は同じ w で、10 MB/s なら 50〜115 GB、
100 MB/s なら 0.5〜1.1 TB。**継続の保持量は作り直しの約 1/5〜1/10**（停止時間が短いほど差が広がる）。

catch-up の収束条件と時間（説明用）: backlog = w × T_down、T_catch = backlog / (A − w)。例: w = 50 MB/s、T_down = 10 分、
A = 150 MB/s なら backlog 30 GB、T_catch = 5 分、T_pin ≒ 20 分。A = 60 MB/s なら T_catch = 50 分で、T_pin は 1 時間を超える。

### 12.3 設計への含意

1. **pin の上限と容量**: 保持は WAL の archive に載る（pin 中は上限なし）。必要容量 ≈ w × T_pin。10 倍負荷では
   数十〜百 GB 級になりうるので、(a) **旧 master の owner の `left_pin_hard_cap_ms` と `left_pin_lease_ms`（§7.2。改訂 12）を T_pin の見積りに合わせる**（V8 の実測で確定する §13.3 の定数。**`wal_pin_max_ms` は 120 秒の定数で replica の pin 用のままで、上げない**。上げると全ての pin が長くなり、`decide` の 2 倍の信頼上限も動く）、
   (b) 既存の free space floor（CRITICAL で pin を解放）を**旧 master の owner だけ先に外す**優先度にする
   （replica の pin を守る）、(c) 開始前の admission: 後継の空き容量が `w × T_pin_est` に足りない、または `w × left_pin_hard_cap_ms` が記録された `max_pin_bytes` を超える、
   または測定した A が `A_min` 未満なら confirm を拒否して HOLD（`catchup_infeasible`）。これらの数値は §13.3 の上限で、
   **承認済みの定数を含むリリースまで operator は継続の印も grant も出さない**（§13.3）。300 GB・10 倍負荷の保持量は §12.2 の表（仮値）を段 0 の実測で置き換えてから決める。
2. **pin の間の負荷**: 旧 master が追いつくまで、後継は pin した WAL の読み出しを提供する（追加の read 負荷）。他の replica の
   pin と重なるので、owner の最小 seq が同じ範囲なら追加の保持は無い（owner の集合で同じ WAL を共有する）。
3. **pin 内に追いつけないとき**（§7.4。HOLD の解除に自動の rebuild は無く、人の承認、§8.2）: (i) 進捗があれば lease を総上限まで延長、(ii) 推定が上限を超える見込みなら install の前に HOLD、
   (iii) 失効したら `lsn_purged` → HOLD、旧コピーは残るが書き込み可能にしない。その後の選択肢は staged rebuild だが、
   **300 GB・10 倍負荷の staged rebuild 自体が収束しないおそれがある**（コピー時間 1.4〜3.2 時間 × 10 倍の w の backlog）。
   よって追いつけない場合の本命は「pin の上限を大きく取る / 停止時間を短くする（clean 停止の短縮、起動走査の短縮）/
   一時的に負荷の少ない時間帯に切替を寄せる」運用で、rebuild は最後の手段。これは §14 Q-F で reviewer・ユーザーに確認する。
4. **fence の marker の fsync**（§4.1）は窓の中で 1 回増えるが、データ量によらない（300 GB でも同じ。段 0 の V9 で測る）。
5. **起動時の走査**（300 GB で約 7〜8 分、kill 後は長い）が T_down の主成分。別 Issue（起動時の走査）の改善が、pin の保持量に直接効く。

---

## 13. 実装の段階とテスト

各段は独立にマージでき、**どの段にも挙動のフラグは無い**。operator が継続の印と grant を出さない限り（§13.3）挙動は今のまま。

### 13.1 段

**段 0: 前提の確認と実測（挙動は変えない）**

結果（コードで確認できた V1・V3〜V7・V10・V12〜V14・V16・V17 と、実測が要る V8・V9・V11・V18 の計画）: `docs/old-master-continuation-stage0.md`。**V12（許可表の `incarnation'` / `master_id'`）と V7（`wal_pin_max_ms` が 120 秒の定数）は設計の改訂が要る。**

**改訂 12 での反映（段 0 のコード検証の完了）**: V12 → §3.1.2・§3.4・§5 D7。V7 → §7.2・§12.3・§13.3。V10・V17 → §4.1 F1・§4.2.3 の ③④・§4.2.1b.1。V13 → §4.2.1a。V6 → §3.3（G1 は段 1）。V1・V4 → §4.1 F1・§4.3・§4.2.3 の「必須: 読み側」。V3・V5・V14・V16 は設計の変更なし。

**実測が要る V8・V9・V11・V18 は未了で、測定計画は `docs/old-master-continuation-stage0.md` の「実測が必要なもの（計画）」に置いた（本書では繰り返さず参照する）**: V8（mon-prod の WAL 量 r・適用速度 A・T_down。本番で read-only に coder が測る。§12 の表と §13.3 の `max_pin_bytes`・`A_min`・**`left_pin_lease_ms`・`left_pin_hard_cap_ms`** の根拠）、V9（fence の F1〜F5・marker の fsync の遅延。kind と本番相当の PVC。窓の予算に収まるか）、V11（`install_margin`・`confirm_ttl`・`left_grant_wait_ms`。V9 のツールを I/O 遅延の下で回す）、V18（fence 後の abort の可用性の費用 R-NR6。基準値は今の rollback、P6 の guard 込みは段 4 の E2E）。**結果は reviewer のレビューとユーザーの承認の対象で、承認前は §13.3 の定数表が「未承認」のまま = 有効化されない**。段 1 の実装はこれらの実測を待たずに進めてよい（定数は placeholder の `reviewed = false`）。

- V1: 旧 master の起動・clean 停止が書くキーの全列挙（予約キー含む）。§4 の write suppression が可能か、保留できない書き込みの一覧。
- V2: V1（fence）の後の旧 master に入る書き込み（reaper の chunk 等）の頻度。
- V3: `(L, latest]` を読む関数 `wal_tail_only_reserved(L)`、L が batch の境界かを返す関数（cutter）。
- V4: 窓の E2E で旧 master の `latest_sequence_number` が L のままか。
- V5: master として作られたコピーを E' の replica として扱えるか（meta CF の label 行、tombstone、耐久カウンタ）。
- **V6（新）**: `new_copy_identity` / `bump_copy_generation` の呼び出し元を全部列挙し、内容を別の系列に差し替える経路で copy_id が
  回転しないものが無いことを単体試験で縛る。DB のキーと `COPY_ID` ファイルの間の落ち方。
- **V7（新）**: `wal_pin` の owner 拡張（§7.0 の**必須の依存**）の影響範囲（replica の既存 pin、`release_invalid`、open 前の読み、floor の release）。
- **V8（新）**: mon-prod の実際の WAL 量（r）、WAL 適用速度 A、停止時間 T_down の実測。§12 の表を実測で置き換える。**§13.3 の上限の根拠**。
- **V9（新）**: fence の F1〜F5（§4.1）の遅延、特に marker の fsync（rename + ディレクトリ、固定領域 + fdatasync の両方）が窓の予算に収まるか。
- **V10（格下げ）**: §4.2 の INV-LG の網羅の確認。master の役割を受ける・user key を書く経路が `left_guard_check()` の 4 か所（open・role・map・書き込みの関所）以外に無いことの列挙。見つかれば検査を足す（**保護は V10 の結果に依存しない**）。
- **V12（新）**: `history_commit` の実際の書き込み（master_id・incarnation・copy_id の世代）を、§3.1.2 の許可表と突き合わせる。
- **V13（新）**: (1) `__flare_repl_copy_state` の書き方（role / fence / install / `left_pending_cancel` の**全遷移が同じ batch**であること、role を DB の外にも持つ経路の列挙と、記録の後に書く順序、`is_reserved_key` への追加、stream / snapshot の対象外）、(2) **予約キー・DB を消せる経路の全列挙**（`flush_all`、DeleteRange、CF の drop、restore、snapshot / reseed / DB swap）と、各経路が記録を保護する・copy_id を回転すること、(3) `paranoid_checks` / `verify_checksums` で破損が Corruption になること、(4) §4.2.3 O1 の RocksDB recovery と**自動 flush / compaction が sequence を進めない**こと（§4.2.0 の LS の前提）、O0〜O4 の間に flared が DB へ書く経路が無いこと、(5) role / map の適用が書く永続状態の全列挙（§4.2.0）、(6) `seq_before` / `n_ops` が gate の内側で確定すること。**記録を遷移と同じ batch に置けない遷移が見つかったら出荷しない**（§4.2.1a）。
- **V14（新）**: peer protocol に認証が無いことの最終確認（`repl_continuation` / `repl_sync_wal` / snapshot の各経路。§4.2.1 の根拠のファイルを実装の時点で再確認する）。認証が見つかった場合も G3 は判定に使わず、別の改訂で扱う。
- **V15（新）**: 有効化の前（reader 版の前）に、operator が全 partition の全コピーについて、有効な `__flare_repl_copy_state`（digest・copy_id・seq 束縛が整合）を持つことを一覧で確認できること。記録の無いコピーが 1 つでも残れば有効化しない（§4.2.1a の移行）。
- **V16（新、改訂 8）**: §4.2.1b.1 の表（再起動した旧 master に今の flared が何をするか）を、実際の flared のログ・stats で再確認する: index 不通で起動しないこと、最初の map（version 0）の受理、boot shift で `promotion_forbidden` と binding だけを見て新 epoch を発行すること、古い map・誤った Master 割り当てで今は書き込み可能になること（P7 の根拠の実測）。
- **V17（新、改訂 11。改訂 9・10 の時計・世代の項目を置換）**: (1) operator の V1' の送信経路を全部列挙する（`runHandovers` の `.send` の唯一の関所、`handover-window-operator.md` の送信元の表の各経路、takeover の `recover`）。**印のある窓の fence 点の後に V1'・release が送られない**ことを、その 1 点の guard で保証できること（R-NR3）。(2) flared の Master の適用経路（role の割り当て・`promote`・map で自分が master・V1' 型の tagged map・管理用の経路）を全部列挙し、`fence_started` / marker `fenced` の間はどれも拒否できること（R-NR2。`left_guard_check()` の 4 か所に足す）。(3) F1 で `fence_started` を立てること、F1 が P0 の記録（同じ hid の `left_pending`）を要すること（`refused:no_p0`）、`left_pending_cancel` が同じ排他ロックの区間にあり fence と全順序になること。(4) fenced な旧 master が fence_report で同じ L を返し続けること、後継の catch-up の WAL の source として機能し続けること、fresh window（re-handover）が fence 済みの旧 master の上でそのまま成立すること（V1 の map version・`g` の扱い）。成立しないなら R-NR3 の (iv-a) は使えず、(iv-b)（halt → failover）だけになる。(5) **安全の判定に時計・lease・nonce・世代の期限を使う経路が設計にも実装にも無いこと**（コードの grep と、全時計の停止・跳びを注入した E2E）。
- **V18（新、改訂 11）**: fence 後の abort の可用性の費用の実測（R-NR6）: (1) 窓の abort（rollback の各経路）の頻度（E2E と本番の既存の Event / 台帳から。このリポジトリでは未測定）、(2) 今の rollback（discard 確認 → V1' → 全 pod、`rollbackPublishMs` = 5 s 以内）と、fresh window（discard 確認 → re-open → fence_report → seal → V2）の、partition の書き込み不可の時間の差、(3) fresh window が成立しない（候補が ready でない）割合と、failover の完了までの時間、(4) 旧コピーの rebuild の量と時間（§12 の表の実測）。結果は有効化の承認（§13.3）の材料。
- **V11（新）**: `install_margin`（§6.2）の根拠となる fsync の停止の上限、`confirm_ttl`、`left_grant_wait_ms`。

**段 1: flared — 後継の記録 v2、`LEFT_FENCE`、pin の owner（§7.0: 必須の依存。先に入れて検証する）、digest の正準符号化**（外部に見える変更は追加項目のみ）

- 記録 v2（§3.4）、seal の引数に `left_copy_id` と H1 の digest、commit の中での `left:<copy_id>` owner。
- `LEFT_FENCE` marker（fence 応答の前に durable、§4.1）、P0 の予約キー `__flare_repl_left_pending`、**`left_guard`（INV-LG、§4.2: open・role の適用・map の適用・書き込みの関所の 4 か所の `left_guard_check()`）**、その間の DB 書き込みの保留（§4.3）、gate、`left_pending_cancel`（fence 前の取消だけ）、**fence 後の Master 拒否（R-NR2）**。正準符号化と golden ベクトル（§3.1.1）。pin の marker の owners 拡張（互換: 旧形式の marker は 1 owner として読む）。
- **段 1 で閉じる段 0 の指摘（改訂 12）**: (1) **G1**（`_emergency_reopen_empty` が identity を作らない、§3.3）。(2) **書き込みの関所を storage 層の 1 つのフラグ + drain で作り**（§4.2.3 の ④）、`_db` への直接の書き込み呼び出しが残らないことを cutter で縛る。(3) map の関所を `_reconstruct_node` の入口と `op_node_sync` に置く（tag なし・V1' 型を含む、③）。(4) local read の拒否（lazy expiry）。(5) swap の restore batch・switch の batch の `copy_state` 書き直しと `left_*` の delete、copy_id を変える全経路の `copy_state` 同居、予約キーの棚卸し cutter（§4.2.1a）。(6) pin の owner 拡張（`v2` marker、owner ごとの lease・hard cap、`decide` の owner ごとの分割、§7.2）。(7) 記録 v2 の `partition` ほか（§3.4）と許可表（§3.1.2。**実際の `history_commit` の出力から作った記録が通ることを肯定の試験で縛る**）。
- cutter: v1・v2 の往復、旧 standby の動作が不変、owner 拡張の既存単体の全通過、`LEFT_FENCE` の書き込み保留、`left_guard` の全組合せ（証拠 G1〜G4 × marker の状態 × 4 か所の検査、§13.2 の `…-left-guard-*`）、R-D（§3.1.2）の項目ごとの不一致。

**段 2: flared — 再合流（フラグなし。印と grant が無ければ今の経路）**

- `decide_left_copy`（純関数、D0〜D18 の各行 + 全組合せ）、`left_copy_rejoin`、`repl_left_confirm`（確認 latch、§6.2）、`repl_left_installed`、`left_rejoin_grant`、`_try_left_copy_rejoin`、
  stats、metric、予約キー。
- cutter: 決定表の全行、`continue` は全条件が揃う 1 通りだけ、同じ sequence・別 copy_id、世代つき copy_id の再利用拒否、
  install の原子性（`FLARE_TEST_REJOIN_CRASH_AT=before-write|after-write|after-memory|between-db-and-file`）、
  ロックの中の再確認の seam、冪等、印が無いとき今の経路と同一（回帰）。

**段 3: operator**

- 台帳 `leftCopy`（JSON・CRD schema・読み戻し。`state` に `abortedAfterFence` を足す）、grant の発行・失効・世代の再確認、次の handover の待機、Event / metric、
  `PromotionEvidence` の `continuedFor`、HOLD の forbidden 分類（**`leftCopy.state ∈ {fenced, abortedAfterFence}` の旧 master を昇格の候補にしない**）、§13.3 の定数表の読み込みと検証（未承認・部分的・不正な定数は印も grant も出さない。実行時の設定の経路は無い）。Lean 単体と、既存の窓・replica の継続の単体の回帰。
- **V1' の guard（R-NR3）**: `runHandovers` の V1' の唯一の関所に、「印のある窓で fence 点（V1 intent の記録）の後なら V1' を送らず、`rollingBack` を `abortedAfterFence` + re-handover / halt に変える」を足す。印の無い窓・legacy・窓の前の abort は今のコードパスのまま（回帰の単体で縛る）。

**段 4: kind の E2E**（§13.2）

**段 5: 有効化と運用**

- 定数（§13.3）を承認・出荷する前に段 4 を全部通し、本番相当の負荷（10 倍相当を含む）で `hold` / `skip` の割合・T_pin・保持量を測る。
- **状態記録の 2 段（§4.2.1a の移行）**: writer 版（記録を書くだけ・強制なし）を先に出し、V15（全 partition の全コピーが有効な記録を持つ一覧確認）が通るまで reader（強制）版と有効化に進まない。
- ロールアウト順: flared 先行（v2 の追加と pin の owner は無害）→ operator → 承認済みの定数を含むリリース（= 有効化）。混在の期間も、印の無い窓（v1）は skip で安全。
- alert: `write_after_fence`（即時）、HOLD の継続、`catchup_infeasible`、pin の保持量。

### 13.2 E2E 一覧（kind、failure injection 込み）

共通の検査: クライアントのエラー 0、ACK 済みの欠落 0、いつでも master が 1 つ以下、旧 master と後継の全 key・値・期限の一致、
`rocksdb_staged_switched` と `snapshot_bootstrap` が増えない（継続の suite）、旧 master の data dir のピークが切替前の 1.1 倍以下、
HOLD の suite は旧コピーが無変更（内容・copy_id）で書き込み不可、再合流の時間と Active までの時間を記録。

| suite | 内容 | 期待 |
|---|---|---|
| `…-pvc` | 窓の切替 → 旧 master の pod を同じ PVC で作り直し。書き込みを流し続ける | `continued`、作り直しなし |
| `…-boundary-writes` | 負荷下で、V1 の直前・直後・V2 の直前・直後・seal の前後に書き込みを集中 | L の前後の ACK が後継と旧 master の両方にあり、欠落 0、`latest == L` |
| `…-l-minus-1` / `…-l-plus-1` | 旧 master の WAL の末尾を 1 つ削る（latest = L−1）／ユーザーキーを 1 つ足す（latest = L+1）／**予約キーを 1 つ足す** | D12: HOLD（L+1 のユーザーキーは CRITICAL）。**予約キー 1 つでも HOLD（例外なし）** |
| `…-strict-seq-internal-writes` | F1 の gate の後に、内部の書き込み（incarnation、clean-stop、耐久カウンタ、reaper の chunk）を起こす seam／clean 停止・kill -9・電源断相当の後の再起動 | gate の後の書き込みは保留され `latest == L`。seam で gate を迂回させた書き込みは D12 で HOLD |
| `…-same-seq-other-copy` | 旧 master を、同じ L の sequence を持つ別 copy_id のコピーに差し替える（別 pod のコピー、restore、stage） | D8: HOLD、旧コピーは無変更 |
| `…-copy-id-rotation` | stage・restore・snapshot swap・reset・**`_emergency_reopen_empty`（G1。段 1 で閉じる）**のあとに copy_id が回転し、process の再起動では変わらない。**回転しない 2 系統**（WAL apply・merging dump）の後に、copy_id は同じで内容が変わること | 回転する／しない。merging dump は D1（`copy_partial`）と D12 で止まる（§3.3） |
| `…-write-after-fence` | V1 の後、旧 master に user write を送る／DB にユーザーキーを書く seam | 通常の write は拒否、seam の書き込みは D12 で HOLD + CRITICAL |
| `…-write-refused-after-install` | install の前後、追いつき中に旧 master へ user write | 常に拒否、master にならない |
| `…-pin-purge` | pin の owner の有無で、後継の WAL を TTL・サイズ・手動・floor で purge する | pin 中は S+1 が残る。確認の前に purge されたら D15 HOLD。pin 失効後は `lsn_purged` → HOLD |
| `…-pin-lease` | lease の期限切れ、進捗が止まる、owner の release、後継の再起動 | 期限・進捗の規則どおり、marker は再起動で復帰 |
| `…-pin-catchup-infeasible` | 旧 master の適用を絞り（A < w）追いつけなくする | 推定で install 前なら HOLD、後なら alert、上限で HOLD。書き込み可能にならない |
| `…-fence-marker-order` | F1〜F5 の各点で旧 master を kill（F4 の前・中・後、F5 の前後）、応答の喪失、再送の fence、marker の torn write・crc 破損・削除 | **応答の前に durable**: marker 無しの応答は無い。F5 前の kill は rollback、F4 後の応答喪失は再 fence が冪等に同じ L。torn / 無しは `no_left_fence` HOLD |
| `…-no-marker-restart` | marker を消して旧 master を再起動（継続・書き込み・promotion の各経路） | D9 `no_left_fence` HOLD、user write 拒否、master にならない |
| `…-left-guard-marker-missing` | marker のファイルを削除（G2 の予約キーは残す）→ 再起動。**operator の割り当てを Master にする・map で自分を master にする・`promote` を要求する・user write を送る**。operator の分類を迂回する seam も使う | **flared が拒否**: role の適用は `left_guard_refused`（role 不変）、map の適用で master にならない、user write は `left_guard_refused`、継続は HOLD。operator 側が何を送っても変わらない |
| `…-left-guard-marker-corrupt` | marker の crc 破損・torn write・読めない（I/O エラーの seam）・hid / copy_id が G2 と違う・`pending` のまま窓が終わった状態 | G4 / `left_guard_broken`: 書き込み・promotion・継続のすべてを flared が拒否。stats と alert |
| `…-left-guard-both-lost` | marker を消す＋状態記録のキーを消す（DB は読める）／状態記録だけ消す／DB ごと別のコピーに差し替える | 非空の DB で記録が無い → `left_guard_unknown`（後継の応答に**関わらず**、master の形跡の有無にも関わらない）。`COPY_ID` と copy_id が違う別のコピーは `broken`、`COPY_ID` も無い空 DB は新規、同じ sequence の別コピーは D8 と今の規則 |
| `…-left-guard-unknown-fail-closed` | marker と状態記録を消し（DB と copy_id は無事）、後継を (a) 停止 (b) 「記録なし」を返す偽の応答 (c) 自分を名指す偽の応答 (d) 別 partition / 古い epoch / 壊れた応答 にして起動。Master の割り当て・map で自分を master・`promote`・client 書き込み・local read・レプリケーションの開始を送る | **(a)〜(d) のどれでも同じ結果**: `left_guard_unknown`、Master にならない・書き込み拒否・local read 拒否・apply なし・DB 不変（§4.2.0 の R-FROZEN）。G3 の応答は stats / alert の文面にだけ現れ、状態は変わらない。形跡のない slave と ordinary-restart の master は普通に起動する |
| `…-left-guard-g3-forged` | 認証のない peer が (a) 偽の `none` で解除を試す (b) 偽の `named` で ordinary なコピーの状態を変えようとする (c) 古い正規の応答を再送する | どれも `left_guard` の状態を変えない（診断のみ）。解除できない。alert の文面にだけ「未認証の観測」と付く |
| `…-left-guard-unknown-clear` | `unknown` の状態から: 後継の復旧と「記録なし」の応答／operator の「大丈夫」の申告・再割り当て・再起動・時間経過／人の承認（discard / rebuild、`accept_unknown_evidence`）／期限切れ・別 copy_id の承認 | **有効な人の承認だけ**で解ける。応答・申告・再割り当て・再起動・時間経過・無効な承認では解けない。`accept_unknown_evidence` は記録と alert が残る |
| `…-left-guard-frozen-db` | `undecided` / `broken` / `unknown` / `fenced` の各状態で: 後継の WAL の pull・apply・snapshot の受信・staging・role / map の更新・Slave の割り当て・reaper / expire・flared 起点の内部書き込み・manual compaction / flush を試す。RocksDB の自動 compaction を強制的に走らせる（小さい write buffer・L0 trigger）。人が承認した rebuild も | **論理状態 LS が不変**（§4.2.0）: `latest_sequence_number` と全 CF・全キー・全値の digest（予約キー含む）、`COPY_ID` と marker の**バイト列**、状態記録の値。SST / WAL / MANIFEST / OPTIONS / LOG の**バイトは比べない**（自動 compaction で変わってよい）。flared 起点の書き込み・`CompactRange`・`SetOptions` の呼び出し数は 0（seam で数える）。role / map はメモリだけ。rebuild は別の data_dir・別の copy_id で、旧コピーの LS に触れない |
| `…-copy-state-same-batch` | role の割り当て・P0・install・`left_pending_cancel` の各遷移の batch の前後・途中に crash を注入し（kill -9、電源断相当の WAL 末尾切り捨て）、再起動する | 記録と遷移の効果が**一緒に**現れるか一緒に無い。記録が `left_pending` になる前に fence の応答・Master としての serve が出ない。`serving` と `left_*` が同時に見える状態は作れない |
| `…-ordinary-master-crash` | 切替を一度も経験していない master を kill -9 / 電源断し、再起動（marker も G2 も無い） | 記録が `serving`・整合で、**P-OR 無しで**ふつうに起動する。`unknown` にならない。書き込みも普通に通る |
| `…-copy-state-missing-readable` | fence 済みの旧 master で (a) 記録のキーだけ消す (b) 記録と marker を消す (c) 記録を `serving` の値に書き換える（digest を直さない／直す） (d) SST を 1 block 壊す (e) 古い一貫した DB へ巻き戻す | (a)(b) `unknown`、(c) digest 不一致または G1 との不一致で `broken`、(d) Corruption で `broken`、いずれも Master にならない・書き込み拒否。(e) は検出できない限界で、install の D12（`latest < L`）で HOLD になることを確認（限界の記述を試験で固定） |
| `…-copy-state-migration` | writer 版で起動した既存 DB（記録なし）、記録が無いコピーが残る状態で V15 を実行、reader 版へ進める | writer 版は強制しない・記録を書く。V15 は記録の無いコピーを列挙して有効化を拒否。全コピーに記録が揃うまで reader 版は有効化されない |
| `…-state-record-not-replicated` | master の `serving` 記録を持つ DB から snapshot / reseed / 通常の stream で slave を作る | slave の記録は `replica`・新しい copy_id（master の記録は複製されない）。slave を master に昇格するとき記録が `serving`（E+1 以降）に遷移する |
| `…-left-guard-open-order` | open の各点（O0〜O5）に seam: flared の内部の書き込み・listen・role/map の適用・レプリケーションの開始が `undecided` の間に起きるか。G3 の診断 probe は O5 の後に送られ、probe の最中の kill・期限切れ・応答の内容が判定に影響しないこと | `undecided` の間は DB 書き込み 0・listen なし・適用なし。`latest` は open の前後で不変。判定は G1・G2・形跡・述語だけで決まり、probe は判定に入らない |
| `…-left-guard-clear-paths` | 解除を試す: fenced / marker が無いコピーへ release 型の命令（存在しない命令）・V1' 型の map・Master の role、HOLD の後の新しい grant、operator の再割り当て、完了した install、人が承認した discard / rebuild | 前 4 つは解除されない。完了した install（H5 と G2 の削除が同じ batch）と承認した discard / rebuild だけが解除する。install の batch と marker の削除の間の kill は H5 で片づく |
| `…-left-guard-all-gates` | `left_guard_check()` を通らない経路が無いこと: ② role の適用・③ map の適用・④ 書き込みの関所のそれぞれに seam で直接要求（管理用の経路・restore 後を含む） | すべて拒否。1 つでも通れば不合格（V10 の列挙の回帰） |
| `…-h2-dup-field-differs` | H2 が再掲する束縛項目（`hid`・`partition`・`gen`・`leader_epoch`・`E`・`L`・`left_copy_id`・`left_master_id`・`left_incarnation`）を**1 つずつ** d01 の値と違えて記録に載せる（`d2` は整合するように作り直した版と、しない版の両方） | 旧 master・後継・operator のどれも `h2_field_mismatch:<項目>`（R-D1）。`d2` を作り直しても通らない。seal は rollback、operator は grant を出さない |
| `…-succ-binding-changes` | 後継 binding の許可表（§3.1.2、改訂 12）。**肯定**: 実際の `history_commit` が書く記録（incarnation 不変・`master_id'` = `left_master_id`・copy_id の世代 +0・`map_version_c` の増加）から作った v2 記録。**許可されない変化**を 1 つずつ: `master_id' ≠ succ_master_id`（`cursor > seq` の再生成）、`incarnation'` の増加・減少、copy_id の uuid の変化・世代の ±1、`leader_epoch` / `gen` / `partition` の変化、`map_version_c` が減る・台帳に無い値、`committed_at_ms` の範囲外 | 肯定: 継続が進む（**許可表が全窓を拒否しない**ことの回帰）。許可外: 3 者のどれでも拒否（seal の rollback は不要で `h2_field_mismatch:<項目>`、confirm 拒否 / grant 無し） |
| `…-write-gate-all-paths`（改訂 12、段 0 の V10・V4） | fence の後（`fence_started` / `fenced` / 再起動後の `fenced`）に、W1〜W11 を seam で直接要求: set 系・delete・incr/decr・**flush_all**・**dump**・**orphan_purge**・**reaper の chunk（fence の直前から走らせる）**・**期限切れ key の get（lazy expiry）**・WAL / forward の apply・snapshot swap・staged switch・restore / backup・`history` / `wal_pin` / `copy_discard`・世代 / identity の書き込み・**clean 停止（count record）** | **どれも `latest` を動かさず LS 不変**（`latest == L`）。user 書き込みは `left_guard_refused`、読みは Proxy 転送。drain: gate を閉じた時点で gate の内側にいた書き込みは F3 の前に終わる。許可トークンを持つ install・`left_pending_cancel`・承認の消費だけ通る。直接 `_db->` を呼ぶ新しい経路が増えると cutter が失敗 |
| `…-map-gate-untagged-v1prime`（改訂 12、段 0 の V10 M1〜M5・V17） | fenced（`fence_started` を含む）の旧 master に、(a) **tag なし**の `node sync` で自分を master/active にする map (b) **V1' 型**（master/down → master/active、state だけの変化）の tagged / tag なし (c) 起動時の登録応答（version 0）で自分が master (d) 通常の reconcile 型の map | すべて拒否（`left_fenced_refused` / `left_guard_refused_master_map`）。**role が変わらない V1' も止まる**（`_shift_node_role` を通らないので ② では止まらず、③ が止める）。自分の entry はメモリ上の view のまま、LS 不変 |
| `…-swap-switch-reserved-keys`（改訂 12、段 0 の V13） | `copy_state`・`left_pending`・`left_rejoin` を持つ source から、snapshot swap・staged switch・`truncate`（flush_all の世代 +1）・`hard_reset`・`quarantine_reset`・`_emergency_reopen_empty` で新しいコピーを作る | 新しいコピーの `copy_state` は `replica`・新しい copy_id（`COPY_ID` と一致）、`left_*` は無い。source の `serving` / `left_*` が持ち込まれない。予約キーの棚卸し cutter が全キーを分類している |
| `…-pin-hard-cap`（改訂 12、段 0 の V7） | 旧 master の owner の lease を更新し続ける（偽の申告 `left_pin_renew` を含む）／`cap_ms` を超える／marker の cap を定数より長く書き換える／`v2` marker を旧形式の flared が読む／replica だけの pin（`v1`）の `decide` | cap で owner が外れ `pin_lost`（lease を更新し続けても延びない）→ 旧 master は `lsn_purged` で HOLD。cap の主張が長い owner は**その owner だけ**無効。replica の pin は今と同一（`wal_pin_max_ms` = 120 秒、2 倍の信頼上限）。旧 flared の `v2` は `invalid`（keep-all） |
| `…-restart-after-failover-api-down`（P6 段 1、今の挙動の特性化） | 旧 master を kill → 未計画 failover で別コピーが昇格 → index（operator / flarei）を止めたまま旧コピーを再起動する | 旧コピーは起動せず listen もしない（`startup_node` 失敗）。書き込み 0。継続（P6）は選ばれない。**今の挙動の固定で、回帰したら失敗** |
| `…-restart-after-failover-correct-map`（P6 段 1） | 同上で、index が正しい map（別コピーが新 epoch の master、旧コピーは proxy / slave）を返す | 旧コピーは書き込み不可で、**新 epoch の Slave としてのみ**再参加（full dump の再同期、または既存の discard / rebuild）。`serving` の記録のコピーに継続の install は走らない |
| `…-restart-after-failover-stale-map`（**P7 の受け入れ試験**、P6 の範囲外） | 同上で、index に古い map（旧コピーが master、`master_term` が古い）を返させる | P7 のゲートで `authority_refused`、書き込み 0、Slave として再参加。**P7 が無い間は今の挙動のまま書き込み可能になる**（`serving` は権限の証明でない、§4.2.1b）。P6 はこの試験を満たさず、満たすとも言わない |
| `…-restart-after-failover-wrong-master` （**P7 の受け入れ試験**） | 同上で、index が誤って旧コピーに Master を割り当てる（term が新しいものを含む / 含まないものを別に） | term の巻き戻し・peer が新しい epoch の master を名乗る場合は拒否。term も正しく見える誤割り当て（control plane の誤り）は止められない限界を試験で明示 |
| `…-abort-after-fence-no-release`（P6、R-NR の本体） | 継続の印のある窓で旧 master を fence（H1 を受け取った場合と、**F4 の後に応答を失った場合**と、**V1 intent の記録の後で fence 命令が処理される前**の各場合）→ abort を各経路で起こす（seal の `tail_behind`・re-validation の差・replica gate の失敗・re-arm の失敗・V2 が gate で拒否）。さらに旧 master へ直接: V1' 型の tagged map（`g`、`g` 以上・以下）、release 型の命令（廃止した `left_fence_release` / begin / commit の形）、Master の role・`promote`、自分を master にする新しい map、を**任意の遅延・重複・順序の入れ替え**で送る | operator は V1'・release を**送らない**（guard の seam で数えて 0）。flared は全て拒否（`left_fenced_refused` / `refused:release_unsupported`）。**LS（§4.2.0）不変・`fenced` marker と G2 が残る・書き込み不可・Master にならない**。successor の discard は確認される。台帳 `leftCopy.state = abortedAfterFence`、grant は出ない。master は常に 1 つ以下、ACK 済みの欠落 0 |
| `…-abort-after-fence-fresh-window`（P6） | 上の abort の後、successor が ready のまま。operator が re-handover（fresh window）を始める | 新しい hid・E'。旧 master は**fenced のまま**で fence_report に同じ L を返し、fresh window は旧 master の上で seal → V2 まで成立する。**fresh window はこの旧コピーに対して継続の印を持たない**（P0 は fence 後の DB 書き込みになり L が動くので不可）。V2 の後、旧コピーは Slave の view をメモリにだけ持ち、D9 `other_window` の HOLD-A、LS 不変、継続は選ばれない。人の承認の後に別 data_dir・別 copy_id の staged rebuild で Slave として Active。**書き込み不可の時間を測り（V18）、今の rollback（V1'、`rollbackPublishMs` 以内）との差を記録**する |
| `…-abort-after-fence-failover`（P6、時計に依存しないことの本体） | 上の abort の後、successor を kill して fresh window が成立しない状態にする（entry は halt）→ **通常の failover**（別 replica の昇格、today のとおり）。旧 flared は**生存**したまま、昇格の**前・最中・後**に、遅延した V1' 型 map・release 型の命令・Master の role・古い map を受け取る。旧 process に対し (1) SIGSTOP を長時間 → 復帰 (2) node を分断して Pod を force delete、同じ PVC で Pod を再作成（新 process） (3) **flared の MONOTONIC / BOOTTIME / REALTIME の全てを止めてから跳ばす**（VM の一時停止の模擬。試験用の時計の注入で、本番の knob は無い） | **どの場合も、いつ届いても**拒否。旧 master は Master にならず書き込めない（結果は時計・経過時間・世代・Pod の状態のどれにも依存しない）。昇格した master が書き込め、master は常に 1 つ以下、ACK 済みの欠落 0。**failover の所要時間は今と同じ**（世代の採番・install・待ちが足されない）。旧コピーは HOLD-A で、人の承認の rebuild（別の data_dir・copy_id）後に Slave |
| `…-fenced-master-refused-restart`（P6） | `fenced` marker のコピーを kill -9 → 再起動し、index が (a) 正しい map (b) 古い map（自分を master）(c) 誤った Master 割り当て (d) V1' 型の map を返す。`fence_started` で F4 が未完（marker `pending`）のまま再起動する場合も | `fenced`: Master にならない・書き込み不可・local read 不可・LS 不変（P7 の限界の (c) は `serving` のコピーだけに残り、**fenced のコピーには残らない**）。`pending` の再起動は `left_guard_broken`（既存）で人の承認 |
| `…-pre-fence-cancel`（P6） | fence 点より**前**の abort（windowPre の失敗、V1 intent が未記録）。`left_pending_cancel` を送る。競合: cancel と fence を seam で両方の順序に固定（排他ロックの中）。古い hid・新しい P0 の後の古い cancel・fence 後の cancel・cancel の喪失後の再起動・`pending` の上の新しい P0 | cancel が先: `left_pending → serving`、旧 master は map のとおり Master のまま（権限に関与しない）、後から来た fence は `refused:no_p0`。fence が先: cancel は `refused:fence_started`、以後は R-NR。古い hid・fence 後の cancel は拒否。cancel の喪失 + 再起動は `left_guard_broken`（人の承認、旧コピー無変更）。`pending` の上の P0 は上書きできる（`fence_started` が無いときだけ） |
| `…-unmarked-rollback-unchanged`（P6 の回帰） | 継続の印の無い窓（定数表が未承認・`no-eligibility`・legacy の ordered handover）の rollback の全経路（`handover-window-operator.md` の V1' の送信元の表の全行、`rollbackGuard` の各場合、takeover の `recover` の roll back の行） | **今と同一**: successor の discard の確認 → V1' → 全 pod、旧 master は Master に戻る。既存の operator の rollback の E2E / 単体が**変更なしで通る**。P6 の guard は印の無い窓に何もしない |
| `…-failover-fenced-no-wait`（P6） | fenced（`leftCopy.state ∈ {fenced, abortedAfterFence}`）の旧 master を持つ partition の未計画 failover。および entry の無い partition の failover | 世代の採番・install・待ちが**足されない**（failover の時間は今と同じ、回帰の計測）。旧 master は Master にならない（flared の拒否）。operator も昇格の候補にしない |
| `…-kill-each-phase` | 判定中・grant の CAS の前後・confirm・install の batch の前後・DB とファイルの間・追いつき中に、旧 master / 後継 / operator を kill | §6.1 の表のとおり。中間状態なし |
| `…-api-outage-each-phase` | 同じ各 phase で K8s API（operator の status 書き込み、grant）を不通にする | grant 無しで wait → HOLD-A `no_grant`、旧コピー**論理状態が不変（LS の比較、§4.2.0）**。**復旧後に届いた grant は無視（sticky）、自動の再合流・rebuild・discard なし**。再開は人の承認だけ |
| `…-operator-down-hold-sticky` | operator を停止し `left_grant_wait_ms` を超える、その後に再起動して grant を出させる | HOLD が解けない。自動の staged rebuild・discard が起きない。alert が続く |
| `…-reswitch-while-starting` | 旧 master の起動中・grant 後・confirm 後・install 後に同じ partition でもう一度切替 | D5 / `reswitch_after_install`: HOLD + alert、grant は `revoked`、旧 master は書き込み不可。operator の待機で防止も確認 |
| `…-reswitch-confirm-latch` | confirm の後・install の前に、同じ partition の計画的な再切替の intent を出す。逆に、再切替の `prepare` / `fence` の途中で confirm を要求する | 前者: 後継が `left_confirm_busy` で fence を拒否、install 後に latch が解けてから再切替。後者: 確認拒否（D16）。**全順序**。master は常に 1 つ以下 |
| `…-reswitch-failover-after-confirm` | confirm の後、install の前に後継を kill して別の replica を promote（計画外の failover）。revoke を旧 master に届けない | install 前に期限・epoch 変化を見れば HOLD-A（無変更）。見ずに install すれば HOLD-B: **ユーザーデータの digest が install 前と同じ**、metadata は H5 のものだけ、E' の遅れた follower、書き込み・master 不可、自動の rebuild なし |
| `…-install-after-latch-expiry` | confirm の後、旧 master の install を `confirm_ttl − install_margin` 以降まで止める（fsync の停止の seam） | D17 `confirm_expired` HOLD-A、旧コピー無変更 |
| `…-reswitch-after-install-hold-b` | install の後、追いつきの途中で E'→E'' を進める（計画的・failover の両方） | `reswitch_after_install` HOLD-B。旧コピーの state が §6.2 の表どおり（epoch E'、cursor c、copy_id 世代 +1、H5 の key、ユーザーデータ不変）。E'' の stream を適用しない |
| `…-stale-receipt` | 過去の窓の記録・grant・confirm の応答を再利用する | 拒否（hid / gen / grant_id / nonce） |
| `…-digest-canonical` | golden ベクトル（flared の cutter と operator の単体で同じファイル）、`d01` / `d2` / `dg` の**全項目を 1 つずつ変える**、digest の種類を取り違える、未知のスキーマ版・tag の欠落・余り、項目の順序の入れ替え、`boot_id` / pod UID を変える | 項目の変更・取り違えは全部不一致（`chain_broken`）。`boot_id` / pod UID の変更は一致のまま。言語間で同じ 32 byte |
| `…-digest-party-compare` | 旧 master・後継・operator の各者に、digest だけ正しく生の項目が違う（またはその逆）記録を渡す | 各者は生の項目から再計算するので、digest の一致だけでは通らない（§3.1.1 の表） |
| `…-pin-owner-dependency` | pin の owner 拡張が無い後継（または owner を取れない状態）で窓を切り替える | 記録は継続の印を持たず v1、旧 master は skip で今の経路。pin 無しの継続は起きない |
| `…-limits-missing-off` | 定数表を未承認（`reviewed = false`）・部分的・範囲外にして窓を切り替える（実行時に値を足す経路が無いことも確認） | 印も grant も無し。旧 master は今の経路（staged rebuild）と同一。alert は情報だけ |
| `…-replica-missing` | Active な slave を欠損させた状態で、継続・HOLD | 継続は可。HOLD の自動 rebuild と discard はしない（人の承認だけ）。alert |
| `…-pvc-size` | データ量 2 通り（1 GB と 5 GB）で再合流の時間 | 量に依存しない |
| `…-load-10x` | 10 倍相当の負荷で T_pin・保持量・catch-up の時間を測る | §12 の表を実測で更新 |
| `…-tmpfs-pod` / `…-tmpfs-container` | pod を消す／コンテナだけ再起動 | 前者は今と同じ（skip）、後者は `continued` |
| `…-legacy` / `…-no-eligibility` / `…-rollback` | 窓を無効／継続の印なし／**印の無い窓**の seal の失敗の rollback（今の V1'）| skip（今と同じ）／今の staged rebuild／今の rollback（V1'）のまま・記録なし |

### 13.3 機能を無効に保つ形（フラグなし・実行時の設定なし。Q-K の既定、ユーザー確認待ち）

「policy フラグを置かない」規則に従い、on/off の設定も**数値の実行時設定も作らない**（改訂 3 の「operator が数値を記録する」を改めた）。

1. **段 0 の上限は実行時の knob ではない**: **`left_pin_lease_ms`・`left_pin_hard_cap_ms`（旧 master の owner の lease と hard cap。改訂 12、§7.2）**、`max_pin_bytes`、admission の入力（測定した `w` の上限、`A_min`）、
   `left_rejoin_max_ms`、`left_probe_deadline`（§4.2.1、診断 probe のみ）、`left_grant_wait_ms`、`confirm_ttl`、`install_margin`、`clock_skew` は、**レビュー済みの定数としてコードに入れて出荷**する
   （flared と operator が同じ定数表を持ち、golden で一致を縛る）。**replica の pin の `wal_pin_max_ms`（120 秒）は今の定数のまま変えず、この表に入れない**（旧 master の owner の 2 定数が別に入る。表の検証で `left_rejoin_max_ms ≤ left_pin_hard_cap_ms`、`left_pin_lease_ms ≤ left_pin_hard_cap_ms` を縛り、満たさない表は「未承認」と同じに扱う）。段 0 の実測（V8〜V12）が reviewer のレビューを受け、**ユーザーが承認した後の
   リリース**に初めて値が入る。**そのリリースが有効化**で、別の有効化の操作は無い。
2. それまでの出荷物は定数表が「未承認（`reviewed = false`）」で、**operator は継続の印も grant も出さない**（`continuation` の印は H0 に付かない）。
   印の無い窓では、後継の seal は v1 の記録のまま（§3.4）、旧 master の fence は今のまま（F0、P0 も無い）、pin の owner も marker も作らない。
   旧 master は D0 `not_eligible` で skip し、**今の経路（`epoch_mismatch` → staged rebuild）と同一**。回帰試験で縛る。
   部分的な定数・範囲外の定数は「未承認」と同じに扱う（部分的に効く状態は作らない）。alert（`FlareOldMasterLimitsMissing`、情報）。
3. 定数の変更は**コードの変更**で、reviewer のレビューとユーザーの承認を通る（実行時に変えられない）。承認までは「無い」のままなので、
   flared・operator のコードが先に入っても、挙動は変わらない。
4. 依存（§7.0 の pin の owner 拡張）が未検証なら、定数が承認済みでも印を付けない（operator は flared の対応版の報告を確認する）。

---

## 14. 確認していないこと・未決事項

**承認の区別（明記）**: 本書に対する reviewer の**設計の承認**、**実装の着手**、**有効化**（§13.3: レビュー済み定数のリリース）は
**それぞれ別の承認**である。設計が承認されても実装は始まらず、実装が済んでも有効化にはならない。Q-B/K/M/N は保守的な既定を置いたまま**ユーザー確認待ち**で、
確認が済むまで既定を決定として扱わない。

確認していない（段 0 で確認する）: V1・V2・V5〜V18（§13.1。V17 は fence 後の Master 拒否と V1' guard の網羅、V18 は fence 後の abort の可用性の費用の実測。V16 は §4.2.1b の表（今の flared が再起動した旧 master に何をするか）の実機・ログでの再確認。V14 は peer protocol に認証が無いことの最終確認。V13 は §4.2.1a の状態記録の全遷移の同一 batch・DB を消す経路・自動 compaction が sequence を進めないこと。V15 は有効化の前に全コピーが状態記録を持つことの一覧確認）。§4.2 の `left_guard_check()` を置く 4 か所の具体的な関数名・§3.1.2 の許可表の世代の幅（V12）は実装時にコードと突き合わせる（規則は変えない）。数値（§12、§6.2 の TTL）はすべて未実測。operator の割り当て（`Main.lean`）が Proxy の旧 master を座らせる前に
そのコピーを forbidden / unknown と分類する経路（`lastMasterHistory` が E' の master と違うことを理由にしたもの）を全部は辿っていない
（段 3 の単体で縛る）。

reviewer への確認（質問）:

- **Q-A（閉じた）**: 厳密な `latest_seq == L` のみ。`L_final` の例外は既定から削除（§4、§4.A は非既定の付録）。
- **Q-B（既定を置いた、ユーザー確認待ち）** sticky HOLD の解除は**人の承認だけ**（既存の `FlareCopyDiscardApproval` と同じ UID 束縛・期限つき・1 回限りの型を使う）。alert を出し続け、自動の解除はしない（§8.2）。背景: grant を必須にすると、operator / API の不通中は再合流できず、`left_grant_wait_ms` 後に **sticky な HOLD**（自動の再合流・
  rebuild・discard なし、人の承認だけ）になる（§8.2、reviewer 指摘 5 の反映）。rolling や operator の更新の最中に人の手が増える運用は、この既定のまま許容できるか（ユーザーに確認）。
- Q-C 初版は窓の記録だけを対象にするか、legacy も同じ検査で許すか。
- Q-D tmpfs のコンテナ再起動（コピーが残る）も対象に含めるか。
- Q-E（閉じた案）pin の owner 拡張は**必須の依存**で、先行する別 PR として入れる（§7.0）。レビューの粒度でよいか。
- **Q-F 追いつけないとき**: pin の総上限（旧 master の owner の `left_pin_hard_cap_ms`、候補 6 h。改訂 12。`wal_pin_max_ms` は別の定数で変えない）の既定と、300 GB・10 倍負荷で上限を超える場合の行き先
  （HOLD のまま運用で解く / staged rebuild に進む。後者は収束しないおそれ）。ユーザーの実際の書き込み量 r の実測が要る。
- Q-G（閉じた案）HOLD → 自動 staged rebuild は削除した（§8.2）。HOLD の継続時間の alert の閾値だけ決める。
- Q-H discard-before-copy を本 Issue で実装するか、別 Issue に分けるか（本書は継続の設計が主）。
- Q-I `left_rejoin_max_ms`（既定 6 h）と grant の期限（既定 30 分）。改訂 12: `left_rejoin_max_ms ≤ left_pin_hard_cap_ms`、pin の初期 lease `left_pin_lease_ms`（候補 30 分）も同じ確認の対象。
- Q-J 複数 hop（再合流の前にもう一度切替）は対象外で良いか（HOLD で止める）。
- **Q-K（既定を置いた、ユーザー確認待ち）** 段 0 の上限は実行時の knob ではなく、**レビュー済みの定数として出荷**する。段 0 の実測を reviewer がレビューしユーザーが承認した後のリリースが有効化で、それまで operator は継続の印も grant も出さない（§13.3）。
- **Q-L** `confirm_ttl`（30 秒）、`install_margin`（10 秒）、`left_grant_wait_ms`（10 分）の既定（§6.2、§3.5）。段 0 の V11 の実測で確定する。
- **Q-M（既定を置いた、ユーザー確認待ち）** latch は新しい計画的な handover を**最大 `confirm_ttl`（30 秒）**だけ止める。その後は新しい handover が進み、旧 master は HOLD-A に落ちる（§6.2）。
- **Q-N（既定を置いた、ユーザー確認待ち）** v1 では HOLD-B（§6.2、§8.1）からの再継続はしない。人が承認した rebuild だけ。
- **Q-O（ユーザー確認待ち）** 未計画 failover 後の旧 master の再起動・古い map・誤った Master 割り当て（今の flare にある、`serving` は権限の証明でない）への **flared の master 権限の鮮度ゲート**を、**別 Issue（P7 案、§4.2.1b.4）として起票するか**。P6 は P7 に依存せず今より弱くならないが、P7 が無い間はこの限界が残る。起票・設計・実装・有効化はそれぞれ別の承認。
- **Q-P（改訂 11 で解消。この選択はユーザー確認待ち）** rollback（V1'）の unfence は P6 から**外した**（改訂 10 までの R-U1〜R-U5・nonce・`D`・`W` は削除）。理由: クラウド VM・Kubernetes node は一時停止・live migration されうる。flared の全ての時計が止まり補正もされない場合、A-CLK（旧 process の時計が実時間の `1/f` 以上の速さで進む）は成り立たず、`W` の実時間の経過を保証できないので、遅延した release の commit が後継の公開後に旧 master を unfence しうる。環境の保証も測定も得られないため **fail closed を選んだ**（§4.2.1b.2 の R-NR）。継続の印のある窓で旧 master が fence を報告した後は、P6 は release で Master の権限を戻さない。abort は旧 master を fenced（HOLD-A）のままにし、master は通常の handover（fresh window）か failover が決め、旧コピーは fenced install か人の承認の rebuild だけで戻る。**費用（可用性・運用）**: fence の後の abort で partition は旧 master に戻らず、fresh window か failover の完了まで master 不在が続き、旧コピーは人の承認つきの rebuild になる（47 GB で 1 台 13〜30 分、300 GB で 1.4〜3.2 時間、§12）。**印の無い窓の今の rollback（V1'）は変更しない**。費用の定量と窓の各経路ごとの違いは §4.2.1b.2 の R-NR6。許容できない partition は、窓に継続の印を付けない（今の経路のまま）ことで今の rollback を保てる。許容できるかをユーザーに確認する。
