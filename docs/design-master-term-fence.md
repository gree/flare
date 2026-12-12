# flared の master 権限の鮮度ゲート: partition ごとの master term と、operator から確認できない旧 master の自己降格（P7、設計のみ・改訂 10＝旧版の後継の settle 免除（waiver）を廃止し、「起動後に operator を一度も見ていない node は never＝unknown（stale でない）」を足した（旧版後継の再起動 TOCTOU と、能力ありの node の再起動の穴を全 interleaving の探索で閉じる）、改訂 9＝member 集合を operator 再起動・leader 交代越しに永続化（M の ack の下限と member の加入 version を map と同じ commit に）、旧版の識別は stats だけ（ERROR は識別に使わない）、HB 応答は node が保存した last-seen (epoch, seq) を返し operator が照合、再起動・昇格・HB・resume poll の全 interleaving の探索モデル）

> **状態**: 設計のみ。コードは変えない。設計の承認・実装の開始・有効化は**別々の承認**（P6 と同じ）。
> **基準**: `design/old-master-continuation` の HEAD `2c18edf8` の §4.2.1b（今の flared の挙動のコード確認）と §4.2.1b.4（P7 のスケッチ）。
> **関連**: `design-old-master-continuation.md`（P6。`__flare_repl_copy_state`、`left_guard`、R-FROZEN）、`design-handover-window-100ms.md`、`design-authoritative-history.md`、`design-durable-key-count.md`（予約キー、`count_cap` ゲート）、`master-term-fence-preimpl.md`（実装前の検証 V-T1〜V-T13）、`spec.md` 規則 12・13 と「C′」の節。
> **起票**: P6 §4.2.1b.3 の Q-O。

# 第 I 部 改訂 5〜9: 範囲訂正と、lease 失効後の再開規則（この部が有効な設計。第 II 部は改訂 4 の本文で、各節に有効／撤回の印を付けた）

> **改訂 6 の要点（reviewer 指摘への対応）**: 改訂 5 の O4「lease 失効後、到達した peer の lease が全て stale なら再開」は、operator が**旧 master にだけ届かず、failover を検出している最中**（t0+12〜15 s）にも成り立つ。現 map はまだ旧 master を Master とするので peer は master lease を受けず stale のままで、旧 master が再開し、規則 12 の昇格（約 t0+15 s）まで split-brain の書込窓が開く。
> **改訂 6 の答え**: peer の鮮度を「peer が master lease を持つか」でなく **「operator がその node に到達しているか」** と定義し直す。operator は毎 tick **全 node** に heartbeat を送り（§I-3 O3）、各 node は `operator_seen_age` を持つ。旧 master の再開は「partition の全 member が答え、全員が operator 未接触（age ≥ S）」のときだけ（§I-3 O4）。operator 側には**昇格の前提として、昇格させる slave への heartbeat が W 秒連続していること**を足す（§I-2.7。通常の昇格は遅れない）。これで O4 の順序が定理になる（§I-4.2.1）。安全にできるので案 A（lease 失効で常に停止）は**退け**、A と改訂 6 の選択はユーザー判断として残す（Q-U1）。
> **改訂 7 の要点（V-U5〜V-U7 の検証。証拠は `master-term-fence-vu567.md`、試験は `UnitTestsMasterTermVU.lean`）**: ① **V-U5 は成り立たない**: 昇格候補（operator の現 map の Active slave、補充の最後の手段の ex-master・Prepare）は M の member 集合（M の map ∪ 複製の相手）に入らないことがある。`lastMasterOf` は配信されず、flared には cluster 内の複製の相手の台帳が無い。→ **operator 側の昇格 member ゲート**（§I-2.8）を足し、O4.2 の member 集合から「複製の相手」を削る。② **V-U6**: 昇格の commit は `commitChecked`（と窓の `windowFastCommit`）の**1 つの関所**を通るので settle はそこに入れる。**masterless 補充にも settle が要る**（改訂 6 は対象外としていた）。TCP の登録は旧 master の居ない p0 だけ。③ **V-U7**: 今の probe は Ready・非 Terminating だけを pass ごと（≥ 5 s ＋ pass の所要）に送る。heartbeat は**全 pod**（NotReady・Terminating を含む）に**専用の 5 s 周期**で送り、`UnreachableNode.step` に渡す集合は今のまま（Ready のみ）にする。
> **改訂 8 の要点（reviewer の changes requested。試験は `UnitTestsMasterTermHB.lean`）**: ① **P1**: heartbeat の成功は**node が `operator_seen_at` を更新した後に返した有効な `HB` 応答だけ**（応答が更新後の age を持ち、operator が echo の epoch/seq と `age_ms ≤ RPC 打切り` を検証する。§I-3 O3）。`op_error`・未知 op・引数不正・`version` の応答は「flared が生きている」証拠にはなるが**鮮度の証拠ではない**（settle・resume・`hb_since` に数えない）。能力ゲートは `STAT lease_cap ≥ 1` を**この意味（HB の「更新してから応答」と `repl_lease_query`）の宣言**と定義し（§I-3 O3.1）、能力の無い node は**旧版として扱い**、鮮度の証拠にならない代わりに、旧版の member が居る partition の旧 master は**再開しない**（unknown）、旧版の後継の昇格には **settle を要求しない**（旧版が member なら M は再開できないので settle が守るものが無い。規則 12 の昇格は混在中に止まらない。§I-2.7）。展開順は flared（`lease_cap`）→ operator の heartbeat → ゲートが開いてから term・lease（§I-7.1 S2）。② **P2**: §I-4.2.1 の部分分断 3 などに残っていた「member = map ＋複製の相手」を**map のみ**に統一（§I-2.8 / O4.2 と一致）。
> **改訂 9 の要点（reviewer の changes requested on 改訂 8。試験は `UnitTestsMasterTermHB.lean`・新規 `UnitTestsMasterTermRace.lean`）**: ① **P1-a（member 集合の restart 越し）**: 改訂 8 の「M が未 ack の間は settle の後に現 map の member で判定」を**削除**した（M の最終 ack の後に加わった X が通る。reviewer の場面）。代わりに **member 集合を永続化**する（§I-2.8）: 各 node の `added[p][X]`（X が p の member に最後に入った map version）と各 M の `ack_floor[M]`（operator が確認した M の applied map version の下限）を、**node map の ConfigMap の data key として map と同じ 1 回の更新（resourceVersion の CAS）で書く**。候補 X は `added[p][X] ≤ F`（`F = max(永続の ack_floor[M], 今の ack[M])`）のときだけ。`F` が確定しない・X の `added` が無い・`F` より新しい場合は**候補にしない（fail closed。現 map への代用は無い）**。operator 再起動・leader 交代では ConfigMap を読み直すので下限は失われず、M が不達でも永続の下限で判定する。連続性補題（§I-2.8）と順序の論証（§I-4.2.2）で窓が無いことを示し、`UnitTestsMasterTermRace.lean` が**再起動・追加・ack・永続・HB・probe・resume poll・昇格の全 interleaving を探索**して、rev 8 のゲートでは二重書込に到達し rev 9 のゲートでは到達しないことを固定する。この探索で**rev 8 の settle に抜けがあった**ことも見つけた（最後の有効な HB が古くても `since` が古ければ通る）→ **recency（`now − hb_last < S − RPC`）を足した**（§I-2.7）。② **P1-b（旧版の識別）**: flared は未知の opcode にも引数不正にも同じ `ERROR`（`result_error`。`src/lib/op.cc:73`、`op_error.cc:67`、`op.h:169`）を返し、**区別できない**。よって `op_error` は何の分類にも使わない。旧版は **stats だけ**で識別する: `version` 行（`op_stats.cc:154`、`lease_cap` より前から有る）があり `lease_cap` が無い（または 0）→ 旧版。stats が読めない・`version` 行が無い・古い（> 10 s）→ **未知（fail closed）**。HB への `ERROR` は分類を変えない。有効な HB 応答（保存済み key の一致）だけが未知を能力ありに上げる（§I-3 O3.1）。③ **P2（この request が更新したことの証明）**: HB 応答は要求の echo でなく、**node が更新の後に保存値から返す last-seen の (epoch, seq)** と age（同じ snapshot）。operator は `stored == (自分の epoch, この seq)` のときだけ受理する。node は key を辞書順の max で保存（同時の HB・遅れて届いた古い seq でも後戻りしない。応答が別の seq の値になった request は棄却＝安全側）。reviewer の場面（直前の HB が 0.5 s 前で、更新前に応答する node）は旧チェックを通り新チェックで棄却される（§I-3 O3.1）。
> **改訂 10 の要点（reviewer の changes requested on 改訂 9: 旧版の後継の settle 免除に残る再起動の TOCTOU。試験は `UnitTestsMasterTermRace.lean` の RC-5〜RC-9）**: ① **選択**: **(a) waiver の廃止 ＋ (b) 「never ＝ unknown」の両方**を入れる。旧版の後継は昇格しない（settle は有効な HB を要るので旧版は満たせない）。resume check は、起動後に operator の HB を**一度も受けていない** node（`operator_seen_at` が無い。`OPSEEN -`）を **unknown（再開しない）**として扱う（改訂 9 までは `age = ∞` ＝ stale）。② **探索が示したこと（全 interleaving、対照つき）**: RC-5 改訂 9 の waiver は二重書込に到達する（X が旧版と読まれ、cutM、X が新 image で再起動、M の poll は never ＝ stale の X を見て再開、operator は settle なしで X を昇格）。RC-6 **waiver を捨てるだけ (a) では足りない**: **能力ありの X** が HB の streak の途中で再起動しても（再起動で `operator_seen_at` が失われ never ＝ stale になり、streak は operator が気づかず続く）同じ二重書込に到達する。これは旧版に限らない改訂 9 の穴で、(b) で同時に閉じる。RC-7 operator 側の boot nonce による streak のリセットだけでも足りない（operator は次の HB で初めて再起動を知り、M の poll はその前）。RC-8 **(b) だけで waiver を残しても足りない**（stats の age ≤ 10 s の間に、再起動・HB 1 回で fresh・その 8 s 後に stale、の順で M が再開し waiver で昇格できる）。RC-9 **(a)+(b) は二重書込に到達しない**（X が旧版・能力ありの両方の開始、再起動 ≤ 2 回、stats 読み・HB・operator 再起動・probe・poll・昇格・ack・永続の全順序。旧版開始 12,856,184 状態／能力あり開始 3,257,356 状態）。③ **可用性の代償（§I-2.7 の「混在 roll の代償」、§I-3 O4.2 (b) の「operator 停止中の再起動」）**: 混在 roll の間、master の失敗で**後継候補が旧版の slave だけ**の partition は、能力ありの slave（その pod が新 image で再起動し settle を満たした node）が現れるまで masterless のまま（flared を先に roll する順序で、その roll が終わるまでが上限）。operator の停止中に member の pod が再起動した partition は、operator が戻って HB が届くまで（その間 M は lease 切れで止まったまま）再開しない。④ **argued のまま残るもの**: 実時間（RPC の往復・時計の粒度）、複数 partition・複数の X、flared が `operator_seen_at` を再起動で失い `OPSEEN -`（never）を返す実装（C++ cutter で固定）、K8s の CAS の意味。**旧版の waiver の TOCTOU は探索で閉じた（waiver を廃止したので窓が無い）**。

## I-0 範囲訂正（ユーザー確認 2026-12-13）と、撤回するもの

**ユーザーの確認**: 「基本的に operator からの疎通で生き死にをきめていて、疎通できない master がいたら切り替えるでいいよね。spec の方が正しい」。`spec.md` 規則 12 が正:
operator から疎通できない node は down にし、master なら**疎通できる slave を昇格**する。operator が**どの node にも届かない**ときは何もしない（alert のみ）。

**誤読の訂正**: 12/12 の「到達できないノードを master にしちゃだめ。停止、回復後復帰」は、**到達できない旧 master 自身を master として動かさない**（停止させ、回復後に slave として復帰させる）意味だった。コーダーはこれを「新 master の昇格を止める」と読み、改訂 4 で昇格に fence 証拠（E1/E2/E3）を要求して証拠が無ければ partition を無 master のまま止める設計にした。**これを撤回する。**

| 撤回するもの（改訂 4） | 理由 |
|---|---|
| 昇格を fence 証拠（E1 旧 holder の fence 報告 / E2 旧 incarnation の終了 / E3 人の attest）で止めること、`fencing` 状態で partition を無 master にすること（§3.7、§3.8、§5.1〜5.2 の CAS#1→証拠→CAS#2、§0.2 の保証 G、§3.7.5 の可用性の代償、Q-T2・Q-T15） | 規則 12 に反する。到達できない master を**昇格で待たせる**のでなく、**旧 master 側を止める**のが意図 |
| V-T13 を「必須のゲート」とすること（E2(b) の kubelet 終了報告の仕様 §3、`podUid` 束縛、`podStops`） | 昇格が証拠を要求しないので不要。人の判断（E3）も不要 |
| 「可用性コストを承認」の記録 | 誤り。コストは発生しない（昇格は今のまま） |
| 台帳 `status.masterTerms` の 2 相の状態機械（`active↔fencing`）と CRD への宣言、窓への CAS#2 の追加（V-T6・D5） | 昇格を待たせる目的が無くなった。term の直列化は §I-2 の通り、既存の node map のコミット（比較して置換）で足りる |
| `ack`（boot nonce の echo）を map の Master 行に載せること | 「今回の boot の後に operator が決めた」の確認は、**live の lease 更新**（§I-3 O3）が担う |
| 全 copy の確認・peer の「競合なし」応答（改訂 2〜3）、署名（付録 A・B） | 改訂 4 で既に廃止／不採用 |

**残すもの**: term（freshness marker）を map に載せること、`T > F` の厳密な比較（再起動した旧 master は再主張しない）、stale map の拒否（R1）、永続の順序、ratchet、脅威モデル（§0.1。非悪意の障害）。

## I-1 目的と保証（この版の主張）

**守るもの**: operator から確認できなくなった旧 master が、**master として書き込みを受け続けない**こと。止まった旧 master は、回復後に slave として復帰する。

**保証（G′）**: §0.1 の脅威モデルの下で、
1. **再主張しない**: copy は、永続した term の floor `F` より**厳密に大きい** term の割当（かつ live の lease）でしか Master にならない。再起動・古い map の再生・遅れた割当では、旧 term の下で Master に戻らない。
2. **自己降格の上限**: Master は、operator の lease 更新が `T`（§I-4。既定 12 s）届かなければ、書き込みを受けるのを止める（読みは今のまま。Q-U2）。
   ただし operator が**全体として不通**（規則 12 の「どの node にも届かない」）で、partition の**全 member が答え、全員が operator 未接触**と確認できたときだけ、短い期限つきの許可（resume lease）で再開する（§I-3 O4）。確認できない（member が答えない・1 つでも operator に接触されている）ときは止まったまま。
3. **higher term を見たら即降格**: map・lease 更新・peer・handshake のどれかで自分の term より高い term を見たら、書き込みを止め、新しい map に従う（forward か拒否）。

**保証しないこと（正直に）**:
- **二重 master が一瞬も起きないこと**は保証しない（昇格は証拠を待たない＝規則 12。窓の上限は §I-4、残る経路は §I-4.3）。今は窓が**無制限**で、これを**上限つき**にするのが P7。
- 旧 master が受けて未複製の書き込み（async replication の損失）は今のまま。
- 悪意ある偽造・認証は範囲外（§0.1）。

## I-2 promotion と term の発行（operator）

1. **昇格は規則 12 のまま**: 疎通できる slave を昇格する（`handleFailoverWithPromotionSingleKey` 等。`unhealthyMastersKept`、`UnreachableNode` の「全 node 不達なら何もしない」ガード、`PromotionEvidence` の選び方）。**証拠ゲートも V-T13 の前提も付けない。** P-1〜P-8（preimpl §4）の昇格の経路は**挙動を変えない**。
2. **term の発行（freshness marker）**: partition p の **Master の node key が変わる**とき、または **Master の incarnation（`boot_nonce`）が変わった**（再起動した）とき、operator は p の term を `R = max(map の term[p], 観測した master_term_seen[p]) + 1` にする。変わらない間は同じ term。Master 行は `term=<R>` を持つ（旧 flared は末尾項を読まないので互換。V-T1）。
3. **直列化は既存のコミットで足りる**: すべての Master の変更は `commitClusterState` → `mergeClusterState`（node map の比較して置換、`Main.lean:2600-2660`）を通る。term はその**同じ 1 回のコミット**で Master 行と一緒に確定し、map と ConfigMap に載る。**別の台帳・2 相の CAS・fence 証拠待ちは要らない**（**ledger CAS は落とす**）。理由: 目的が「昇格を止める」でなく「旧 master に新しさを伝える」だけになり、term に求める性質は
   (i) 単調（`max(...)+1`、観測値 `master_term_seen` を読むので ConfigMap の巻き戻しでも下がらない）、
   (ii) Master が変わるたびに増える（コミットの 1 点で比較する）、
   の 2 つだけ。同じ term が 2 つの node に出ても、**昇格の可否に影響しない**（昇格は待たない）。重複は rule 13 の既存の検知（§I-5）で down になる。
   *落とした理由のまとめ*: 台帳は「新 holder を出す前に旧 holder の停止を待つ」ための排他の点だった。待たないので不要。残すと CRD の宣言・leader 世代・窓の予算（V-T6）の費用だけが残る。
4. **再起動**: operator は stats の `boot_nonce` の変化で Master の再起動を検出し、**同じ node を Master のまま term を +1** にして map を出す（新 term になるまで再起動した master は §I-3 O2 により書き込みを受けない。待ちは「次の tick＋stats 1 回」＝最大 約 5 s。今は再起動が戻ればすぐ書ける）。
5. **観測値**: operator が既に定期的に読む stats に `STAT master_term_seen_<p>`（F の最大）を足し、到達できた copy の最大が map の term より大きければ発行の基礎にする（`R` の `max`）。**台帳が戻ったと判断して halt する規則（旧 §5.2 / Q-T10）は不要**（term は max で単調にする）。
6. **ゲート（`count_cap` 型）**: 旧 §6.2 の S1 のとおり、全 pod が `term_cap`（と `lease_cap`）を報告するまで term と lease を出さない。実行時フラグは作らない。ratchet（§6.1）は維持する。

7. **昇格前の settle（改訂 6。証拠ゲートではない）**: operator は node ごとに `hb_since`（その node への heartbeat（§I-3 O3）が**連続して成功し、連続する 2 回の送信間隔が `S − RPC 打切り` 未満**である最初の時刻。1 回でも失敗・間隔超過で `now` に戻る）と `hb_last`（最後の**有効な** HB の送信時刻）を持つ。**既存 copy の昇格**（未計画の failover P-1・P-7、masterless の補充 P-2・RecoveryRefill。V-U6）とき、昇格させる node の `now − hb_since ≥ W`（既定 **W = 3 s** ＝ resume lease の長さ V＋余裕。§I-4.2.1）**かつ `now − hb_last < S − RPC 打切り`（改訂 9: recency）**を要求する。recency が無いと、HB が止まって久しい node でも `since` が古ければ通る（改訂 8 の抜け。`UnitTestsMasterTermRace` の RC-4 の探索が二重書込の例を見つけた。対照つきで固定）。満たさない slave は昇格の候補にしない（次の tick に再評価）。
   - **通常の昇格は遅れない**: master の失敗の連続 3 tick（約 10〜15 s）の間 slave が継続して届いていれば `hb_since` は十分古い。遅れるのは「slave が直前まで operator に届いていなかった・heartbeat が途切れた」ときだけで、最大 W（約 1 tick）。
   - **能力と旧版（改訂 8。P1）**: settle は「X が operator の heartbeat を**更新してから応答する**能力（`lease_cap ≥ 1`。§I-3 O3.1）で受けている」ことを要る。`hb_since` に数えるのは**有効な `HB` 応答（O3.1 の検証を通ったもの）だけ**で、`op_error`・`VERSION`・不正な応答では進まず戻る。X の能力で次のとおり分ける（`settleRequired`）:
     | X の能力（operator が stats の `lease_cap` で知る） | ゲートの状態 | settle |
     |---|---|---|
     | `lease_cap ≥ 1`（能力あり） | 任意 | **要る**（`now − hb_since ≥ W`。満たさなければ候補にしない） |
     | **未知**（stats が読めていない・`version` 行が無い・読みが 10 s より古い。operator 再起動直後・stats 失敗） | 任意 | **要る**（fail closed。X に HB を送り、**有効な HB 応答**が来れば能力ありと確定。**`ERROR`（`op_error`）は何も確定しない**: 未知の opcode と引数不正が同じ `ERROR` で区別できないため（P1-b）。stats が読めて旧版と分かるまで未知のまま候補にしない） |
     | **旧版**（stats を**読めて**（`version` 行あり。読みが 10 s 以内）`lease_cap` が無い・0） | 任意 | **満たせない＝昇格の候補にしない**（改訂 10: waiver の廃止。旧版は有効な HB を返せないので `hb_since` が進まない。次の根拠・代償） |
     - **旧版の後継は昇格しない（改訂 10。waiver の廃止）**: 改訂 9 までは「旧版が member なら M の `repl_lease_query` が `op_error` を受けて再開しないので settle が守るものが無い」として旧版の後継の settle を免除した。この免除は **stats の読みと昇格 commit の間に X が新 image で再起動すると崩れる**（X は能力ありになり M の poll に stale と答え、operator は旧版の分類のまま X を昇格する。reviewer の P1）。operator は読みと commit を原子的にできず、分類を再読しても読みと commit の間は残る。**免除をやめる**: 旧版の X は有効な HB を返せない（`op_error`）ので settle を満たせず、候補にならない。分類の読みと commit の競合が**そもそも昇格の可否に効かない**（旧版か能力ありかで昇格の経路が分かれない）。X が昇格の途中で新 image に再起動しても、昇格には新 image への有効な HB を W 秒連続で要り、その間の M の poll は X の `never`（O4.2 (b)）を unknown として止まる（`UnitTestsMasterTermRace` RC-5〜RC-9。波及する穴＝能力ありの node の再起動も同じ (b) で閉じる。RC-6）。
     - **混在 roll の代償（改訂 10。可用性）**: 旧版の slave だけが後継候補の partition で master が失敗すると、**能力ありの slave が現れるまでその partition は masterless のまま**（今までは旧版でも昇格した。規則 12 の昇格を一時的に止める唯一の場合）。**いつ・どれだけ**: (1) 混在は flared の roll の間だけ（展開順は flared → operator HB → 全 pod が `lease_cap` を報告した後に term・lease。§I-7.1 S2）。ゲートが閉じている間は M に lease が無く、昇格を止めても守るものは無い（止まるのは可用性だけ）。(2) その partition の slave の pod が新 image で再起動すると、stats（≤ 10 s）→ 有効な HB → W = 3 s の settle で最大 約 1〜2 tick で昇格できる。上限は**その partition の slave の roll が終わるまで**（StatefulSet の順次 roll では 1 pod あたりの再起動・Ready の時間。flared を先に roll すれば operator の更新を待たない）。(3) **roll 自体が「全 partition に master がある」ことを待ってから slave の pod を再起動する設計だと詰まる**ので、roll が slave の pod の再起動を master の有無で止めないことを S2 の E2E（`term-mixed-version`）で確認する（Q-U14）。(4) master が失敗しない通常の roll では影響が無い。(5) 同時に旧版が member の partition の M は再開しない（O4.2）ので二重書込は無い。**選ばなかった案**: ゲートが閉じている間だけ旧版の後継を免除する案は、ゲートが読みと commit の間に開く窓が残る（時間の論証だけで、探索で閉じない）ので採らない。
     - **旧版の M（lease を持たない）**: M は止まる契機が無く resume も無い。M が旧版・X が能力ありのときは settle を**要求しても害はない**（最大 W の遅れ）が、守るものが無い。M の能力が未知のこともある（M は不通）ので M の能力は条件にしない（X の能力だけで決める）。
     - **Terminating の旧版・NotReady**: 能力の判定は最後に読めた stats の値（operator のメモリ。10 s を超えた読みと再起動で未知に戻り fail closed）。
   - これは**証拠の待ちでなく「旧 master が peer の鮮度を観測する時間」の確保**。規則 12（届く slave を昇格）の意味は変えない。対象外は **計画的な交代（`drainProven` の handover。P-5。旧 master は降格 map を適用・確認済み）と、新 partition の最初の master（旧 master が無い。`firstMasterOfNewPartition`）だけ**。masterless の補充は対象に**含める**（V-U6: master 行は先の failover で外れているが、pod が不在でも process が生きている M があり得る）。graceful drain（P-4）は未計画と同じ関所を通る。
   - **挿入点（V-U6）**: 昇格の commit の関所 `commitChecked`（`Main.lean:2960`）の `promoted` 算出（`:2975`）の直後。違反は既存の `refusePromotion`＋`promotionAbortedRef`（pass 全体を commit しない。降格だけが入って masterless になることは無い）。窓の `windowFastCommit`（`:2924`）は precompute の判定を使い、in-memory の `hb_since` を再確認する。handover の retry commit（`Handovers.lean:1990`・`:2432`）は非 proven のときだけ再確認。TCP の登録（`Reconciler.lean:538-560`）は p0 の最初の master だけなので不要（既存 copy を昇格しないことを試験で固定）。
   - operator 再起動・leader 交代で `hb_since` は失われる（再び W 待つ。W は 1 round 後に満たされるので最大 約 1 interval の遅れ）。pod 一覧の取得失敗の round は `hb_since` を捨てる（fail closed）。この間に昇格が遅れるのは operator の再起動と master の故障が重なったときだけ。

8. **昇格 member ゲート（改訂 7。V-U5。改訂 9: restart 越しに永続化）**: partition p の旧 master M の行を置き換える昇格（failover・drain・補充）では、候補 X が M の**実際に適用した map の p の member**であることを operator が保証できるときだけ候補にする。保証できないときは候補にしない（**fail closed。現 map への代用は無い**）。
   - **記録（永続。node map の ConfigMap の data key。map を書く同じ更新に載せる）**:
     - `member_since[p][X]` = X が p の member（master・slave。状態を問わない）に**最後に入った** map version。X が p に加わる map を commit する**同じ ConfigMap の 1 回の更新（resourceVersion の CAS）**で書く（map の配信より前に必ず永続済み。更新が失敗すれば map も出ない）。member でなくなったとき行を消す（再加入は新しい version）。継続して member の間は変わらない。
     - `ack_floor[M]` = operator が確認した M の `applied_map_version` の**下限**（`max` で単調）。heartbeat の応答の `applied_map_version`（§I-3 O3）が上がるたびに **1 tick 以内に** CAS で書く（遅れ・競合の再試行はあってよい。遅れた分は下限が低くなる＝安全側）。**M に lease を最初に出す**（M が p の Master になった map の version 以上を ack した）**前に `ack_floor[M]` を永続する**（lease を持つ M には必ず永続の下限がある。ratchet）。
   - **判定**: `F = max(永続の ack_floor[M], 今の ack[M])`（`ack[M]` は operator のメモリ上の直近の応答。再起動で失う）。X が候補になるのは **`member_since[p][X]` が有り、かつ `member_since[p][X] ≤ F`** のとき。`F` が無い（永続が無く未 ack）・`member_since` が無い・`F` より新しい X は候補にしない。
   - **連続性補題**: X が今 member で `member_since[p][X] ≤ F ≤ A_M`（`A_M` = M が実際に適用した map の version。M の同じ incarnation で単調。`F` は M が応答で申告した値の下限）なら、X は `[member_since, 今]` のすべての map version で member だったので、**M の適用済みの map（version `A_M`）の member**。→ O4.2 の member 集合（M の適用済み map の p の master・slave）に入り、**M の resume check の poll は必ず X に届く**。`F` が `A_M` より小さいことは安全側（候補が減るだけ）。M が再起動した別 incarnation は O2(b) で live の lease なしには Master にならず resume check の対象でもない（旧 incarnation の `F` は使われない）。
   - **operator 再起動・leader 交代**: メモリの `ack[M]`・`hb_since` は失う（`hb_since` は W 待つだけ）。`member_since`・`ack_floor` は ConfigMap から**起動時（leader なら lease 取得後、最初の heartbeat・昇格の前）に読み直す**。**M が不達でも永続の `ack_floor[M]` で判定する**（M が起動時に答えれば `ack[M]` で下限が上がる）。永続した下限は M の最終 ack より低いことはあっても高いことは無い（ack の後に書くため）。**古い leader の遅れた書き込み**: 昇格 commit は同じ ConfigMap の CAS なので、ゲートは **CAS の基点にした snapshot**（`member_since`・`ack_floor` を含む）で評価する。他 leader が `member_since` を更新していれば CAS が失敗し、読み直して再評価する（V-U9 で `commitChecked` が評価した状態と CAS の基点が同一であることを確認する。S0b）。
   - **永続が無い・失われた場合**（ConfigMap の data key が消えた・復元で戻った・ratchet の前に lease が出ていた等）: `ack_floor[M]` が無く M が不達 → **候補なし**（failover は今の keep 規則 `unhealthyMastersKept` で M を master のままにし、補充は masterless のまま CRITICAL `PromotionBlockedMemberStateLost`。M が答えれば `ack[M]` で解ける）。M の再開を別に閉じる必要があるが、`F` が定まらない限り昇格しないので窓は開かない。**nodeMapVersion が node の申告する `applied_map_version` より小さい**（ConfigMap が巻き戻った。復元）ときも全候補を止める（alert）。人の手での解除の経路は Q-U15。
   - **例外**: X が `Mem(F)`（`F` 時点の p の member）の外でも、`Mem(F) \ {M}` の**全員が dead（pod 不在または dead key）**なら許す（その場合 M の resume check は「全 member が応答」を満たせず再開しない）。`ack_floor` が確定しない場合は例外も使わない（`Mem(F)` が定まらない）。
   - **代償**: M が operator から切れている間に追加・Active になった slave、および M の ack が永続される前に追加された slave は昇格できない（M が最後の heartbeat の直前まで健全なら窓は約 1 tick。永続の遅れは 1 tick 以内）。候補が無いときは failover は今の keep 規則で M を master のままにし、補充は masterless のまま CRITICAL を出す。昇格の関所は §I-2.7 と同じ `commitChecked`。**書き込み量**: `ack_floor` は ack が**上がったとき**（map の version が上がり M が ack したとき）だけ、`member_since` は member の追加・削除のときだけ。静止状態では書かない。

## I-3 flared の規則（旧 master 側。P7 の核）

状態（partition p ごと）。**永続**: `term_floor` F、`floor_holder`（旧 §3.1。`held_term` は不要になったので**削除**）。置き場所は V-T2 の推奨（`flare_repl_meta` 列族）。破損は `term_unknown`（Master にならない）。
**メモリ**: `serving_term[p]`、`lease_deadline[p]`（単調時計 `CLOCK_BOOTTIME`。壁時計に依存しない）、`authority_state[p] ∈ { undecided, ok, lease_lost, refused(reason) }`、`boot_nonce`。

**(O1) stale map**: 旧 R1 のまま。`T_p < max(F, term_seen)` の map は p について適用しない（`STALE_TERM`、`master_term_stale_total`++）。F>0 の partition で term の無い Master 行も `T_p = 0` として stale（ratchet）。

**(O2) Master の適用**: 自分が p の Master 行で、次の**すべて**を満たすときだけ role を有効にする。
- (a) **`T > F`（厳密）**。`T == F` は `refused(no_reclaim)`。再起動した旧 master・同じ term の再送・古い map の再生は、ここで止まる。
- (b) **今回の boot の後に operator から live の lease 更新（O3）を p・T について受けた**。受けるまで `undecided(no_lease)`（拒否でなく待機）。stale な map だけでは Master にならない（旧 `ack` の役目）。
- (c) 既存の検査（`promotion_forbidden`、partition binding、P6 の `left_guard` / `left_pending`）。緩めない。
- 通ったら `F = T` と `floor_holder` を**role の遷移と同じ synced batch**で永続してから有効にする（旧 §3.4）。**peer の応答は条件にしない。**
- **legacy の初回採用**（F=0 で term を知らずに serve 中の Master が、自分を Master とする T≥1 ＋ lease を初めて受ける）: serve を止めずに `serving_term = T`、F = T を永続する（旧 R3 の例外。保持者が変わらない）。

**(O3) operator heartbeat と lease**（改訂 6: heartbeat を**全 node** に送る）: operator は**専用の 5 s 周期（pass の所要に依らない。V-U7）で、IP のある cluster の全 pod（Ready・NotReady・Terminating を含む）に** `repl_operator_heartbeat <leader_epoch> <map_version> [<p> <term> <lease_ms> ...]`（新しい text op。旧 flared は `op_error`）を送る。末尾の `<p> <term> <lease_ms>` の組は、**その node が今の map で Master である partition** にだけ付く（＝従来の `repl_master_lease`。Master でない node・down・proxy には付けない）。応答は `HB <seen_epoch> <seen_seq> <applied_map_version> <operator_seen_age_ms> <serving_term_p...> <authority_state_p...> <boot_nonce>`（`applied_map_version` は昇格 member ゲートの `ack[M]`（永続の `ack_floor[M]` の元。§I-2.8）。
- **heartbeat と probe の関係（V-U7）**: 今の probe（`probeNodeReachable`、`version` を送り `VERSION ` を受ける。1000 ms の deadline。Ready・非 Terminating の pod だけ、5 s ＋ pass の所要ごと）を heartbeat に置き換えるが、**`UnreachableNode.step` に渡す集合は今のまま（Ready かつ非 Terminating）**にし、`step` は heartbeat の round ごとに 1 回呼ぶ（意味は「連続 3 round の失敗」のまま）。NotReady・Terminating の結果は `hb_since`・`acked_version` だけに使う（広げた集合を `step` に渡すとガードの判定が変わる。試験で固定）。**能力ありの node（`lease_cap ≥ 1`）には HB を送り、成功は O3.1 の検証を通った有効な `HB` 応答だけ**。旧版と確定した node には今のまま `version` の probe を送る（`op_error` を出す HB を旧版に送り続けない）。pass の所要が長い（> 約 1 s）と今の周期では `gap < S − 1` が崩れ昇格が settle を満たし続けられないので、heartbeat は pass から切り離す。Terminating の master にも送る（送らないと drain guard が残した master が lease 失効で止まる）。
- **「到達」と「鮮度の証拠」を分ける（改訂 8。P1）**: 旧版の文は「probe と heartbeat は同一 RPC なので、到達と `operator_seen_at` の更新が一致する」としていたが、`op_error`（未知 op・引数不正）は**更新の前に返りうる**ので、「flared が答えた」と「node が fresh になった」は一致しない。次の 2 つを別の述語にする（Lean の `reached` / `freshEvidence`）:
  - **`reached`（生存。`UnreachableNode.step`・`deferMasterDown` の streak 用）**: 今と同じ意味（flared が答えた）。能力ありの node では有効な `HB`、旧版・未確定の node では `VERSION ` または `op_error`。**streak の意味は変えない**（応答のある生きた process を落とさない。今の挙動）。
  - **`freshEvidence`（§I-2.7 の `hb_since`・settle・§I-3 O4 の resume の根拠）**: O3.1 の検証を通った有効な `HB` **だけ**。`op_error`・未知 op・引数不正・`version`・形式不正・打切りはすべて**数えない**（`hb_since` を `now` に戻す）。
  - 方向: `freshEvidence ⇒ reached` は成り立つが逆は成り立たない。**逆が成り立たない側（答えたが fresh の証拠でない）は安全側**: その node は昇格の候補にならず（settle 不成立）、failover の対象にもならない（生きている）。**危険な方向（operator が fresh と数えたが node は更新していない）は、有効な `HB` が「更新後」の age を持つことの検証で排除する**（O3.1）。
- 各 node は heartbeat を受けるたびに、**引数の検査に通った後、応答を書く前に** `operator_seen_at = now_boottime`（`CLOCK_BOOTTIME`、時計の同期は要らない）を更新する（flared の順序: **検査 → 更新 → 応答**。応答の `operator_seen_age_ms` はその更新の直後に測る。O3.1）。検査に通らない要求（引数不正・未対応の op）は更新せず `op_error`。**どの leader（古い leader を含む）の heartbeat も fresh とする**（止まる側＝安全側）。`operator_seen_age = now − operator_seen_at`。受信のたびの永続化は無い（メモリのみ。再起動直後は「起動後に一度も受けていない」＝`never`（改訂 10: OPSEEN は `-`）。**resume check は never を stale でなく unknown として扱う**（O4.2 (b)）。旧 master 自身の再起動は O2 が別に止める）。
- **(O3.1) 有効な HB 応答の定義と能力ゲート（改訂 8。P1）**:
  - **応答の形（改訂 9: 保存値）**: `HB <seen_epoch> <seen_seq> <applied_map_version> <operator_seen_age_ms> <serving_term_p...> <authority_state_p...> <boot_nonce>`。operator は要求に `leader_epoch`（leader の世代。単調）と `hb_seq`（その epoch 内で operator が node ごとに単調に付ける送信番号。1 から。**同じ (epoch, seq) を 2 回送らない**。再送は新しい seq）を付ける。**応答の `seen_epoch`・`seen_seq` は要求の echo でなく、node が更新によって保存した last-seen の (epoch, seq)**（下の契約）。
  - **有効な応答（`validHb`）の条件（operator が検証する。すべて）**: (1) 行頭が `HB ` で全項目が形式どおり、(2) **`seen_epoch`・`seen_seq` が、送った `leader_epoch`・この要求の `hb_seq` と一致**（node の保存値。echo ではない。別 round・別 epoch・遅れた応答・更新しなかった node は一致しない）、(3) **`operator_seen_age_ms` が数値で `≤ RPC 打切り（1000 ms）`**（node が**更新した後**に測った age。更新前に応答を書いた実装・更新しない実装は、前回の更新からの age（大きい値）か `-`（一度も無い）を返すので弾かれる）、(4) 受信までの RPC が打切り内。1 つでも欠ければ**無効**で、`freshEvidence` に数えない。
  - **flared の順序（契約。S2 の cutter test で固定）**: node は**1 つの構造体 `{key = (epoch, seq), at}`** を持つ（mutex か seqlock。key と `at` が割れて見えない）。`repl_operator_heartbeat` の handler は、(i) 引数を検査し、(ii) **同じ臨界区間で** `at = now_boottime` と `key = lexmax(key, (epoch, seq))`（辞書順の max）を更新し、(iii) **その同じ snapshot から** `seen_epoch`・`seen_seq`・`operator_seen_age_ms = now − at` を読んで応答を書く。(ii) の前に応答を書かない。応答の値は**保存値から作る**（要求の引数を直接 echo しない。cutter で「更新を無効にした stub が保存前の値を返す」ことを検出する）。`repl_lease_query` は同じ構造体の `at` を読む（更新しない）。
  - **「この request が更新した」の証明**: operator は `stored == (自分の epoch, この seq)` のときだけ受理する。key は更新でしか変わらず、(epoch, seq) は node ごとに 1 度しか送らないので、`stored` がこの seq に等しいのは**この request の更新が済んだとき**に限る（直前の別 HB で age が小さくても、key が別なので一致しない。reviewer の場面は旧チェックを通り新チェックで棄却される。`UnitTestsMasterTermHB` HB-3b）。`age` は同じ snapshot から測るので、別の更新（より後の seq）が `at` を進めていても `at` は**この request の更新以降**。
  - **同時の HB**: operator の同一 epoch の HB（seq 5・6）が並行に node に届くとき、node は key = (e, 6)（max）を保存する。seq 5 の応答が 6 の更新の後に作られれば `stored = 6 ≠ 5` で**棄却**（保守的。次の round で新しい seq を使う。次の round の応答は一致する）。seq 5 の応答が 6 の更新より前なら 5 で受理。**遅れて届いた古い seq（3）**は `at` を進める（operator との本物の接触。stale と見られる方向には動かない＝安全側）が key は戻らない（応答は棄却）。**別 epoch の leader**（新しい leader の HB）は key を (e+1, 1) に上げ、古い leader の HB の応答は一致せず棄却される（旧 leader は昇格の判断に使えない）。node の再起動で key・`at` は初期化（`age = ∞`）。
  - **能力ゲート（`lease_cap`）**: `STAT lease_cap <n>` を出す flared は、**n ≥ 1 のとき上の契約（HB の検査→更新→応答と `repl_lease_query`）を実装している**ことを宣言する。`term_cap`（term の適用）とは別の能力（両方がゲートの条件。§I-7.1 S0b・S2）。operator は毎 tick 読む stats（既存）で node ごとに **能力あり / 旧版 / 未知**を分類する（改訂 9。P1-b）:
    - **`op_error` は分類に使わない**。flared は未知の opcode にも**引数不正にも同じ `ERROR`**（`result_error`）を返す（`op_parser_text_node.cc:181` の既定分岐 → `op_error::_run_server` → `result_error`、既知 op の `_parse_server_parameters` 失敗も `op.cc:73` で同じ `result_error`。`op.h:169` で "ERROR"）。**同じバイト列で区別できない**ので、新版の壊れた・誤設定の node を旧版と誤認して fail-open する。
    - **旧版 = stats を読めて `version` 行があり（`op_stats.cc:154`。`lease_cap` より前から有る行）、`lease_cap` が無い、または 0**。**能力あり = `lease_cap ≥ 1`**。**未知 = stats が読めない・`version` 行が無い（途中で切れた・flared の stats でない）・読みが 10 s より古い**。
    - 未知の node でも HB を送ってよい（**`ERROR` を返しても害は無い**。分類は変わらない）。**有効な HB 応答（保存済み key の一致）だけが未知を能力ありに上げる**（その応答を作れるのは契約を実装した flared だけ）。`ERROR`・`VERSION`・形式不正・打切りは**未知のまま**（候補にもならず、旧版にもならない）。
    - 未知は fail closed: settle を要求し（`ERROR` では満たされない）、M の resume の member に未知がいれば再開しない。stats が読めれば次の tick で解ける。
  **未知は能力ありと同じ扱い（要求は厳しい側）**: HB を送る。**stats が `lease_cap ≥ 1` と報告するのに HB が `op_error`・無効を返す node**は契約違反で、`freshEvidence` に数えず（昇格の候補にならない）、`reached` にも数えない（能力ありの node は有効な `HB` だけが応答として数えられる。`op_error` で生存扱いにしない）とし、alert `heartbeat_contract_violation` を出す。
  - **旧版の node への影響（まとめ。試験 `UnitTestsMasterTermHB` で固定）**: (a) **鮮度の証拠にならない**（`hb_since` は進まない）。(b) streak は今のまま（`version` の probe）。(c) **旧版が member の partition の旧 master は再開しない**（`repl_lease_query` が `op_error` → unknown。O4.2 (a)）。(d) **旧版の後継は昇格しない**（改訂 10: waiver の廃止。有効な HB を返せず settle を満たせない。§I-2.7 の混在 roll の代償）。(e) 旧版には term も lease も出さない・Master 行を出さない（§5.4 の既存規則）。
  - **展開順（§I-7.1 の S2 と整合）**: ① flared（`lease_cap` を出す。HB・`repl_lease_query` を答えるが、operator が使うまで何も変わらない）を全 pod へ。② operator の heartbeat（S2）。operator は stats で能力ありと確認できた node にだけ HB を送り、旧版には `version` の probe を送り続ける（**operator を先に出しても旧版に害は無い**。HB を送らない）。③ 全 pod（と standby・image 表）が `term_cap` と `lease_cap` を報告し `unknown` が空になってから term と lease を出す（ゲートが開く。この前は M に lease が無く resume も fence も無い＝今と同じ）。**途中の混在の間は保護が無い**（旧版の master は今と同じ。その間の規則 12 の昇格は settle なしで今と同じ待ち）。
- lease の更新（下記）は、この heartbeat の Master 向けの組。
- flared は heartbeat の組 `<p> <term> <lease_ms>` について、`term == serving_term`（または O2 の適用待ちの term）かつ `term >= F` のとき、`lease_deadline = now_boottime + lease_ms` に更新する。`term < F` は無視。`term > serving_term` で自分が Master でないとき（map より先に届いた）は何もしない（map を待つ）。
- operator が lease の組を付けるのは「**今の map で p の Master である node**」だけ（heartbeat 自体は全 node）。Master でなくなった node（down・proxy・slave）には送らない。→ 昇格後、旧 master は更新を受けなくなる。
- lease は**静止状態でも毎 tick 送る**（node map は収束すると再配信しない＝`Main.lean:2608-2620` のため、map の再配信には依存できない。V-U1）。
- 書込関所: `pre_proxy_write` で `authority_state == ok` かつ `now_boottime < lease_deadline[p]`。**追加費用は atomic load 1 回＋`clock_gettime`（vDSO）1 回**（数十 ns。write 1 件の RocksDB の sync 書き込みに比べ無視できる。実測は V-U2。許容できなければ 100 ms 周期の timer thread が bool を倒す形に変え、残る窓に +0.1 s）。pause（SIGSTOP・VM 停止）から復帰した直後の最初の write でも deadline を見るので、**停止中に切れた lease で書き込まない**。
- lease を一度も受けていない copy（F=0 の legacy、gate が閉じている間）は関所を足さない（今と同じ。ratchet は「lease を一度受けた Master は以後 lease 必須」）。

**(O4) lease が切れたとき**（`now >= lease_deadline`。改訂 6 で全面改訂）:
1. **止まる**: 書き込みの受け付けを止める（`authority_state = lease_lost`。write は `proxy_request_error_partition`。map が自分に新しい Master を示していればそこへ forward、未取得なら拒否）。**この状態が既定で、自動では解けない**（下の 3 つだけが解く）。
2. **再開の条件（resume check）**: 旧 master M は 1 s ごと（P = 1 s、各 RPC の打切り 1 s）に partition p の **member 全員**へ `repl_lease_query <p>`（新しい text op。応答 `OPSEEN <age_ms|-> <seen_term> <seen_map_version>`、既存の peer 接続）を投げる。**member 集合 = M が実際に適用した最新の map の p の master と slave（状態を問わない。自分を除く）**。operator は昇格の候補をこの集合に**入ると保証できる X だけ**に限る（§I-2.8 の連続性補題。operator 再起動・leader 交代・M 不達でも永続した `member_since`・`ack_floor` で判定する。保証できなければ昇格しない）。**V-U5 の結論**: 昇格候補が必ずこの集合に入るとは言えない（M の map が古い・`lastMasterOf` の ex-master・Prepare の slave。`lastMasterOf` は配信されず、flared に cluster 内の複製の相手の台帳は無い）ので、「M の複製の相手」の句は**削除**した。代わりに **operator が昇格の候補をこの集合に限る**（§I-2.8 の昇格 member ゲート）。p 以外の node（他 partition・proxy）には問い合わせず、判定にも使わない（昇格の候補になれず、答えが安全を増やさない。unknown が増えて止まる回数が増えるだけ）。
   **再開してよい**のは、**1 回の poll で次の全部が成り立つとき**（`resume ok`）:
   - (a) member の**全員**が**有効な `OPSEEN` を返した**（自分を除く。1 つでも未応答・打切り・接続不可・**`op_error`（`repl_lease_query` を知らない旧版）・形式不正** = **unknown = 再開しない**。**旧版が member に 1 つでも居る partition は再開しない**。§I-3 O3.1）
   - (b) 全員の `age_ms ≥ S`（S = 8 s。operator に S 以内に接触されていない）。**改訂 10: 応答の `age_ms` が `-`（その node は起動後に operator の HB を一度も受けていない＝`never`）は stale でなく unknown ＝ 再開しない**（改訂 9 までは `age = ∞` ＝ stale）。理由: 再起動で `operator_seen_at` が失われた X を stale と数えると、operator が再起動を知らないまま X の HB の streak が続き、M が X を stale と見て再開した直後に operator が X を昇格できる（旧版の後継の再起動と、能力ありの node の再起動の両方。RC-5・RC-6）。never の X は operator の最初の有効な HB で fresh になり（以後 S の間 fresh）、M は X 経由で再開できない。**代償（operator 停止中の再起動）**: operator が全 node に届かない間（operator 全体の停止・分断）、**停止の前に operator を見ていた member は実際の age が進んで stale になる**ので規則 12 の「届かない間は serving を続ける」は今のまま（M が全 member の stale を見て再開）。一方、**operator の停止中に pod が再起動した member（never）が居る partition は、operator が戻って HB が届くまで M は再開せず止まったまま**（lease 切れの後。停止の長さまで）。operator 全体の停止と member の再起動が重なるときだけの代償で、新しい node が加わった直後（最初の HB の前）も同じく unknown に倒れる。age は各 node が自分の `CLOCK_BOOTTIME` で測った**期間**で返すので時計の同期は要らない。応答の RTT 分、実際の age は報告より大きいだけなので**観測は保守側**
   - (c) 全員の `seen_term` が自分の `serving_term` 以下で、`seen_map_version` の map で自分が Master（higher term・別 Master を見たら O5 で降格確定）
   `resume ok` のときだけ、**resume lease** `resume_deadline = poll の開始時刻 + V`（V = 2 s、`CLOCK_BOOTTIME`）の間、write を受ける（`authority_state = ok_resumed`）。**poll を 1 s ごとに繰り返し、`resume ok` が続く限り deadline を延ばす**。次のどれかで**直ちに**止まる: 1 つでも fresh（`age < S`）・unknown・higher term が出る／`resume_deadline` が過ぎる（poll の thread が止まった・pause したときも deadline で止まる＝fail closed）。write 関所は lease のときと同じ「bool ＋ deadline」の読み取り（追加費用なし）。
3. **lease が再び届いた**（O3 の組。operator が同じ term で M を master と見ている＝昇格は起きていない）→ 自動で `ok`（通常の lease）に戻る。operator が再接続したとき、heartbeat は全 node に同じ tick で届くので、再開中の M は fresh な peer を見て短く止まり、M 自身への lease で復帰する（止まる時間は最大 約 1 tick。§I-4.4）。
4. **単独 master**（M の map の p に自分以外の master・slave が無い）は降格しない（昇格が起きえない。`unhealthyMastersKept` と同じ）。
5. **peer の応答は「止める」方向にだけ権限を持ち、再開は resume lease（短い・poll ごとに更新・fail closed）が持つ**。応答が偽でも（脅威モデル外）、誤った stale の応答が 1 つあっても、別の member が fresh と答えれば止まる。**応答が欠ける・遅れるときは常に停止側**。

**旧 O4 の穴（reviewer 指摘）との対比**: 旧 O4 の「届いた peer がすべて master lease を持たない」は、**operator が slave に届いていても** master を失敗中なら成り立った。改訂 6 では slave は master lease でなく **operator の heartbeat**（O3）で fresh になるので、operator が slave に届いた最初の tick から slave は fresh。M の再開は成立しない。

**(O5) higher term を見たら**: (a) 自分の partition の Master 行の term が `serving_term` より高く別の node が Master、(b) 他の copy・slave（handshake。`repl_sync_wal` の要求の**末尾の語**に `seen_term` を足す。V-T7）が自分より高い term を知っている、(c) lease 更新が自分より高い term を示す、のいずれかで:
書込関所を閉じ、F を上げる（同じ synced batch）、通常の降格（`_shift_node_role` の経路）に入る。同じ term で別の node が Master（`duplicate_term`）は serve を止めて alert（rule 13 と同じ方向）。

**(O6) 回復後の slave としての復帰**: operator は旧 master に再び届くようになったとき、既存の経路（`node add` の再登録 → Slave/Prepare、既存の rebuild。P6 の `__flare_repl_copy_state` / continuation を再利用）で slave にする。再起動後の旧 master も、F ≥ 旧 term なので Master にならず、新しい map（term が高い）で slave として再合流する。P6 の R-FROZEN / continuation は**変えない**（旧 master の窓の間の未複製の書き込みの扱いは P6 のまま）。
**この rescope で新しく足す再接続の経路は無い。**

**R5（再起動直後）の改訂**: F>0 の copy は `undecided` で起動する。**Master の role は T>F と lease（O2）で初めて有効になる**ので、Master のまま止まった copy（`held_term` 相当）も同じ扱いで追加の状態は要らない。最初の map の version は従来どおり無条件受理（version の軸）。term の軸（O1・O2）は適用する。

## I-4 T の選び方・残る窓・今との比較

### I-4.1 検出時間（規則 12 の実装）

`UnreachableNode.lean` の既定: probe は 1 tick（5 s）ごと、**連続 3 回**の失敗で down（`monitorThreshold = 3`、`monitorIntervalSec = 5`、冒頭コメントの「~15 s」）。昇格はその次の map（同じ tick 内）で出る。NotReady 経路は連続 6 tick（約 30 s、`Main.lean:2164`）で遅い。
operator が M に届かなくなった最後の成功を `t0`（lease 更新も同じ tick・同じ経路）とすると、失敗の probe は `t0+5, t0+10, t0+15`、**down の判定と昇格 map の送信は約 `t0+15 s`**、後継の適用はその直後。

### I-4.2 T（lease_ms）

**T = (monitorThreshold − 1) × interval + 2 s = 12 s**（operator が lease_ms として配る。flared の既定値は持たない。1 つの式で閾値と interval から導き、Lean の単体試験で `T < threshold × interval` を固定する）。
- **旧 master は `t0+12 s`（lease の最後の更新から 12 s）で書き込みを止め、後継の昇格（約 `t0+15 s`）より前に止まる**（余裕 3 s）。tick が間延びしても、更新と probe は同じ tick なので比 `T / interval = 2.4 < 3` が保たれる。
- **更新が 1 回落ちても耐える**: 更新は 5 s ごとなので、1 回の欠落（`t0+10` に届く）では 12 s の期限を超えない。2 回連続で落ちると止まる（同時に operator の probe も 2 回失敗している）。
- operator 全体の遅延（tick が 12 s を超える）で健全な master が止まる件は、**全 member が operator 未接触（age ≥ S）と確認できれば resume lease で再開**される（O4）。tick の遅延が一部の node にだけ及ぶときは止まったまま（安全側）。
- 短くしすぎると誤降格（更新 1 回の欠落）、長くしすぎると後継の昇格より後に止まる。値は**式で固定**し、E2E で測る（V-U3）。

### I-4.2.1 順序の論証（改訂 6。数値つき）

**記号**: interval = 5 s、probe/RPC 打切り = 1 s、`monitorThreshold = 3`、T = 12 s（lease）、**S = 8 s**（peer が「operator に接触された」と見なす期間）、P = 1 s（M の poll 周期）、V = 2 s（resume lease の長さ）、W = 3 s（昇格前の settle）。式で固定し、Lean の単体試験で次を定理にする: `interval + RPC < S < T < threshold × interval`、`V ≥ P + RPC`、`W ≥ V + 1 s`。

**S の下限の理由**: operator の heartbeat は interval ごと。S が interval 以下なら、operator が生きていても slave は tick の合間に stale に見える。S は **interval ＋ RPC 打切り ＋ 余裕**（5 + 1 + 2 = 8 s）。**上限**は T（S ≥ T だと全員 stale になる前に lease が切れ、再開が遅れるだけ。安全側だが可用性が落ちる）。

**不変量 I（operator 側の保証）**: operator が時刻 τ に slave X の昇格 map を出すなら、X への heartbeat は `[τ − W, τ]` の間**途切れず**（連続する送信の間隔 < `S − 1 s` = 7 s）、各成功の時点で X は `operator_seen_at` を更新している（§I-2.7）。受信の間隔は送信の間隔 + 最大 1 s < S なので、**X の `age` は最初の成功の受信以降、常に < S**（途切れが無いから）。

**M 側の保証**: M が resume lease で write を受けるのは、ある poll（開始 x）が全員 `age ≥ S` と答えたときだけで、その許可は `x + V` まで。X の heartbeat の受信を h とする。
- x ≥ h なら X は fresh と答え、M は再開しない（または直ちに止まる）。
- x < h なら、許可は最大でも `x + V < h + V`。h 以降に始まる次の poll（開始 ≤ x + P）は X が fresh と答える（I）ので、M はそこで止まる。いずれにしても **h から最長 V = 2 s 後には M は write を受けない**。
- よって τ − W 以前に h（X の最初の連続の heartbeat）があれば、**M が write を受けるのは遅くとも h + V ≤ τ − W + V < τ**（W ≥ V + 1 s）。**X が master になる前に、M（再開していた場合も）は止まっている。窓は 0**（M・X 双方が M の poll に答える・届くことが前提。届かない member は unknown で、そもそも再開しない）。

**場面ごと（タイムライン。t0 = operator が M に届いた最後の tick、lease 更新の最後）**:
| 場面 | 経過 | 結果 |
|---|---|---|
| **reviewer の場面**（operator は生き、M にだけ届かない。slave S1・S2 には届く） | t0+5・10・15 に M の probe 失敗（3 回）、S1・S2 には毎 tick heartbeat。**t0+12〜13 に M の lease 失効** → poll: S1 の age ≤ 5〜6 s < S → **fresh＝再開しない**。t0+15〜16 に昇格。 | **M は t0+13 までに止まり、再開しない**。昇格（t0+15 以降）より 2 s 以上前。旧 O4 の窓（t0+12〜15）は**無い** |
| **operator 全体の不通**（t0 に全 node の heartbeat が止まる） | peer の age が t0+8 に S を超え、**t0+12〜13 に M の lease 失効**、poll で全 member の `age ≥ 8` → resume ok | **約 1 s 止まった後に再開**（規則 12「全不達なら何もしない」と同じ向き）。以後 1 s ごとに確認 |
| **operator が peer だけに先に戻る**（M にはまだ届かない） | 戻った tick の heartbeat で peer は fresh。M の次の poll（≤ P + 1 s）で止まる | M は ≤ V = 2 s で止まる。operator が M への probe を数え直す（ガード: 全 node 不達の間は streak は止まる。`UnreachableNode.step`）ので、**昇格は戻った最初の失敗 tick から連続 3 tick（約 10〜15 s）後**。§I-2.7 の settle（W = 3 s）も要る |
| **operator が M に先に届く**（peer より先） | M に lease が届く → `ok` | 通常に戻る |
| **部分分断 1**: M が S2 にだけ届き（S2 は stale）、operator は S1 に届く（M は S1 に届かない） | S1 が unknown | **再開しない**（(a)）。S1 が fresh でも stale でも同じ |
| **部分分断 2**: M は S1 にも S2 にも届くが、operator は S1 にだけ届く | S1 が fresh | **再開しない**・再開中なら止まる（(b)） |
| **部分分断 3**: M と S1 の間の同期が切れている（M は S1 に届かない・S1 から引かれていない） | **member 集合は M が持つ最新の map の p の master と slave のみ**（§I-3 O4.2。複製の相手の台帳は flared に無い。V-U5）。S1 が M の map にあれば member。S1 が M の map に無い（M の map より後に追加された slave。V-U5 の穴）なら M は S1 を問い合わせないが、**operator の昇格 member ゲート（§I-2.8）が `member_since[p][S1] ≤ F`（`F` = M の ack の永続した下限と今の ack の max）を満たさない S1 を昇格の候補にしない**（operator 再起動・M 不達でも永続の値で判定。`F` が定まらなければ候補なし。例外は `Mem(F)` の他の全員が dead のときだけで、その場合は M の (a) が dead の member の未応答で満たされず再開しない） | 再開しない（S1 が map にあれば問い合わせて unknown）。**M の map に無い slave は、M の ack の後に追加された場合に昇格できない**（§I-2.8 の代償 Q-U13）。**旧版の S1 は `op_error` で unknown**（§I-3 O3.1） |
| **heartbeat 1 回の欠落**（operator → S1） | S1 の age が最大 10〜11 s に伸びる（S = 8 s 超）。ただし operator も S1 への到達に失敗と数える | その tick は S1 は昇格の候補でない（§I-2.7：`hb_since` が戻る）。**M が一瞬「全員 stale」と見ても、S1 は欠落の次の tick から W = 3 s 経つまで昇格しない**ので、M は S1 の fresh を観測する時間を持つ |
| **tick の間延び**（operator が重く、tick 間隔 > 7 s） | 間隔超過で `hb_since` が戻る | 昇格が最大 W 遅れるだけ。**安全性は変わらない** |
| **時計・pause**（M を SIGSTOP） | write のたびに `lease_deadline` / `resume_deadline`（`CLOCK_BOOTTIME`）を見る。復帰直後の最初の write は期限切れで拒否 → 再 poll | 窓は 0。S1 の pause は unknown（応答なし）か、復帰後の age（pause を数える）。heartbeat は socket に溜まるので復帰後に fresh になる＝安全側 |
| **M が poll に遅れる**（thread 停止・GC） | `resume_deadline`（poll 開始 + 2 s）で自動停止 | fail closed |
| **leader の交代・古い leader** | どの leader の heartbeat も fresh にする | 止まる側のみ（古い leader が slave に届くだけで M は止まる。可用性の側の代償） |

**前提（崩れたら論証が崩れる）**: (i) 既存 copy を昇格する全経路が「heartbeat に W 連続で成功した node」だけを候補にする（§I-2.7。`commitChecked` の 1 か所＋窓。V-U6）。(ii) 昇格の候補が M の member 集合に入る（**operator の昇格 member ゲート**で保証する。§I-2.8。V-U5。**改訂 9: 判定に使う記録（`member_since`・`ack_floor`）は map と同じ ConfigMap 更新で永続し、operator 再起動・leader 交代・M 不達でも失われない**。M の ack が確定しなければ昇格しない）。(vi) heartbeat の周期が pass の所要に依らない（専用 5 s 周期。V-U7）。(iii) **能力ありの node が heartbeat の検査後に `operator_seen_at` を更新してから応答する**（§I-3 O3.1 の契約。`lease_cap ≥ 1` の宣言の意味。operator は応答の `operator_seen_age_ms ≤ 打切り` と echo の `hb_seq` で検証し、`op_error`・更新前の応答は `freshEvidence` に数えない）。旧版の node は鮮度の証拠にならず、旧版が member なら M は再開しない（§I-2.7 の代替）。(iv) RPC 打切り 1 s・P・V は実測で守られる（E2E）。(v) 脅威モデル（非悪意の障害）。

### I-4.2.2 operator の再起動・leader 交代と昇格・resume poll の順序の論証（改訂 9。P1-a）

**登場するもの**: 旧 master M（lease 切れ・operator から切断）、M の map に載っていた旧 slave S、operator が後から p に加えた X（昇格の候補）。operator の状態は 2 種類: **永続**（ConfigMap。`member_since`・`ack_floor`・map）と**メモリ**（`ack[M]`・`hb_since`・`hb_last`・probe の連続失敗数。再起動・leader 交代で失う）。node の状態: `operator_seen_at`（node 自身のメモリ。operator の再起動では失われないが、**node の pod の再起動で失われ never になる**。改訂 10）・boot nonce・image（旧版／能力あり）・`serving_term`・`seen_term`・適用済み map。

**補題 1（候補は M の poll の対象）**: X が昇格の候補になる（§I-2.8）なら `member_since[p][X] ≤ F ≤ A_M`。連続性補題により X は M の適用済み map の member なので、**M の resume check の poll は必ず X に届く**。`F` が `A_M` より小さい（永続が遅れた・再起動で `ack[M]` が失われた）のは候補が減るだけ。`F` が無い・`member_since` が無いなら候補にならない（**fail closed。現 map の代用は無い**）。operator が再起動しても `F` の下限（永続）と `member_since`（永続）は残り、**再起動で失われるのは `ack[M]` と `hb_since` だけで、どちらも失うと候補が減る／昇格が W 遅れる方向にだけ働く**。
**補題 2（settle と poll の順序）**: M が時刻 x に開始した poll が X を stale（age ≥ S）と答え、resume lease が `x + V` まで続くとき、X の昇格 commit の時刻 τ は `τ > x + W` ≥ `x + V + 1`。理由: X の昇格には `now − hb_since ≥ W` かつ `now − hb_last < S − RPC` が要り、`hb_since` から `hb_last` までの HB の間隔は全て `< S − RPC`。X が x に stale（最後の HB `h ≤ x − S`）なら、`h` の次の HB は `h + (S − RPC)` より前に無ければならず（無ければ `hb_since` が戻る）、x の前に来ていれば X は stale でない。よって `hb_since > x`（連続は x の後に始まる）で `τ ≥ hb_since + W > x + W`。**この補題は X 自身の `operator_seen_at` と HB の送信履歴だけで決まる**ので、HB を送ったのが再起動の前の operator か後の operator か（leader の交代）は関係しない（どの leader の HB も X を fresh にする）。`hb_since` を失う再起動は W を待たせるだけ。
**補題 3（昇格の後の M の再開）**: X が master になった（昇格 map を適用し higher term を `serving_term` に持つ）後は、M の poll の X の応答の `seen_term` が M の `serving_term` より高く、(c)（O4.2）で **M は再開しない**（O5 で降格）。operator が昇格の直後に落ちて X への HB が止まり、X の age が S を超えても同じ。X が master として書き始めるのは、昇格 map（higher term）を適用して O2 を通った後だけなので、**X が書く時点で X の `seen_term` は既に higher term**。M の poll に X が含まれることは補題 1 が保証する。
**定理**: 上の 3 つから、M の resume lease と X の master が同時に成り立つ時刻は無い。(i) M が resume する poll x が X の昇格より前なら、補題 2 で `τ > x + V`（M の許可は `x + V` で切れ、次の poll は X が昇格前でも fresh を見る）、(ii) x が X の昇格より後なら補題 3 で M は再開しない。M の元の lease は T = 12 s で、probe の失敗の連続 3 回（直前の成功から 15 s 以降）の昇格より前に切れる（§I-4.2）。

**探索による固定**（`UnitTestsMasterTermRace.lean`。全 interleaving）: 状態 = (時刻、operator⇄M の接続、map の version、`member_since`、永続の `ack_floor`、メモリの `ack[M]`、M の適用済み version・lease・resume の期限、`hb_since`・`hb_last`、X の `operator_seen_at`、probe の連続失敗数、X が master か)。事象 = tick・cutM・addX・hbM（M の lease 更新と ack）・persistAck・restart・hbX・probeFailM・pollM・promoteX を任意の順序で。**RC-2: rev 9 のゲートでは「M が書込を受けうる ∧ X が master」に到達しない。RC-1（対照）: rev 8 のゲート（`ack[M]` が未知なら現 map の member）は到達する**（M が version 0・X が version 1・再起動で ack 不明・X を昇格・M が再開）。RC-3: 永続の下限を使わなくても（fail closed）安全。RC-4（対照）: settle に recency（`now − hb_last < S − RPC`）が無いと到達する。**探索が最初に見つけた 2 つのモデルの欠け（実装の要件として設計に取り込んだ）**: ① 最初の probe の失敗は**直前の成功した lease 更新の round から 5 s 後**であること（lease 更新と probe が同じ tick）。これが無いと昇格が M の lease の失効より前に出うる（T < 閾値 × interval の定理に依る。§I-4.2）。② X が master になった後の M の poll は X の higher term を見る（補題 3）。**この 2 つは試験でなく前提**（①は `UnreachableNode` と lease の同一 tick、②は O2・OPSEEN の `seen_term` の cutter で固定する）。

**改訂 10 の探索（X の image と再起動。`UnitTestsMasterTermRace.lean` RC-5〜RC-9）**: 状態に X の image（旧版／能力あり）・boot nonce（再起動の回数、飽和）・operator の stats の分類（旧版と読んだ時刻。メモリ）・HB の streak の boot nonce を足し、事象に `statsX`（X の stats 読み。旧版なら分類、能力ありなら分類を消す）と `restartX`（X の pod が新 image で再起動: 旧版 → 能力あり、`operator_seen_at` を失う、boot nonce が変わる。最大 2 回）を足した。旧版の X は HB に `op_error`（streak が切れる）、M の poll にも `op_error`（unknown）。**対照と結果**: RC-5 改訂 9 の waiver（stats の age ≤ 10 s）は二重書込に到達する（反例の経路は試験の trace 行: 旧版と読む → cutM → X が再起動 → probe の失敗 3 回 → M が poll（never ＝ stale）→ waiver で昇格。2,821,284 状態）。RC-6 waiver なしでも、**能力ありの X** の再起動（HB の streak の途中）で到達する（876,162 状態）。RC-7 (a) に operator 側の boot nonce による streak のリセットを足しても到達する（3,161,642 状態）。RC-8 (b) を足しても waiver を残せば到達する（3,057,970 状態）。**RC-9 選んだ規則 (a)+(b) は到達しない**（旧版開始 12,856,184 状態、能力あり開始 3,257,356 状態）。**探索は空ではない**: RC-9d 選んだ規則でも能力ありの X は昇格する（再起動の後も）。旧版の X は昇格しない。operator を見たことのある member が S 以上無音なら M は再開する（operator 停止中の serving 継続）。RC-9e poll の判定表（never→unknown、stale の実際の age→再開、旧版→再開しない、旧版の HB は streak を切る）。モデルの時間は 1 s・RTT 0。実時間の余裕（W ≥ V+1・gap = S − RPC）は論証。

**何を試験で閉じ、何を論証だけで閉じるか（改訂 9）**:
| 項目 | 閉じ方 |
|---|---|
| operator 再起動・leader 交代・ack/永続の遅れ・昇格・HB・resume poll の順序（1 partition・1 つの X・離散 1 s・RTT 0） | **Lean の全探索（RC-1〜RC-4。試験）** |
| 旧版の識別（stats の `version` 行・`lease_cap`。`ERROR` で分類しない）、settle の recency、HB の保存 key の照合（更新前に応答・古い seen state・並行 HB・遅れた古い seq・新 epoch） | **Lean の pinning（HB-3b・HB-6・HB-6b。試験）** |
| flared の handler が「検査→更新（key=max, at）→保存値から応答」の順であること、`seen_term` を OPSEEN に出すこと、未知 opcode と引数不正が同じ `ERROR` であること | **C++ cutter（S2。設計で規定、未実装）** と、`op.cc:73`・`op_error.cc:67`・`op.h:169` の確認（読んだ事実） |
| `member_since`・`ack_floor` が map と同じ ConfigMap の CAS で書かれ、ゲートが CAS の基点の snapshot で評価されること | **設計で規定（論証）＋ S0b の Lean 単体と kind E2E `term-restart-member-set-after-add`**。K8s の resourceVersion の意味は論証 |
| 旧版の waiver の TOCTOU（§I-2.7）と、能力ありの X の再起動（改訂 10） | **試験で閉じた**（RC-5〜RC-9。waiver を廃止し never ＝ unknown。対照 RC-5・RC-6・RC-7・RC-8 は到達し、RC-9 は到達しない） |
| 実時間（RPC の往復・時計の粒度）、複数 partition・複数の X、flared が再起動で `operator_seen_at` を失い `OPSEEN -` を返すこと（C++ cutter で固定）、ConfigMap の復元・巻き戻し（`nodeMapVersion` が node 申告の `applied_map_version` より小さければ止める） | **論証のみ**（W ≥ V+1・gap = S − RPC の余裕で実時間を吸収。E2E で測る） |

### I-4.3 残る窓（正直に）

operator だけが旧 master M に届かず、M は client から届く（spec の C′）とき、M が書き込みを ACK しうる区間:

| 場合 | 窓の上限 | 今との比較 |
|---|---|---|
| **基本**（M が lease 更新を失い、peer の応答から operator の孤立と判定される） | **最後の更新から T = 12 s**（M の `CLOCK_BOOTTIME`）。昇格（約 15 s）より**前**に止まる。この間に ACK された書き込みは、slave へ届いていれば（M と slave 間が生きている通常の C′）昇格前に追いつき、損失は最小 | **今は無制限**（M が demote の map を受けるまで。operator が届かない間は永久）。上限つきになるのが P7 の効果 |
| lease 更新メッセージの遅延（operator は 1 s で打ち切るが届く場合） | + 遅延（数百 ms〜1 s）。期限が受信時刻から数えるため | 今は無制限 |
| 一時停止（SIGSTOP・VM 停止・GC）からの復帰 | **0**（write のたびに deadline を見る。`CLOCK_BOOTTIME` は suspend も数える） | 今は無制限 |
| **改訂 6 で閉じたもの**: 旧 O4 の「全 peer が master lease を持たない＝operator 全体不通」の誤判定（operator が slave に届いているのに旧 master が再開する、t0+12〜15 s の窓） | **窓は 0**（§I-4.2.1）。peer の fresh は operator の heartbeat で決まり、昇格は slave への heartbeat の連続（W）を要する | 今は無制限 |
| **残る経路（改訂 6）**: (i) 昇格の候補が M の map の member 集合に無い（operator の昇格 member ゲート §I-2.8 が崩れた場合。V-U5）、(ii) §I-2.7 を通らない昇格経路（V-U6 で洗う）、(iii) RPC 打切り・P・V の実測が前提を超える | **P + 打切り ≈ 2 s 程度に上限つきで残りうる**（resume lease V = 2 s の範囲） | 今は無制限 |
| 昇格が `t0+15 s` より早く出る経路（NotReady でなく **duplicate master の rule 13 の down**、drain・handover の計画的な交代） | 計画的な交代は M が生きて届くので降格 map が先に届く（今と同じ）。rule 13 は M が operator に届くときだけ | 今と同じ（計画的な交代は変えない） |
| **operator の lease 送信の欠落でない二重 master**: 旧 master が operator に届き続けるのに誤って 2 つ目が昇格（operator の bug・古い leader の map） | 範囲外（旧 §7-1）。term が高い map が M に届けば O5 で止まる | 今は止まらない（再起動で復活）。**re-claim だけが止まる** |
| ACK した書き込みの損失（M が旧 term の下で受けて新 master に複製されていない分） | 窓の間の分。**slave に届いていれば追いつく**、届かなければ失う | 今と同じ性質。P6 の continuation で旧 master の分は退避できる |

**窓が閉じるのは**: ① lease の失効（T）、② higher term の観測（O5）、③ 再起動しても Master にならない（O2）。**窓が残るのは**: 上の「残る経路」の前提が崩れるときだけ（最大 V ≈ 2 s）。**案 A（lease 失効で常に停止）は残る経路も無い（窓は T で閉じる）が、operator の障害が T=12 s を超えると全 master の書込が止まる**（Q-U1）。

### I-4.4 可用性（今との比較）

| 状況 | 今 | P7（改訂 5） |
|---|---|---|
| 昇格（規則 12） | 約 15 s で slave を昇格 | **同じ**（待たない） |
| operator が全体として不通（API/network。規則 12 のガード） | 何もしない。master は serve を続ける | **同じ**（O4: partition の全 member が答え全員 stale なら resume lease で再開。**約 1〜2 s 止まる**（lease 失効→最初の poll）。**新しい代償**。Q-U1） |
| 上の不通のとき、**member が 1 つでも答えない**（slave が落ちている・M との間が切れている） | master は serve を続ける | **止まったまま**（unknown＝再開しない）。**operator の不通 > T かつ member の故障が重なった二重故障で、master の書込が止まる**（今は止まらない）。operator が戻れば lease で復帰 |
| operator は生きていて M の probe だけ失敗し、**failover が circuit breaker 等で実行されない** | M は serve を続ける（C′ の穴） | **M は止まったまま**（slave が fresh）。**partition が書込不可**（M が operator に戻るか、昇格が実行されるまで）。alert `MasterLeaseLost` |
| operator の復帰（M より peer に先に届く） | — | 再開中の M が約 1 tick 以内に短く止まり、lease で復帰（フラップ） |
| 昇格させる slave への heartbeat が連続していない（§I-2.7） | slave が届けば即昇格 | **最大 W = 3 s 昇格が遅れる**（連続していれば遅れない） |
| 単独 master（slave 無し） | 影響なし | **同じ**（降格しない） |
| master の pod の再起動 | すぐ Master に戻る | **最大 約 1 tick（5 s）＋stats 1 回遅れる**（term の +1 と lease の待ち） |
| operator から孤立した master（client からは届く） | 無制限に書ける | **T 以内に書き込みを止める**。旧 master に直接つないだ client はエラーを受ける（サイレントな分岐でなく） |

## I-5 規則 13 との整合（LB と他 node による排除、stats と alert）

spec 規則 13: 自称 master が distributed map の master でなければ、**LB と distributed map を持つ node は送らず、down として扱う**。P7 の寄与:
- **LB（クライアントの Service）**: serving label（`flare.gree.net/serving`、`Bridge.setServingLabel`、#232）を持つ pod だけが Service の選択に入る。**operator が down にした master の pod から serving label を外す**ことで、operator が flared に届かなくても（K8s API 経由なので）LB は外れる。今のコードで label を外すのは node move の経路だけ（`Main.lean:522`）。**down 判定の master に label 除去を足すかは未確認・段 S2 の確認項目**（V-U4。flared の port に届かない pod でも API で外せる）。直接 pod IP につなぐ client は O3/O4 の lease が受け持つ。
- **proxy（他の node）**: 他の node は distributed map（term 付き）で partition の master へ forward する。**旧 master M は map の Master でなくなる（down/proxy）ので送られない。**O1 で stale な map は適用されず、旧 master 向けの forward が戻らない。
- **自称 master の検出**: 既存の rule 13（`flare_operator_duplicate_master_claims` / `_down`）は「別の map version で master を名乗る node」を down にする。P7 は同じ検出に **term** を足す: stats の `serving_term_<p>` が map の term と違う（小さい）master 主張、または map の Master でない node が `authority_state == ok` で serving、を重複の主張として数える（`duplicate_master_claims` に理由 `term_mismatch` を追加）。operator が届くときだけ。
- **stats / alert（新しい項目）**: flared: `authority_state_<p>`、`serving_term_<p>`、`master_term_seen_<p>`、`lease_age_ms_<p>`、`lease_lost_total`、`master_term_stale_total`、`master_no_reclaim_total`。operator: `flare_operator_master_lease_sent_total`、`flare_operator_master_term{partition}`、alert `MasterLeaseLost`（M が `lease_lost` を報告した、または operator が M に届かず lease を送れない期間が `lease_ms` を超えた）、`OldMasterStillClaiming`（down にした master が term 不一致で serving と主張）。`undecided(no_lease)` が長引くときは condition。

## I-6 pre-implementation 検証の再分類（V-T1〜V-T13、D1〜D9、P-1〜P-8）

**V-T**（`master-term-fence-preimpl.md` の番号）:
| # | 改訂 5 での扱い | 理由・影響 |
|---|---|---|
| V-T1 | **有効** | `term=` の末尾項の互換。`node add` に nonce を足さない（stats のみ）。新しい op `repl_operator_heartbeat`（旧 `repl_master_lease` を全 node 向けに拡張）/ `repl_lease_query`（未知 op は旧 flared で `op_error`） |
| V-T2 | **有効** | term の記録の置き場所（`flare_repl_meta` 列族を推奨。予約キーは旧 binary が利用者のキーとして扱う） |
| V-T3 | **有効** | 評価を map 適用ごとに走らせる（差分に依存しない）。`authority_state` を `_promotion_refused` と別にして関所の bool へ畳む。ただし `held_term` の戻しは不要 |
| V-T4 | **有効（変更）** | 関所は bool ＋ lease deadline の clock 確認。prepare 側の master（`cluster.cc:2294`）を範囲に含めるかを決める（D4）。実測 V-U2 |
| V-T5 | **縮小** | 再起動の再開時間は「次の tick＋stats」。ledger の CAS・E2 の遅延は無い。実測は E2E で |
| V-T6 | **不要** | 窓への CAS#2 は無い。term は窓の map の Master 行に載るだけ（既にコミットされる値）。D5 は消える |
| V-T7 | **有効（縮小・S3）** | 互換の確認対象は handshake の末尾の語（`seen_term`）と新しい 2 op。必須でなく段 S3 |
| V-T8 | **不要（大半）** | 台帳 CAS・CRD の宣言・leader 世代の議論は無くなる。term は node map の既存のコミット（`mergeClusterState`）に乗る。ConfigMap の巻き戻しは `master_term_seen` の観測の max で吸収 |
| V-T9 | **置換（改訂 6）** | `repl_term_query`（hint）→ `repl_operator_heartbeat`（全 node へ）＋ `repl_lease_query`（resume check）。peer の応答は**止める方向だけ**、再開は短い resume lease |
| V-T10 | **不要** | E2(b) の遅延は使わない |
| V-T11 | **不要** | 人の attest は無い。`held_term` も無い |
| V-T12 | **縮小** | quiesce（fence 命令の応答前に在飛行の書き込みの完了を待つ）は必要ない。降格・lease 失効は関所を閉じるだけで、在飛行の書き込みは完了を待たない（後継の昇格はこれを待たない）。timed lock も不要。`boot_nonce`（stats のみ）の名前の分離は有効 |
| V-T13 | **撤回** | 昇格の証拠ゲートが無い。E2(a)/(b)・`podUid` 束縛・否定の事例表は使わない。`UnitTestsMasterTermPreimpl.lean` の E2(b) の参照モデルは**どの経路にも接続していない**（休眠。S0b で削除する。昇格で再利用する用途は無い）。V-T1・V-T2 の試験は有効 |
| 新 V-U1 | **要** | operator が静止状態（収束済み）でも毎 tick lease を送れること（`commitClusterState` の静止、`Main.lean:2608-2620`。lease は map と別経路にする） |
| 新 V-U2 | **要** | 書込関所の `clock_gettime(CLOCK_BOOTTIME)` の費用（vDSO。write のレイテンシと throughput への影響）。timer thread 案との比較 |
| 新 V-U3 | **要（E2E）** | T = 12 s と昇格（約 15 s）の順序、tick の間延び、更新 1 回の欠落での誤降格がないこと |
| 新 V-U4 | **要** | down の master の serving label 除去（K8s API）が LB を外すこと。今のコードで除去する経路の有無 |
| 新 V-U8（改訂 8） | **設計済み・S2 の cutter で検証**（未実装） | flared の HB handler が「検査→`operator_seen_at` 更新→応答（更新後の age を載せる）」の順であること、`lease_cap ≥ 1` を出す build だけがこの契約と `repl_lease_query` を持つこと。operator は `op_error` を鮮度に数えない。実測: 応答の age の分布、更新と応答の間の遅れ（`age_ms ≤ 打切り` の裏づけ）。証拠: 本書 §I-3 O3.1、試験 `UnitTestsMasterTermHB.lean` |
| 新 V-U9（改訂 9） | **未検証（S0b の最初の作業。設計の前提）** | `commitChecked`（`Main.lean:2960`）が昇格の判定に使う state と `commitClusterState`（`:2630`）が CAS で置換する ConfigMap の基点が**同一の snapshot** であること（他 leader の `member_since`・`ack_floor` の更新が CAS を失敗させ、再読込して再評価されること）。`member_since`・`ack_floor` を載せる data key が既存の map の merge（`mergeClusterState`）で消されない・巻き戻されないこと。ConfigMap のサイズ（Q-U16）。**この確認が崩れると §I-2.8 の「古い leader の遅れた書き込み」の論証が崩れる** |
| 新 V-U10（改訂 9） | **検証済み（読んだ事実）** | 未知の opcode は `op_parser_text_node.cc:181` の既定分岐で `op_error`、既知 op の引数の parse 失敗も `op.cc:73` で `result_error`。どちらも `op.h:169` の `ERROR` で、**同じ応答（区別できない）**。`stats` の `version` 行は `src/lib/op_stats.cc:154` にあり `lease_cap` より前から有る → 旧版の識別は stats（`version` 行あり・`lease_cap` なし）にする。**経路**: 引数なしの `stats` は `op_stats_node.cc:114` の `_send_stats`（基底 `op_stats.cc:136-154`）を通り `STAT version` を出す（`stats nodes` 等の副コマンドは別。operator は引数なしを読む）。**確かめていないこと**: operator が読む `stats` の応答に `version` 行が実機で出ること（S2 の最初に実測。出なければ `lease_cap` と同じ変更で `STAT version` を保証する） |
| 新 V-U5（改訂 6） | **検証済み（改訂 7）: 成り立たない → 設計変更** | 昇格候補は M の member 集合に入らないことがある（M の map が古い、補充の最後の手段の ex-master `lastMasterOf` と Prepare の slave。`lastMasterOf` は配信されない。flared に cluster 内の複製の相手の台帳は無い）。→ operator 側の昇格 member ゲート（§I-2.8）、O4.2 の「複製の相手」を削除。証拠: `master-term-fence-vu567.md` |
| 新 V-U6（改訂 6） | **検証済み（改訂 7）: 変更つきで成り立つ** | 昇格 commit は `commitChecked`（と `windowFastCommit`）の 1 つの関所。settle はそこに入れる。補充にも要る。TCP の登録は p0 の最初の master だけ。昇格される側は probe される（Ready）が、補充の候補は非 Ready があるので heartbeat の対象を全 pod に広げる。全経路の表は `master-term-fence-vu567.md` |
| 新 V-U7（改訂 6） | **検証済み（改訂 7）: 変更つきで成り立つ（RPC の時間は E2E で測る）** | `step` の意味は入力が同じなら変わらない（試験で固定）。今の probe は Ready・非 Terminating のみ、pass ごと（5 s ＋ pass の所要）なので、heartbeat は全 pod・専用 5 s 周期にし、`step` には Ready の結果だけを渡す。`operator_seen_at` に使える既存の信号は無い（`node_map_version` は変更時のみ）。RPC の予算は `master-term-fence-vu567.md` |

**D1〜D9**（preimpl §8）: D1（置き場所）**有効**、D2（nonce は stats のみ）**有効**、D3（map ごとの再評価）**有効**、D4（prepare 側 master）**有効**、**D5（窓の CAS#2）消滅**、D6（hint/handshake は初期に実装しない）**有効（lease_query は S3）**、D7・D8・D9（E3・E2・leader 世代）**不要**。

**P-1〜P-8**（preimpl §4。**今の昇格の経路**）:
| # | 経路 | 改訂 5 |
|---|---|---|
| P-1 | dead 検出 → slave の昇格（未計画 failover） | **変更なし**（規則 12）。昇格の時に term を +1（§I-2）。証拠の追加なし |
| P-2 | masterless の補充 | **変更なし**。term +1 |
| P-3 | 登録時の自動割当（旧 master が戻る・zombie guard） | 昇格は変更なし。**戻った旧 master の再主張は term でブロック**（O2(a)）。operator は割当時 term +1 |
| P-4 | graceful drain | **変更なし**（旧 master は生きているので降格 map が先に届く）。term +1 |
| P-5 | 計画的 handover（窓） | **変更なし**。窓の予算に追加なし（term は map と一緒）。term +1 |
| P-6 | 旧 master の再起動（同じ term で再開） | **term でブロック**: `T > F` と live lease が要る。operator は再起動を検出して +1（§I-2.4） |
| P-7 | legacy の `handleFailover` | 変更なし。term +1 の点（commit）に入る |
| P-8 | 重複 master の修復（demote のみ） | 変更なし。term 不一致も重複の主張として数える（§I-5）。旧 master 側は O5 で止まる |

## I-7 段階と試験

### I-7.1 段階（各段は単独で出荷でき、term が 0 のままなら今と同じ。ratchet）

| 段 | 内容 | 完了条件 |
|---|---|---|
| **S0a flared（inert）** | `boot_nonce` の stats、`node::parse` の `term=`、term の記録（V-T2 の置き場所）、純粋関数 `term_decide`（O1・O2）、lease の状態機械（時計を注入）。どこにも接続しない | cutter: `term_decide` と lease の網羅表、記録の永続・破損、`node::parse` 互換、既存の flared_unit が不変 |
| **S0b operator の term** | `commitClusterState` で Master の変更・再起動時に term を +1（`mergeClusterState`）、`master_term_seen` の観測、ゲート（`term_cap`）。**gate が閉じている間は term を出さない** | Lean 単体 + 性質: term は単調・Master が変わる／再起動するたびに増える・ConfigMap の巻き戻しで下がらない。昇格の経路は不変（回帰） |
| **S1 flared の接続** | map 適用ごとの O1・O2、関所への畳み込み（bool＋deadline）、降格の batch、O5 の higher term。lease が来ない限り不変 | flared 単体＋手で作った map の結合: 古い map・`no_reclaim`・再起動・higher term で書込不可 |
| **S2 heartbeat・lease と rule 13** | **flared を先に出す**: `repl_operator_heartbeat` の handler（検査→`operator_seen_at` 更新→応答。`HB` に echo の `hb_seq` と更新後の `operator_seen_age_ms`）、`repl_lease_query`、`STAT lease_cap 1`（この 2 つを実装した flared だけが出す。§I-3 O3.1）。**その後 operator**: 能力の分類（あり／旧版／未知）、能力ありにだけ HB・旧版には `version`、`validHb` の検証、`reached` と `freshEvidence` の分離、旧版の settle の代替（§I-2.7）。`repl_operator_heartbeat`（operator が毎 tick **全 node** に probe の代わりに送る、静止でも。Master 向けは lease の組つき）、T・S・V・W の式と定理、O3、**O4 は S2 では「lease 失効で常に停止」（案 A）のまま出す**（再開は S3）、§I-2.7 の settle、stats・metrics・alert、down の master の serving label 除去（V-U4）、`term_mismatch` の重複検出 | kind E2E（下）の未 peer 分。T と昇格の順序の実測 |
| **S3 resume check と handshake** | `repl_lease_query`、resume lease（O4.2）、handshake の `seen_term`（末尾の語。V-T7）。**Q-U1 でユーザーが案 B′（改訂 6）を選んだ場合だけ有効化**（選ばなければ S2 の案 A のまま） | 下の E2E（reviewer の場面を含む）。Q-U1 の判断の材料 |
| **S4 legacy の初回採用と追跡** | 旧 R3 の初回採用、全 copy の `master_term_seen` の追跡、旧 image の拒否 | `term-mixed-version`、`term-rollout-order` |
| **S5 有効化の承認** | 実装・有効化は別承認。reviewer が §I-4 の窓と §I-4.4 の代償を受理 | — |

実装の順序の根拠: S0 は挙動を変えない。S1 は S0 の純粋関数に依存。S2 は S1 に依存（operator が先に lease を出しても旧 flared は `op_error` を返すだけ。ゲートが拒否する）。**逆順（operator を先）は害は無いが「保護された」と誤解させる**ので gate が閉じる。S2 の中の順は **flared（`lease_cap`）→ operator の HB**。operator は `lease_cap` を報告した node にだけ HB を送るので、operator を先に出しても旧版は `op_error` を踏まず今の `version` の probe のまま（P1）。

### I-7.2 試験

**unit（C++ cutter）**: (1) `term_decide`: `(F, T, lease の有無, 既存の検査)` の全組合せ（T<F / T==F / T>F、lease なし / あり、F=0 の legacy）。任意の map 列・任意の lease で、serving になる term が常に `> F_before`（プロパティ）。(2) lease の状態機械（時計を注入）: 更新で延長、期限で `lease_lost`、write が拒否される、`term < F` の更新は無視、期限切れの後の更新で復帰、**時計の大きな前進（pause）の直後の最初の write が拒否される**。(3) resume check の判定表（O4.2: member 全員応答／1 つ unknown／1 つ fresh／higher term／全員 stale の各組合せ。`age` の境界 S・S−1 ms、時計の注入）。resume lease: poll の開始 + V で期限、poll 停止で止まる、fresh が出たら直ちに止まる。(3b) §I-4.2.1 の定理: `interval + RPC < S < T < threshold × interval`、`V ≥ P + RPC`、`W ≥ V + 1 s`。(3c) operator の `hb_since`: 1 回の失敗・間隔超過で戻る、`now − hb_since ≥ W` の slave だけが昇格の候補（Lean）。(4) 永続の順序: batch の前・後・role の前の crash で F が下がらず Master にならない。(5) 関所: bool＋deadline の読み取りのみ（write 経路に比較が無い）。(6) **HB handler（改訂 8。S2 の flared）**: ① 順序: 時計・永続を注入し、handler が**更新（`operator_seen_at` の store）の後に**応答を書くこと（応答を書く直前に `operator_seen_at` を読むテスト用フック。更新前に応答を書く実装は `operator_seen_age_ms` が大きい／`-` で検出される）、② 引数不正・未対応の引数の要求は `op_error` を返し `operator_seen_at` と保存 key を**更新しない**、③ **応答の `seen_epoch`・`seen_seq` は保存値**（改訂 9。要求の echo ではない）で、更新を無効にした stub（更新を飛ばす・保存前に応答を作る）は直前の key と大きい age を返して検出される。`operator_seen_age_ms ≤ 打切り`（更新直後・同じ snapshot）、④ key は辞書順の max（**並行する 2 つの HB（seq 5・6）を 2 スレッドで流し、順序の全組合せで key = (e, 6) で戻らない**、遅れた古い seq・古い epoch は key を戻さず `at` だけ進める、新 epoch は key を上げる）、⑤ `repl_lease_query` は `operator_seen_at` を更新しない、⑥ `STAT lease_cap 1` は ①〜⑤ を実装した build だけが出す（テストで stats と handler の存在を結びつける）、⑦ **未知の opcode と引数不正の `ERROR` が同じバイト列であること**（`op.h:169` の `ERROR`。operator が `ERROR` で分類しない根拠の pin）、`stats` に `version` 行が `lease_cap` の有無によらず出ること。
**unit（Lean。`UnitTestsMasterTermHB.lean`。改訂 8・9・動作に未接続のモデル）**: (HB-1) 未対応 op の `op_error` は `reached`（旧版の生存）だが `freshEvidence` でない／`hb_since` が戻る、(HB-2) 更新後の age を持たない HB 応答（age 欠落・`-`・打切り超）は数えない、(HB-3) flared の順序モデル（検査→更新→応答は有効、応答→更新は無効、引数不正は更新しない）、(HB-4) 旧版の member が 1 つでも居ると resume check が再開しない（`op_error` は unknown）、(HB-5) 混在時の settle: 能力あり・未知は要る、旧版は要らない（ゲート閉・開とも）、旧版の後継は M が再開できないことと組で安全、混在 roll の全状態で規則 12 の昇格が止まらない、(HB-6) 能力の分類（**改訂 9**: stats に `version` 行があり `lease_cap` が無い・0 のときだけ旧版。stats 失敗・`version` 行なし・10 s を超えた読みは未知。**`ERROR` は未知を旧版にも能力ありにもしない**。有効な HB 応答だけが未知を能力ありに上げる。能力ありと報告して `ERROR` を返す node は契約違反）と HB/`version` の送り分け、(HB-6b) settle の recency（最後の有効な HB が古ければ `since` が古くても通らない）、(HB-3b) **保存値の照合（P2）**: 直前の HB が 0.5 s 前で更新前に応答する node は rev 8 の echo＋age の検査を通り、保存 key の検査で棄却される／古い seen state（古い key・古い epoch）は新しい seq に一致しない／並行する HB（seq 5・6）で key は max・遅い側の応答は棄却・もう一方は受理／遅れた古い seq は key を戻さず `at` だけ進める／新 epoch は key を上げる、(HB-7) 旧版の streak の入力は今の probe と同じ。
**unit（Lean。`UnitTestsMasterTermRace.lean`。改訂 9・10・動作に未接続の探索モデル。改訂 10 の RC-5〜RC-9 は §I-4.2.2 の「改訂 10 の探索」）**: 1 partition（旧 master M、常に stale な旧 slave S、operator が後から加える X）の状態を、**operator の再起動・X の追加（`member_since` を map と同じ commit で永続）・M の ack（in-memory）・ack の永続（遅れて書く）・X への HB・probe の失敗（5 s 間隔）・M の resume poll・昇格**の全 interleaving（時間 ≤ 30 s、状態は幅優先で重複を除く）で探索し、**「M が書込を受けうる ∧ X が master」の状態に到達しない**ことを固定する（RC-2）。同じ探索の**対照**: rev 8 のゲート（M の ack が未知なら現 map）は到達する（RC-1。反例の経路を試験名に出す）、永続の下限を持たなくても fail closed で安全（RC-3。永続は可用性のため）、settle に recency が無いと到達する（RC-4。改訂 8 の抜けを探索が見つけた）。**探索が閉じるのは**: 再起動・leader 交代（メモリの喪失）と ack/永続の遅れ・昇格・HB・resume poll の順序、ゲートの 3 実装の違い。**探索が閉じないのは**（argued のみ。§I-4.2.2 の末尾）: 実時間（RPC の往復・時計の粒度。モデルは 1 s・RTT 0、余裕は W ≥ V+1・gap = S − RPC で表す）、複数 partition・複数の X、ConfigMap の原子性（K8s の resourceVersion の CAS の意味）、flared が `applied_map_version` と member 集合を実際に map から作ること。**改訂 10: 旧版の waiver の TOCTOU と能力ありの node の再起動は探索で閉じた（RC-5〜RC-9。waiver を廃止し never ＝ unknown）**。
**unit（Lean・既存の範囲）**: term の発行（Master の変更・再起動で +1、`max(map, observed)+1`、単調）、昇格の経路が不変であること（既存の昇格の試験が通る）、`T < monitorThreshold × monitorIntervalSec` の定理、lease を送る対象は「今の map の Master」だけ、静止状態でも毎 tick 送ること。
**kind E2E**（失敗注入つき。判定の共通部: 全時点で、Master として書込を ACK した copy を記録し、「M が ACK した最後の write の時刻 − 最後の lease 更新の時刻 ≤ T＋余裕」を確認）:
- **`term-isolated-old-master-stops`**: M を serve させたまま operator⇄M だけを遮断（NetworkPolicy。client⇄M は通す）→ M の書込は **T 以内に止まる**（エラー）。約 15 s で slave が昇格し、新 master が書ける。旧 master の ACK した分は slave に追いつく。LB（label 除去）は旧 master を外す。
- **`term-restart-never-reclaims`**: (a) M を kill→昇格後に再起動。古い map（`M master, term=T`）を注入しても**書込不可**（`no_reclaim`）。(b) 昇格が起きない再起動（slave 無し・operator が即）: operator が term を T+1 にして初めて書ける（再開時間を測る）。
- **`term-rejoin-as-slave`**: 孤立が解けた旧 master が、operator の再登録で slave として再合流し、新 master の epoch の下で複製が揃う。旧 master のデータが新 master を上書きしない。
- **`term-probe-fail-lease-expiry-no-resume`（reviewer の場面。改訂 6）**: operator は生かし、**operator→M だけ**遮断（M の probe が失敗。client⇄M・M⇄slave は通す。slave S1・S2 には operator が届く）。t0+12〜13 s に M の lease が切れる。**確認**: ① M の write が t0+13 s までに止まる、② **昇格（約 t0+15 s）まで、および昇格後も M は一度も再開しない**（M の poll が S1・S2 の fresh を観測。write を M に直接打ち続けて全部エラー）、③ ACK した最後の write の時刻 − 最後の lease の時刻 ≤ T＋余裕、④ 昇格後 S1 が書け、M は higher term で slave に復帰。**旧 O4（peer が master lease を持たなければ再開）なら ②が失敗する**ことを、旧規則の実装を差し替えた対照でも示す。
- **`term-operator-outage-keeps-serving`**: operator を停止（全 node の heartbeat が止まる）→ M は lease 失効後、**全 member の age ≥ S** を観測して約 1〜2 s 後に **書込を再開**（resume lease）。operator を戻すと通常に戻る（再開中の M が短く止まりうる。止まる時間を測る）。単独 master は止まらない。**member を 1 つ落とした二重故障**: M は再開せず止まったまま（Q-U1 の代償の特性化）。
- **`term-operator-returns-to-peers-first`**: operator の不通中に再開した M。operator が slave にだけ先に届く（M には届かない）→ M が ≤ V=2 s で止まる。昇格は戻った失敗 tick から連続 3 tick 後で、昇格時に M は止まっている（settle W）。**heartbeat を 1 回落とした直後の昇格が W 遅れる**ことも確認。
- **`term-partial-partition-resume-check`**: (a) operator が S1 にだけ届き、M⇄S1 が切れている → M は S1 が unknown で再開しない。(b) M は S1・S2 に届くが operator は S1 にだけ届く → 再開しない。(c) operator も S1・S2 に届かず M が S1 に届かない → 再開しない。(d) 全 member 届き全員 stale → 再開。
- **`term-resume-lease-pause`**: 再開中の M の poll thread を止める／M を SIGSTOP → resume_deadline（poll 開始+2 s）で write が止まる。S1 を pause → M は unknown で止まる。
- **`term-paused-master`**: M を SIGSTOP → 昇格 → SIGCONT: **復帰後の最初の write が拒否される**（deadline 超過）、higher term の map で slave へ。
- **`term-stale-map-replay` / `term-wrong-master`**: 古い map・重複 term・遅れた lease 更新を届ける → 書込不可。
- **`term-lease-late-delivery`**: lease 更新を 1 s 超遅らせる（tc）→ 窓が +遅延に収まる（特性化）。
- **`term-lease-missed-once`**: lease 更新を 1 回だけ落とす → 降格しない。2 回連続で落とすと降格（かつ operator の probe も失敗している状況で）。
- **`term-mixed-version` / `term-rollout-order`**: 旧 flared に lease を送らない（gate）、operator を先に更新しても gate が閉じたまま、旧 flared の pod に Master 行の term を出さない。**改訂 8 追加**: ① operator だけ新しい（flared が旧版）: HB を送らず `version` の probe のまま。`op_error` が出ない。② 混在 roll（一部が `lease_cap`）の間に master を kill（改訂 10）: 後継候補が**能力ありの slave なら**規則 12 の昇格が settle（W）の分だけ遅れて出る。**旧版の slave だけなら masterless のまま**で（waiver の廃止の代償）、その slave の pod が新 image で再起動すると stats・有効な HB・W の後に昇格する（所要を測る）。roll が slave の再起動を master の有無で止めないこと。③ ゲートが開いた後に旧 image の pod が member に入る → 旧 master の lease を失効させても**再開しない**（旧版は `op_error` で unknown）、旧版は昇格しない。operator 停止中に member の pod を再起動（never）→ M は lease 切れの後 operator が戻るまで再開しない（`term-never-unknown`）。④ 能力ありと報告するが HB が `op_error` を返す node（テスト用の flared）→ `heartbeat_contract_violation` alert、その node は昇格の候補にならず `reached` にもならない。
- **`term-restart-member-set-after-add`（改訂 9。P1-a の場面）**: M の map が旧 version、X を p に追加（`member_since[p][X]` を map と同じ CAS で永続）→ **operator pod を kill（再起動。leader 交代の経路も）**→ M 不達（operator⇄M 遮断）・X 到達→ M の lease 失効と X の昇格・M の resume poll が競合。**確認**: ① `ack_floor[M] < member_since[p][X]` の間は X を昇格の候補にしない（member ゲートが閉の alert）、② M には書き込みを打ち続けて、再開が起きても X が master になった後は一度も ACK されない（ACK した全書込の時刻が lease/resume の期限内）、③ M が ack を返せた場合（遮断を弱める）は永続の下限が上がり、次の tick から X が候補になる。**対照**: 改訂 8 の実装（現 map を代用）に差し替えた build で ② が失敗する。(b) ConfigMap の data key を消した状態（`member_state_lost`）で M 不達なら**昇格しない**（CRITICAL）、M が答えると解ける。(c) operator の再起動が `ack_floor` の永続より前に来る（永続の遅れの窓）: 昇格は遅れるだけで二重書込にならない。
- **`term-hb-stored-key`（改訂 9。P2）**: 試験用 flared（更新前に応答する／更新を飛ばす／別の epoch の key を返す）を operator につなぎ、**いずれも `freshEvidence` に数えられず settle が満たされない**こと、正しい build は満たすこと。operator の HB を 2 本並行にして key の max・遅い応答の棄却を確認。
- **`term-unknown-op-error`（改訂 9。P1-b）**: 新版の flared に不正な引数の HB を送る（`ERROR`）→ operator はその node を旧版にせず、`heartbeat_contract_violation`（能力ありと報告している node の場合）または未知のまま（settle を要求）。stats を壊した（`version` 行なし）flared を未知として扱い、昇格の候補にしない。
- **回帰**: 既存の未計画 failover の E2E（昇格までの時間が変わらない）、計画的 handover（窓の予算が変わらない）、rule 12 の「全 node 不達で何もしない」。

## I-8 未決事項（reviewer 向け。Q-U）

| # | 問い | 既定（本書の案） | 影響 |
|---|---|---|---|
| **Q-U1（ユーザー判断。下の判断項目）** | lease 失効後の旧 master の扱い。**案 A（厳密）**: 失効で常に停止（operator が T=12 s を超えて落ちると全 master の書込が止まる）。**案 B′（改訂 6）**: operator が全 node に heartbeat、旧 master は partition の全 member が答え全員 operator 未接触のときだけ短い resume lease で再開 | **推奨 B′**（§I-4.2.1 で窓 0 を示した。代償は二重故障と circuit breaker のときの停止、§I-4.4）。A は最も単純で窓が無いが規則 12（全不達なら何もしない）と矛盾 | A: operator 障害 >12 s で全書込停止。B′: 実装が大きい（heartbeat、poll、settle） |
| Q-U10（改訂 6） | §I-2.7 の settle（昇格に slave の heartbeat の連続 W = 3 s を要求）を入れるか。入れなければ B′ の窓は 0 でなく最大 約 2 s（V） | **入れる**（通常の昇格は遅れない。遅れるのは slave が直前まで届かなかったときの最大 3 s） | 規則 12 の昇格の経路に 1 つ条件が増える（証拠ゲートではない）。V-U6 の洗い出しが要る |
| Q-U11（改訂 6） | S・V・W・P の値（S = 8 s、V = 2 s、W = 3 s、P = 1 s） | 式（§I-4.2.1）で固定、E2E で実測 | S を小さくすると tick 合間に slave が stale に見え誤再開、大きくすると T を超えて再開が遅れる |
| Q-U12（改訂 6） | 旧 master 再開の member 集合に p 以外の node を含めるか | **含めない**（含めると unknown が増えて止まるだけ）。V-U5 は崩れたので、**operator 側で昇格の候補を M の member に限る**（§I-2.8） | 含めると停止が増える |
| Q-U14（改訂 8・9・10） | 旧版（stats に `version` 行があり `lease_cap` なし）の後継の昇格。**改訂 10: settle の免除（waiver）を廃止**し旧版の後継は昇格しない。能力未知（stats 不読・`version` 行なし・読みが古い）は能力ありと同じに扱う（要求する）。`ERROR` は分類に使わない（改訂 9）。起動後に operator を一度も見ていない node（`OPSEEN -`）は unknown（§I-3 O4.2 (b)） | **この形で入れる**（探索 RC-5〜RC-9 が waiver の再起動 TOCTOU と能力ありの node の再起動の穴を示し、(a)+(b) が閉じる） | **混在 roll の間、後継候補が旧版の slave だけの partition は masterless のまま**（その slave の再起動＋stats＋HB＋W ≈ 1〜2 tick まで。上限は slave の roll の終了）。operator 停止中に member が再起動した partition は operator が戻るまで M が再開しない。roll が master の有無で slave の再起動を止めないことの確認が要る（S2 の E2E）。ゲートが閉じている間だけ免除する案は、ゲートが読みと commit の間に開く窓が時間の論証になるので採らない |
| Q-U15（改訂 9） | `member_since`・`ack_floor` が失われ（data key の消失・ConfigMap の巻き戻し）M も不達のとき、昇格を止めたままにする（本書の案。fail closed）か、人の確認（例: M の pod を消して incarnation が変わったことを operator が確認）で解除するか | **止める**（CRITICAL `PromotionBlockedMemberStateLost`。M が答えれば解ける）。人の解除手順は S2 の運用文書で別に決める | 二重故障（状態の喪失と master の故障）の間は書込が止まる。状態が失われるのは ConfigMap の事故だけ（ratchet 後は lease を持つ M には必ず下限がある） |
| Q-U16（改訂 9） | `member_since`・`ack_floor` の置き場所（ConfigMap の data key。map と同じ CAS）と書き込み頻度（ack が上がったとき・member の変化のときだけ） | **node map の ConfigMap に載せる**（原子性は同じ更新で得る。CR status は別オブジェクトで順序の論証が増える）。サイズ: partition 数 × member 数の行（既存の map と同程度） | ConfigMap の 1 MiB の上限（既存の map と合算。実測は S0b）。ack の永続の遅れは昇格の可否を 1 tick 遅らせるだけ |
| Q-U13（改訂 7） | 昇格 member ゲートの代償（M が operator から切れている間に追加・Active になった slave は昇格できない。Mem の外の候補は Mem の他の全員が dead のときだけ） | **この形で入れる**。窓は約 1 tick で、M が長く切れている間の slave 追加は稀 | 候補が無いと failover は M を master のまま保つ（今の keep 規則）、補充は masterless で待つ。人の介入が要る局面が増える |
| Q-U2 | lease 失効中の**読み**を許すか | **許す**（今と同じ。stale になりうる。higher term の map を見たら forward） | 拒否すると stale read は無いが可用性が下がる |
| Q-U3 | 再起動した master に `T > F`（term +1）を要求する（ユーザー指定）か、`T == F` ＋再起動後の live lease で足りるとするか | **ユーザー指定どおり +1**。代案は operator の費用が少ないが「再主張しない」の説明が弱い | 再起動後の再開が最大 約 5 s 遅れる |
| Q-U4 | 台帳 CAS を落とす（§I-2.3）判断 | **落とす**（待たないので排他の点が不要） | 同じ term が 2 node に出うる（昇格に影響しない。rule 13 が検出） |
| Q-U5 | T の式 `(threshold−1)×interval+2 s`（12 s） | **採る**。E2E で順序を確認 | 短いと誤降格、長いと昇格後まで書ける |
| Q-U6 | 書込関所を write ごとの clock 確認にするか、timer thread にするか | **write ごと**（vDSO、数十 ns。V-U2 で測る） | timer thread は窓が +0.1 s |
| Q-U7 | **spec の更新**: `spec.md` の C′ は「write authority（TTL の約束）は SAF-10 の枝にあり、この release line に無い。要求 2 の下で受容した穴」としている。本設計はその**上限つきの縮小形**（operator の lease ＋ peer の corroboration、ratchet、ゲート）を入れる。spec の C′ の節の書き換えが要る | 実装の承認時に spec を更新 | 受容した穴の範囲が変わる（無制限→T 以内） |
| Q-U8 | down の master の serving label 除去（V-U4）を P7 の範囲に含めるか | **含める**（K8s API 経由で LB から外す。rule 13 の「LB は送らない」） | 含めないと LB 経由の client は T 以内の窓と down 後の間、旧 master に送られうる |
| Q-U9 | 旧 §12 の Q-T のうち: Q-T2・Q-T15・Q-T13（attest）・Q-T16（窓の CAS#2）・Q-T10・Q-T8（lease を入れない）は**撤回・置換**。Q-T1（再起動で term を増やす）は §I-2.4 に残る（承認要）。Q-T3〜T7・T9 は有効 | 第 II 部 §12 の表に印を付けた | — |

## I-9 ユーザー判断項目 D-U1: lease 失効後の旧 master を、いつ書き込み可能に戻すか（A か B′）

**前提知識なしの説明**: flare は、各 partition に書き込みを受ける「master」と複製の「slave」を持ちます。operator（管理プログラム）が 5 秒ごとに全 node の生死を見て、master に届かなくなったら（連続 3 回、約 15 秒）slave を新しい master にします。ところが operator だけが旧 master に届かない場合、旧 master は client からは見えていて、自分が master のまま書き込みを受け続けられます（二重 master）。P7 はこれを防ぐため、operator が旧 master に「期限つき（lease、12 秒）の master 許可」を毎回延長し、延長が止まったら旧 master が自分で書き込みを止めます。残る問いが**「止まった旧 master を、何を根拠に再開させるか」**です。理由は 2 つの全く違う状況が同じに見えるからです: (1) operator 全体が落ちている（旧 master は本来そのまま続けるべき）、(2) operator は生きていて旧 master にだけ届かない（もうすぐ slave が昇格するので、旧 master は止まったままでなければならない）。

**Project/Milestone への影響**: P7（flared が古い master の書込を受けない、の設計）の完了条件「operator から確認できない旧 master の書込窓に上限をつける」と、止まる後続 Issue は P7 の実装 Issue（S2/S3）。この判断が無いと S3（再開）を実装に進められず、S2 は案 A で出る。

| 選択肢 | 中身 | 利用者に見える影響 | データ損失 | 運用リスク・コスト |
|---|---|---|---|---|
| **A**（単純・厳密） | lease が切れたら**常に停止**。再開は operator が戻って lease が来たときだけ | **operator が 12 秒より長く落ちると、全 master の書込が止まる**（今は止まらない） | 無し（書込が拒否されるだけ）。二重 master の窓は 0 | 実装が小さい。規則 12（operator が全不達なら何もしない）と矛盾。operator の障害が全体の書込停止に直結 |
| **B′（改訂 6）** | operator が全 node に heartbeat を送り、旧 master は **partition の全 member が答え、全員が operator に 8 秒以上接触されていない**と確認できたときだけ、2 秒の短い許可で再開（毎秒確認、1 つでも fresh・無応答なら即停止）。昇格前に slave への heartbeat が 3 秒連続していることを operator が確認 | operator 全体の障害では約 1〜2 秒止まって再開（今に近い）。**operator が戻ると約 5 秒以内に一瞬止まることがある**。**二重故障**（operator が 12 秒以上落ち、かつ member が 1 つ落ちている）では止まったまま。operator が生きていて failover が実行されない場合（circuit breaker）も止まったまま | 無し（窓は §I-4.2.1 の前提の下で 0。前提が崩れても最大 約 2 秒） | 実装が大きい（heartbeat、poll、昇格の settle、新しい op 2 つ）。V-U5・V-U6 の確認が要る |

**推奨: B′**（理由: 規則 12 と同じ向き＝operator 障害で全体を止めない。安全の論証は数値で閉じた。コストは二重故障と circuit breaker の停止で、どちらも「今は無制限に書ける」ことと引き換えの許容範囲）。**後から変えられるか**: できる（S3 が別段で、有効化は別承認。A を先に出して B′ を後から足せる）。**判断しないと**: S2 は A で実装でき、S3 は止まる。operator の障害で全 master が止まる状態で出荷される。**根拠**: 本書 §I-3 O4、§I-4.2.1、§I-4.4、E2E `term-probe-fail-lease-expiry-no-resume`。

**承認の範囲**: 実装・有効化は別の承認（P6 と同じ）。本書は設計の範囲訂正の改訂で、**コードは変えない**。

---

# 第 II 部 改訂 4 の本文（昇格に fence 証拠を要求する設計。**一部撤回**。各節の先頭に〔有効〕〔撤回〕〔改訂〕の印を付けた）

> 読み方: 第 I 部が現行。第 II 部の `§` の参照は、特に断らない限り第 II 部の節。**〔撤回〕の節は設計として採らない**（記録として残す）。〔改訂〕の節は第 I 部の対応する規則に置き換えた。

| 節 | 扱い | 対応 |
|---|---|---|
| §0.1 脅威モデル | 〔有効〕 | そのまま |
| §0.2 保証 G・限界、§0.3 要約 | 〔撤回〕 | 第 I 部 §I-1 の G′ に置換 |
| §1 今の事実・既存の単調な値 | 〔有効〕 | term を新設する根拠 |
| §2 設計の対象（T1〜T6） | 〔改訂〕 | 対象は「operator から確認できなくなった旧 master と、再起動・古い map による再主張」。T5（zombie）は O3/O4 の lease、T4（TOCTOU）は昇格を待たないので対象外 |
| §3.1 状態 | 〔改訂〕 | `held_term`・`undecided(needs_new_term)` は削除。F・`floor_holder` は有効 |
| §3.2 R1 | 〔有効〕 | O1 |
| §3.2 R2(a) | 〔有効〕 | O2(a) |
| §3.2 R2(b)(c)(e)（hint・ack・peer） | 〔撤回〕 | (c) は live lease（O2(b)）に置換 |
| §3.2 R3（serve 中の map の受け取り） | 〔改訂〕 | 降格・duplicate_term は O5。**fence 命令（`repl_term_fence`）は撤回** |
| §3.2 R4 | 〔有効〕 | |
| §3.2 R5 | 〔改訂〕 | 第 I 部 O2 の後ろの R5 |
| §3.3 書込関所とコスト | 〔改訂〕 | bool＋lease deadline の clock 確認（O3） |
| §3.4 永続の順序 | 〔有効〕 | |
| §3.5 peer の hint | 〔改訂〕 | `repl_lease_query`（O4。降格の方向のみ） |
| §3.7 割当の直列化・旧 holder の fence（E1/E2/E3、`fencing`、窓の検討、可用性の代償） | 〔**撤回**〕 | 昇格は待たない（規則 12）。§3.7.5 の可用性の代償は発生しない |
| §3.8 fence-attest（E3） | 〔**撤回**〕 | 人の判断で進める状態が存在しない |
| §3.6 boot nonce と ack | 〔改訂〕 | nonce は再起動の検出（stats）のみ。**ack は撤回**（live lease が代わる）。`node add` に nonce は足さない（V-T1） |
| §4 起動と再起動後（シナリオ） | 〔改訂〕 | (a)〜(d) の「再主張しない」は有効。(e)（operator が M1 を再び master にする＋M2 の fence 証拠）は**撤回**: operator は term +1 で M1 を割り当てるが、M2 が serve 中なら M2 は降格 map で止まる（旧 master は M2 が降格した後に割り当てられる＝同じ commit の map の順序）。 |
| §5 operator の発行規則（ledger・CAS#1/#2・証拠・ack） | 〔**撤回**〕 | 第 I 部 §I-2（commit 1 回で term を確定） |
| §5.3 既存の世代との関係 | 〔有効（読み替え）〕 | term は `fence.gen` / history `gen` / `node_map_version` と別軸。ledger に依らない |
| §6.1 ratchet、§6.2 の gate・混在・更新順・downgrade、§6.3 | 〔有効〕 | `term_cap`・`lease_cap` のゲート。S1 の「台帳」の語は node map の term に読み替える |
| §7 限界 | 〔改訂〕 | 1・3・4・6・7・8・9 のうち ledger・E3・fence 証拠に依存するもの（2・5・8 の一部）は撤回。残る限界は第 I 部 §I-1・§I-4.3 |
| §8 規模 | 〔改訂〕 | write 1 件: bool＋vDSO の clock 1 回。operator: 毎 tick に Master ごとの lease 1 往復。ledger の CAS は無い。窓の CAS#2 も無い |
| §9.1 R1〜R5 の表 | 〔改訂〕 | `T==F`・T<F・T>F と lease の有無の表。hint・fence 命令・台帳の状態機械の試験は撤回。§I-7.2 に置換 |
| §9.2 | 〔有効〕 | 旧 master の DB を F=5 で用意し、古い map・誤った割当で書込不可 |
| §9.3 E2E | 〔改訂〕 | `term-restart-*`・`term-full-restart` は有効（再起動で +1）。`term-zombie-*`・`term-race-*`・`term-fence-*`・`term-handover` の CAS#2・`term-ledger-rollback`・`term-leader-change`・`term-fence-attest` は**撤回**。置換は §I-7.2 |
| §10 P6 との関係 | 〔有効〕 | |
| §11 確認していないこと | 〔改訂〕 | 第 I 部 §I-6 の V-T 再分類・新 V-U に置換 |
| §12 未決事項 | 〔改訂〕 | 第 I 部 §I-8 の Q-U。Q-T の扱いは §I-8 Q-U9 |
| 付録 A・B | 〔採用しない〕 | 変更なし |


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

> **〔撤回: 改訂 5〕保証 G は昇格に fence 証拠を要求する前提。第 I 部 §I-1 の G′ に置換**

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

> **〔改訂: 改訂 5〕`repl_lease_query`（第 I 部 O4）に置換。降格の方向だけに使う点は同じ**

> 改訂 4: **この節は保証に含まれない**。peer の応答は誤接続・古い process の可能性があり、「競合なし」という肯定は**問い合わせの後に遷移が起きるので何も証明しない**（§3.7.2）。ここに残すのは**拒否の方向の hint だけ**。実装を省いても §0.2 の G は変わらない。

- 追加する問い合わせ: `repl_term_query <p>`（新しい text コマンド。応答は `TERM <seen_map> <serving_term|0> <role> <boot_nonce_hex>`）。既存の peer 接続（`repl_sync` と同じポート）。
- 呼ぶ契機: Master を適用する直前（R2(b)）と、boot 後 `undecided` の間に 1 回。**write 経路では呼ばない**。宛先は自分の map の同じ partition の他の copy。
- 判定（すべて**権限を減らす向き**）: 応答の `serving_term` または `seen_map` が `T` より高い → `term_hint[p]` に記録して `refused(peer_higher_term)`。**応答が無い・低い・同じ・肯定・不正 → 何もしない**（**許可の根拠にしない**。応答が無いことも、「競合なし」の応答も、`ok` にしない）。
- `term_hint` は**メモリのみ**。永続しない（古い・誤った相手の高い値で永続的に詰まらないため。悪意の偽造への防御としてではなく、非悪意の誤接続への備えとして）。map の term が hint 以上になれば解除する。
- **map から得た term は永続する**（R2 / R4 の batch）。map は今も権限の源（P6 §4.2.1b の表）で、信頼は増えない。

### 3.7 割当の直列化・再主張の禁止・旧 holder の fence（改訂 4。改訂 2・3 の全 copy 確認を置き換える）

> **〔撤回: 改訂 5〕昇格に E1/E2/E3 を要求し `fencing` で partition を止める設計。ユーザー確認（規則 12 が正）で撤回。再主張の禁止（T > F）だけ第 I 部 O2 に残す**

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

> **〔撤回: 改訂 5〕進めない状態が無くなったので不要**

進めない状態（旧 master が到達できず、E1・E2 が得られない）からの経路は、**分断の解消・旧 incarnation の終了の観測**（自動）か、**人の判断**（E3）だけ。**map・ack・peer の応答は進める根拠にならない**。

- **E3 の内容**: 「partition p の term T の incarnation（node N、`nonce_H`）は**停止している**。確認の根拠（電源断・VM 削除・ボリュームの切り離し・node の除去）」。
- **手段**: `flarectl term fence-attest <p> <T> --holder <node> --reason …`（実体は operator の CR の注釈 `flare.io/term-fence-attest`）。**operator だけが読み、台帳の CAS#2 に証拠として記録する**（flared には送らない。map には載せない。以前の flared 側の `term_attest` は不要になったので削除した）。
- **対象の一致**: attest の (p, T, holder, `nonce_H`) が台帳の `fencing.from` と**一致するときだけ**受理する。一回限りで、台帳に記録が残る（audit）。次の term の fence には使えない。
- **誰が**: P6 の rebuild / discard と同じ重さ（管理者 1 人、audit つき。Q-T13）。「その process が二度と書かない」は外部の事実で、flared にも operator にも検証できないため。
- **誤った attest の結果**: 旧 master が実は生きていれば、**二重 master の窓**ができる（§7-2）。窓の終わりは、旧 master が次の map（T+1 の Master 行）を適用して降格する、または operator の E1 の再試行（fence 命令）が届くとき。operator は attest 後も E1 を**試行し続ける**（届けば窓を閉じる。届かなくても進める）。
- **判断が要る状況の一覧**（operator が alert と condition で出す。「判断待ち」だけ書かない）: p の `fencing` が一定の観測回数を超えて続いているとき、原因（旧 holder 到達不能・kubelet が終了を報告しない）と、取りうる行動（分断の解消を待つ・node を確認して E3 を出す・対象 copy を discard して再作成）を示す。

### 3.6 新鮮さ: boot nonce と ack

> **〔改訂: 改訂 5〕nonce は stats での再起動の検出のみ。ack は live lease（第 I 部 O3）に置換**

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

> **〔撤回: 改訂 5〕台帳の 2 相の CAS・fence 証拠・ack は第 I 部 §I-2（commit 1 回で term を確定）に置換。§5.3 の世代の関係表だけ有効**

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

> **〔改訂: 改訂 5〕第 I 部 §I-8 の Q-U が現行。Q-T2・Q-T8・Q-T10・Q-T13・Q-T15・Q-T16 は撤回／置換。Q-T1 は §I-2.4、Q-T3〜T7・T9 は有効**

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
