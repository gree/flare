# 順序付き引き継ぎの master 不在の窓を 100 ms 級にする設計（S4、設計のみ）

Issue `flare-handover-window`（S4）。最新の改訂は「改訂 2」（P1 の 2 件。fencing の barrier と seal のロック手順）。基準: ブランチ `fix/handover-window` HEAD 05c51ca5（コード 9c1182a1）。
このブランチの変更は本書だけで、実装は含まない。関連文書:
`docs/handover-window.md`（前の job の窓内コスト削減）、
`docs/design-handover-history-continuation.md`（履歴の継続、prepare/arm/commit）、
`CLIENT-LATENCY-ROLL-2026-12-11.md` §1・§6 S4（目標と reviewer の指針）。

---

## 改訂 2（0294e9da への reviewer の P1 2 件。設計第 3 版。本節が改訂 1 の R1 の fencing 部分と R2 の seal 手順に優先）

> 状態: 設計のみ。コードは変えない。変更箇所は「【改訂 2: P1-1】」「【改訂 2: P1-2】」の印で示す。
> 旧記述のうち置き換えたものにも同じ印を付けた（R1 の fencing token の項、R2-2、§3.2 の `seal` の行、§6.2 の試験）。

### P1-1. 古い leader の fencing は「受け側で世代を線形化して確立する」barrier にする

**指摘は正しい。** R1 の「flared が partition ごとに見た最大の `leaderGen` より小さい要求を拒否する」は、
新しい leader が刻むまでは古い leader の操作を通す。lease の確認と intent の CAS は別オブジェクトで原子的でなく、
lease の確認の後に止まった leader（A）は、新しい leader（B）の世代を flared が観測する前に副作用を出せる。
「最大の観測値」だけでは fencing の根拠にならない。以下に置き換える。

#### (1) 世代の採番: lease ではなく、台帳オブジェクトの CAS で採番する

- `leaderGen` は `status.handovers` の台帳（CR、1 つのオブジェクト）の `fence.gen` に置く。**新しい leader は
  最初に、resourceVersion 付きの CAS で `gen = gen + 1`（と holder の識別子）を書く。** 成功した値が自分の `g`。
  CAS は線形化可能（単一オブジェクト）なので、`g` は一意で単調に増える。2 人が同時に取りに行っても値は別々で、
  小さい方が fence される（スラッシングは起きうるが安全）。
- lease は「誰が採番を試みるか」の選出と生存の目安にだけ使う。**lease の確認は安全性の根拠にしない**（R1 のとおり）。
- 旧記述の論点 (i)「lease の世代を使えるか」はこれで決着: 使わない。

#### (2) barrier: 副作用の前に、受け側へ世代を installed させる

leader（世代 `g`）は、各 fencing 点について **最初の副作用の前に** その点へ `g` を install し、install の応答を
揃えてから、はじめて副作用を出す。規則は 3 つ。

1. **install**: 参加する flared 全員（旧 master・successor・各 replica）へ `fence_install <g>` を送る。flared は
   排他ロックの中で `stored_gen < g` なら `stored_gen = g` を **fsync つきで永続化**して、現在の状態
   （open/sealed/discarded/committed と arm 済み version、適用済みの map の version、epoch、cursor）の
   スナップショットを返す。`stored_gen > g` なら `stale_leader` を返し、leader は直ちに停止する（再試行しない）。
   `stored_gen == g` は冪等に成功。
2. **全ての操作は `g` を運び、flared は排他ロックの中で `op.g == stored_gen` を検査する。** 状態を変える WriteBatch と
   **同じ原子的な区間**で検査する（検査してからロックを離すことはしない）。`op.g < stored_gen` は `stale_leader`、
   `op.g > stored_gen`（install が済んでいない）は `not_installed` で拒否する。つまり install は暗黙には起きない。
   対象は `open`・`fence_report`・`seal`・`arm`・`discard`・map の適用（V1/V2/V1'）のすべて。
3. **判断は install の後のスナップショットでする。** install の応答のスナップショットは、その flared について
   「以後 `g` より古い leader の操作が入らない」時点の状態で、安定している（変えるのは `g` の leader だけ）。
   leader は全員の install が済んだ後の状態だけから、§5.2 の分類（進める・戻す）を決める。

**なぜこれで足りるか（線形化の論証）。** flared F について、A の操作が F で受理されるのは、F の排他ロック内で
`stored_gen == a` のとき、つまり B の install が F に着く**前**。B の install の応答は、その受理の**後**の状態を含む。
B は全 F の install を揃えてから読むので、A が F ごとにどこまで進めていたかを B は漏れなく知る。
B の install の後は、A のどの操作も（遅延して届いたパケット、再送、停止からの再開のいずれでも）F が拒否する。
A が F1 では受理され F2 では拒否される中間状態は、「operator がその時点で落ちた」状態と同じで、§5.2 の分類表が
すでに任意の部分的な進行を扱う。**時計・lease・「最大の観測値」には依存しない。** A が B の `g` を知らなくても、
fence は受け側の原子的な検査だけで成り立つ。

**進む（V2）と戻る（V1'）の分岐**は、これまでどおり successor の flared の 1 点（`discard` と `commit` が排他）。
`discard` が成功した後に、A が `g` を持ったまま V2 を送っても、(a) 世代の検査と (b) V2 が運ぶ hid・digest と
discard 済みの記録の不一致で拒否される。V1' は **`discard` が成功してから**しか送らない。`discard` の成功は
その hid の commit を永久に不可能にするので、停止から戻った A が V1' を送っても（同じ内容、冪等）二重 master にならない。
**successor が到達不能のとき**: successor へ install も `discard` も届かない間は V1' を送らない
（successor が再起動して古い V2 を受ける穴が残るため）。待ちは `master_wait_ms`（20 s）を超えうるので alert を上げる。
pod が永久に失われたことが API で確かめられ（pod UID が変わり、その copy の記録が再び現れない）、
binding の 4 つ組が一致しない場合にだけ、install 無しで V1' に進んでよい。安全性を優先し、可用性は alert と運用で補う。

#### (3) 副作用ごとの fencing 点（正確な対応表）

| 副作用 | fencing 点（検査が原子的に行われる場所） | 世代の入れ方 | 古い leader の失敗のしかた |
|---|---|---|---|
| flared の操作（`open`・`fence_report`・`seal`・`arm`・`discard`） | 受け側 flared の排他ロック内。状態の WriteBatch と同じ区間で `op.g == stored_gen` | `fence_install` で永続化（fsync、窓の前） | `stale_leader`。状態は変わらない |
| map の配布（V1・V2・V1'）を各 pod の flared へ | 各 pod の flared の map 適用の排他区間。map は `(g, version, digest)` を運び、`g < stored_gen`（または version が後退）は拒否。適用した `g` は map の永続化と同じ書き込みで保存（追加の fsync なし）。**旧 master と successor は参加者なので install 済み**。それ以外の pod は install 済みとは限らない | 送信に `g` を載せる | `stale_leader`。install 前に届いた場合は適用されうるが、mastership を決めるのは参加者（上の分岐）なので、それ以外の pod が古い V2 を適用しても書き込みは successor で待つだけ（誤った master は生まれない）。その後の V1'（`g` が大きい）で上書きされる |
| `node-map` ConfigMap の書き込み（窓の後の反映と rollback の反映） | ConfigMap オブジェクトの resourceVersion。**B はこのオブジェクトにも最初の書き込みの前に `g` を annotation として CAS で install する**。以後の書き込みは「読んだ値の annotation の `gen == g`」を条件にした CAS だけ | annotation `fence-gen` | resourceVersion の 409。再読みで `gen > a` を見て中止。**盲目の再試行（新しい rv で同じ内容を書く）は禁止**（再読みのたびに gen を再検査） |
| intent の CAS と status の CAS（台帳） | 台帳オブジェクトの resourceVersion。**世代 `fence.gen` は同じオブジェクトにある**ので、採番（takeover）と以後の全書き込みが同じ CAS で直列化される。書き込みは「読んだ値の `fence.gen == g`」を条件にした CAS だけ | `fence.gen` | 409、または再読みで `gen > a` を見て中止 |
| `Lease` の更新 | 世代の fencing 点ではない（選出の目安だけ）。lease を持っていても `g` が古ければ上のどの点でも拒否される | なし | 該当なし |

- 窓の中の副作用（`fence_report`・`seal`・V1/V2 の送信）の fencing 点は上の 1 行目と 2 行目で、**窓の前に install が
  済んでいる**。窓の中に新しい往復や fsync は足さない（検査は既存の排他区間の中、世代の保存は既存の書き込みに同乗）。
- operator 側の「送信前の lease とローカル期限の確認」は、これまでどおり早く中止するための最適化にすぎない。

#### (4) 試験: 「古い leader が遅れて再開する」（fencing 点ごと）

停止の手段は、operator の各ステップの前後で止める seam（ファイルで制御する一時停止。既存の
`FLARE_TEST_*` 系と同じ方式）で入れ、止めている間に B を起動して必要なところまで進めさせてから A を再開する。
各試験で共通に検査する: 0 エラー、ACK 済みの欠落 0、いつでも master が 1 つ以下、A の副作用が 0
（拒否の件数と理由が出力に出る）。

| 試験 | 手順 | 期待 |
|---|---|---|
| S-F0（reviewer の筋書き） | A が lease を確認した直後に止める。lease を失効させ B が採番・install。A を各位置（`fence_report` の前、`seal` の前、V2 の送信の前、V1' の送信の前）で再開 | A の全操作が `stale_leader`。B の handover が成功／rollback のどちらでも結果が壊れない |
| S-F1 flared | B が install 済みで rollback（`discard` → V1'）した後、A が `open`・`seal`・`arm`・`discard`・V2 を各 flared（旧 master・successor・replica）へ送る。パケットを遅延させて B の install の後に届く場合と、A が止まって再開する場合の両方 | `stale_leader`、flared の状態・epoch・cursor が不変。successor は master にならない |
| S-F1b 部分 install | B が一部の flared にだけ install して落ち、C が採番。A・B の遅延した操作が着く | A・B ともに `stale_leader`。C の分類が、部分的な進行から正しく進める／戻す |
| S-F1c 受理後に停止 | A が successor への `seal` を成功させてから止まる。B が install してスナップショットで sealed を見て進める（または戻す） | B の分類が sealed を反映し、A の `seal` の副作用が二重にならない |
| S-F2 map | B が rollback（V1'）後、A が V2 を全 pod へ送る。逆に B が前へ進んだ後、A が V1'・V1 を送る | 前者: install 済みの参加者は拒否、未 install の pod が適用しても書き込みは待ちで終わり、V1' で収束。後者: V1' は A が `discard` 成功を持たないので送られない（持っていても hid が commit 済みで `discard` が成功しない）。`g`・version の後退を拒否 |
| S-F3 ConfigMap | (a) A が ConfigMap を読んだ後に止まり、B が書く → A の CAS が 409。(b) A が読む前に止まり、B が `fence-gen` を install した後に再開 → A は読んで中止（書かない）。(c) V2 を書こうとする A と、rollback の V1' を書く B | いずれも A の書き込みが 0。(c) で ConfigMap が V1' のまま |
| S-F4 台帳 | A が台帳を読んだ後に止まり、B が採番（`gen` を上げる）。A が status・intent を CAS | 409。再読みの後に `gen` 不一致で中止し、盲目の再試行をしない（再試行ループが世代を再検査することを単体で確認） |
| S-F5 採番の競合 | A と B が同時に採番 | 値が別々。小さい方の操作は大きい方が install した flared で拒否される |

### P1-2. seal は cursor の待ちをロックの外で行い、ロックの中では再確認して原子的に pause + seal する

**指摘は正しい。** 改訂 1 の R2-2 と §3.2 の `seal` の行は、「排他ロックの中で cursor == L を確認し」と読め、
§3.2 の旧記述は「排他ロックの中で、cursor == L になるまで最大 `wait_ms` 待つ」と書いていた。ロックを持ったまま待つと、
cursor を進める follower が止まり、待ちが解けない（または解けるのが deadline になる）。次の手順に置き換える。

`seal <hid> <g> <L> <left_master_id> <left_incarnation> <deadline> [<S> <master_id'>]`

1. **ロック外の待ち（follower は動き続ける）。** ロックを持たずに、cursor が L に届くまで待つ。follower は
   通常どおり進み、届いた時点で cursor の条件変数が起こす（R2-4(a) で follower も起こしているので idle 周期は挟まらない）。
   待ちは `deadline`（呼び出しの `wait_ms` から決めた絶対時刻）まで。この間は他の操作（discard・stats 等）を妨げない。
2. **ロック内の再確認と原子的な pause + seal。** cursor == L になったら、排他ロックを取り、**ロックの中で再確認**する:
   cursor == L、`op.g == stored_gen`（P1-1）、epoch・master_id・incarnation・open 記録が一致、follow が
   `following`/`idle` で needs_rebuild でない、deadline 内。すべて満たしたら、同じロックの中で
   follower を pause し（cursor を固定）、successor は S と master_id'（`cursor > seq` の分岐を含む）を決め、
   replica は引数の S・master_id' を採り、open → sealed を **1 回の WriteBatch（sync）** で永続化し、ロックを離す。
   ロックを持つ時間は「再確認 + pause + 1 回の fsync」だけで、待ちを含まない。
3. **再確認が失敗したら**（cursor が L でなくなった: follower の再接続・rebuild・epoch の変化など）、ロックを離して
   1 に戻り、deadline までに再試行する。L は V1 の後の旧 master が書き込みを受けないので動かず、再確認は通常 1 回で通る。
   再試行は異常系で、窓は 1 往復（テスト環境 1〜3 ms、本番相当 2〜6 ms）ずつ延びる。
4. **deadline を過ぎたら** `refused:tail_behind`（open のまま、ロックは持っていない）。operator は R3 の規則で扱う:
   successor の `tail_behind` は rollback（`discard` → V1'）、replica の `tail_behind` はその replica を継続から外す。
   継続なしの昇格にはしない。

試験: (a) seal の待ちの間に follower が cursor を進められること（seam で follower に遅れを作り、待ちの最中に
別の admin 操作と follower の進みが止まらないことを確かめる。ロック内の待ちに戻ると失敗する）。
(b) 待ちが解けた直後、ロックを取る前に cursor を L からずらす seam（follower の再接続）で、再確認が失敗して
ロックを離し、再試行で成功すること、deadline で `tail_behind` になり rollback すること。
(c) 再確認の失敗時に open が不変であること。(d) seal 中に落ちても cursor と S が食い違わない（WriteBatch の原子性、変更なし）。
**要確認（S4-2 の着手条件）**: follower の適用が排他ロックと干渉する範囲（follower が共有ロックで進むのか）を
コードで確かめ、ロック外の待ちで進めることを単体で縛る。

### 改訂 2 後の窓の見積り

| 変更 | 窓への影響 |
|---|---|
| P1-1 の install（採番 CAS、`fence_install`、ConfigMap の annotation の CAS） | **窓の前**（fencePlanned の前）で済ませる。窓の中は 0。引き継ぎ時の takeover では窓の外の復旧時間が数百 ms〜数秒延びる |
| 操作が `g` を運び検査される | 既存の排他区間内の整数の比較。世代は既存の書き込み（open・map の永続化）に同乗するので、窓の中の fsync は増えない。+ 1 ms 未満 |
| P1-2 の seal（ロック外の待ち + ロック内の再確認） | 正常時は改訂 1 と同じ（待ちは cursor の到達で、ロックは再確認 + pause + fsync だけ）。異常時の再試行が 1 往復ずつ加わる |

**見積りは変わらない**: 案 B（窓内の API 書き込み 0、follower を起こす）で、テスト環境 15〜55 ms、本番相当 30〜100 ms。
ただし、**窓の外**が増える（採番と install の往復、全参加者の応答待ち）ので、handover の開始から fence までの時間は
数百 ms 長くなる。参加者が 1 つでも install に応答しなければ fence に進まない（窓は始まらない）。

### 改訂 2 の対応表と残る論点

| 指摘 | 変更した節 | 残る論点 |
|---|---|---|
| P1-1 | 本節 P1-1。R1 の fencing token の項・試験を置換。§6.2 に S-F0〜S-F5 を追加 | (i) 採番の CAS 競合時の待ち方、(ii) 未 install の pod が古い V2 を適用したときの見かけの待ちの上限（`master_wait_ms` 未満であること）、(iii) successor 不達時の最長待ちと alert の閾値、(iv) 旧版の operator（`g` 無し）の移行期間（`g` 無しの操作は install 済みの flared が拒否するので、flared 先行の展開は不可。operator 先行にする） |
| P1-2 | 本節 P1-2。R2-2・§3.2 の `seal` の行を置換 | follower と排他ロックの干渉範囲の確認（コード）。再確認の失敗の頻度 |

---

## 改訂 1（reviewer の意見 1〜7 への対応。本節が §0〜§9 に優先する）

> 状態: 設計のみ。コードは変えない。S4-1（flared 変更なし）を最初の段に据える点は変えない（意見 7）。
> S4-2・S4-3 は本改訂の後に再相談する。各項の末尾に、直した節と残る論点を書く。
> 以下の R1〜R7 は、該当する旧節（§3〜§9）の記述を置き換える。旧節の該当箇所には「改訂 Rn」の印を付けた。

### R1. SAF-09 と durable intent（意見 1。§4.3・§4.4・§5・§9 Q1 を置き換え）

**version の予約だけでは足りない**（指摘のとおり）。「map は永続化されてから送る」を守るため、
窓の前に **durable intent** を 1 つ、**1 回の書き込み（1 つのオブジェクトの CAS）で**書く。

| intent の中身（すべて同じ書き込み） | 内容 |
|---|---|
| `hid`、`partition`、`binding` | successor・旧 master・各 replica の (pod_uid, boot_id, incarnation, copy_id)（R5） |
| version 範囲 | V1、V2、V1'（rollback 用）を**この順の連番**で予約（V1 < V2 < V1'）。予約は「永続化済みのどの version より大きい」規則に含める |
| **V2 の完全な payload** | 窓の中で送る node-map の**バイト列そのもの**（不変）。同じオブジェクトに V1・V1' の payload も入れる |
| `digest` | 3 つの payload それぞれの sha256 と全体の digest |
| `leaderGen` | この intent を書いた leader の世代（fencing token、下記） |
| 期限・`openTtl` | |

- **窓の中で送るものは、この payload と byte 一致のものだけ。** operator は送信の直前に digest を再計算して
  intent と比べる（不一致なら送らず rollback）。窓の中で map を組み立て直さない。
- V2 の payload が L に依存しないことが前提（V2 の内容は「successor が master、replica が slave」の配置だけ。
  S・L・E'・master_id' は flared の記録に入り、map には入らない）。**要確認**: V2 に L 依存の欄が無いことを
  map 生成のコードで確かめる（S4-3 の着手条件。依存があればその欄は窓の後の map で更新する）。
- これで SAF-09 は文字どおり守られる。窓で送る map は**送る前に永続化済み**（intent の中）。窓の後にするのは
  「その payload を `node-map` ConfigMap に反映する」ことだけで、新しい内容は作らない。leader が死んでも
  新しい leader が intent を読み、同じ payload を再送する（node は version と digest が同じ map を無視するので冪等）。
- 窓の中に ConfigMap 反映が無い間に pod が再起動したら: ConfigMap の V1 を読んで起動し、node-sync で V2 を受ける。
  V2 が届くまでは master 待ち（待ちでありエラーではない、R6）。取り残しは、窓の後の ConfigMap 反映と
  新しい leader の再送で閉じる。

> 【改訂 2: P1-1】下の「1. fencing token」の「flared が見た最大の `leaderGen` より小さい要求を拒否する」だけでは、新しい leader の世代を flared が観測する前の古い leader の操作を通すため不十分。改訂 2 の install barrier（受け側での世代の確立と、操作ごとの `op.g == stored_gen` の検査）に置き換える。2 の分岐の論証は改訂 2 に統合した。

**「pre-window の lease 世代確認 + ローカル期限」が stale leader を fence するという主張は、取り下げる。**
確認と送信は原子的でない。確認の後に operator が停止（SIGSTOP、VM の停止、長い GC・スワップ）すれば、
ローカルのモノトニック時計では期限内でも、実際の lease は失効して別の leader が動いている。時計の進みの差もある。
operator 側の確認は「早く中止する」ためだけに残し、安全性の根拠にはしない。根拠は次の 2 つ（flared 側）:

1. **fencing token。** 窓の RPC（`open`・`fence_report`・`seal`・`discard`、V1/V2/V1' の map の配布）はすべて
   `leaderGen` と intent の digest を運ぶ。flared は partition ごとに見た最大の `leaderGen` を、open 記録と
   同じ書き込みで永続化し、それより小さい要求を拒否する。新しい leader が最初の操作（discard か再送）で自分の
   `leaderGen` を刻むと、その後の stale leader の送信はすべて拒否される。map の適用側も `leaderGen` を比べる
   （要実装。S4-2 の flared 変更に含める）。
2. **進む（V2）と戻る（V1'）の分岐を successor の flared の 1 点にする。** rollback は、successor へ `discard` を送り、
   それが成功（= まだ commit していない。以後 seal/commit を拒否する）してから、初めて V1' を旧 master へ送る。
   commit 済みなら `discard` は `committed` を返し、戻れず進む。`discard` の後に stale leader が V2 を送っても、
   successor は **hid の記録が無い／discard 済みの V2 では master にならず、適用を拒否する**
   （V2 は hid と digest を運び、successor は自分の sealed 記録と一致するものだけを受ける。要実装）。
   これで「V1' と V2 が同時に存在しない」は、leader が 1 人という前提ではなく successor の原子的な状態で保たれる。

【改訂 2: P1-1】試験は改訂 2 の S-F0〜S-F5 に拡張した。以下は元の筋書き。

試験: fence の後に leader A を停止 → leader B が引き継いで rollback（discard → V1'）→ A が再開して V2 を送る。
A の送信が successor と全 pod に拒否され、旧 master が master に戻っていること。逆（B が前へ進み、A が再開して
V1' を送る）も、V1' が `leaderGen` で拒否され、successor が master のままであること。

残る論点: (i) `leaderGen` に lease の世代を使えるか（使えなければ intent の CAS で採番）。(ii) 古い operator が送る
token 無しの map の移行期間の扱い。(iii) V2 の payload が L に依存しないことの確認。

### R2. open の間も follower は止めない（意見 2。§3.1〜§3.3・§7 を置き換え）

指摘のとおり、open で follower が止まれば、successor/replica の WAL は fence の前から遅れ、L との差が窓に
持ち込まれる。**コードの現状**（本改訂で確認）:

- 今の pending は動いている follower を**止めない**。`history_replica_pending()` は、動いている follower の判定の**後**で、
  follower を**新しく起動する**経路だけを塞ぐ（`cluster.cc:2852`）。動いている follower は、期待される source が
  変わらない限り止まらない。V1（master/down の placeholder）も、すでに追っている follower を残す
  （`cluster.cc:2808〜2822`、L まで届かせるため）。
- 初版 §3.2 の「open でも止める」は、**pending があれば起動しない**ことを指していた。open 中に follower が落ちる
  （接続切れ、再起動、`needs_rebuild`）と、再開できずに差が広がる。これが問題の本質。

**設計（改）**:

1. **open は follower を止めない。** 起動の禁止を、「新 master（open が記録した旧 master 以外）を source とする起動」だけに
   絞る。旧 master（from_epoch の history）を source とする再接続は、open の間も許す。新 master を source とする起動は
   今と同じく commit まで禁止（古い位置で新 master に問い合わせて履歴が混ざるのを防ぐ、という既存の理由は変わらない）。
2. **follower が止まるのは seal のときだけ。** 【改訂 2: P1-2】cursor == L の待ちはロックの外で行い（follower は進み続ける）、
   ロックの中では再確認して follower を停止し cursor を固定、S の記録と同じ WriteBatch で永続化する。待ちをロックの中で行わない。seal の時点で follower が止まっていれば
   （落ちている・`needs_rebuild`）、seal は `follower_not_following` を返す。
3. **fence の前に遅れを確認する。** 窓の前の最後の再検証で、successor と各 replica の follow 状態が `following` で、
   遅れ（`latestSeq - cursor`、時間に直して `lagMs`）が閾値（既定 20 ms 相当、設定可）以下であることを要求する。
   満たさない replica は継続から外す。successor が満たさなければ **fence に進まず待つ**（上限を超えたら handover を延期）。
   窓の長さを決める最大の変数は fence の時点の successor の遅れなので、窓の前に抑える。
4. **follower の idle 周期（新しい発見）。** follower は追いついたとき `_wal_follow_poll_interval_usec`
   （既定 200 ms）だけ眠る（`handler_wal_follower.cc:197`）。fence 直後の最後の数件は、最悪 200 ms 後にしか取られない。
   これは窓が 100 ms 級にならない第二の原因。対策（組み合わせてよい）:
   (a) `seal` が follower を条件変数で起こし、今すぐ pull させて cursor == L まで待つ（flared の小変更、S4-2）。
   (b) `fence_report` の応答の直後に operator が `await <hid> L`（読み取りのみ）を successor と replica へ並列に送り、
   同じく起こす。
   (c) open が立っている間だけ周期を 5〜10 ms に下げる（通常の周期は変えない）。S4-1 では、ini の周期の設定で
   代用できるかを先に確かめる。
5. 試験: open の後に successor の follower の接続を断ち（`FLARE_TEST_FOLLOW_PAUSE_FILE` 系の seam）、旧 master を source に
   再接続して遅れが閉じること。V2 の前に新 master を source とする起動が起きないこと。seal の途中で落ちても
   cursor と S が食い違わないこと。

残る論点: 起こす実装の選択（a/b/c）、遅れの閾値の既定。

### R3. seal が `tail_behind` のとき（意見 3。§9 Q8 を置き換え）

「継続なしで昇格」は**取り下げる**。successor が L に届かないまま昇格すると、旧 master で ACK 済みの書き込みを
持たない master が生まれる（ACK の損失）。**新しい規則**:

| 状況 | 処置 |
|---|---|
| successor の seal が `tail_behind` | follower を起こして `wait_ms`（既定 200 ms）で 1 回、続けて窓の予算（合計 1 s を目安）の中で再試行する。届かなければ **rollback**: successor へ `discard` → 成功したら V1' を旧 master へ（R1）。**旧 master が生きていれば必ずこれ**。窓は rollback の分だけ延びる（クライアントは待つだけでエラーにならない、R6） |
| replica の seal が `tail_behind` | その replica を継続から外す（`discard`。full rebuild になる）。ACK 済みのデータは successor にあるので失われない。sealed の replica が 0 台になる場合は R4 の gate に従う |
| 旧 master が失われた（fence の後に落ちた・到達できない）、かつ seal の前 | **handover の中では昇格しない。** handover を `needsOperator` で止め、旧 master の復帰を待つ（V1 は永続化済みで、旧 master は再起動後も master にならない）。判断は既存の failover の経路に委ね、その経路は今のとおり **NOT LOSS-FREE failover として alert を上げる**（ACK の損失が起きうる唯一の経路）。handover が自分で継続なしの昇格を選ぶ経路は作らない |
| 旧 master が失われたが seal 済み（successor が L まで持つ） | 進める（ACK の損失は無い） |

「旧 master が生きている」の判定は、旧 master の `fence_report` の応答、または stats が読めたことに限る。
**読めない = 失われた、と断定しない**（分断かもしれない）。handover は止まり、down の判定は既存の failover の
経路（別の閾値）が行う。handover は down 判定を代行しない。
残る論点: 旧 master 不達のまま待ち続ける最長時間。クライアントの待ちは `master_wait_ms`（既定 20 s）を超えるとエラーになるので、
超える前に failover の判断を出す運用の閾値（alert）を決める必要がある。

### R4. successor 先の V2 の保証範囲と試験（意見 4。§4.2 の順序・§9 Q3 を置き換え）

**WAL_PIN だけでは「successor を失っても ACK 済みの書き込みが残る」ことは示されない**（指摘のとおり）。
WAL_PIN は successor が S 以降の WAL を保持して replica が追いつけるようにするだけで、successor を失えば
その WAL ごと無くなる。保証の範囲を次のとおり明示する。

| 区分 | 保証 |
|---|---|
| fence より前に ACK された書き込み（≤ L） | sealed の replica が 1 台以上あれば、V2 の後に successor を失っても**残る**（replica の cursor == L が seal の時点で永続化済み）。**sealed の replica が 0 台なら、successor を失うと失われうる。** したがって昇格の gate に「partition に replica が設定されているなら、sealed の replica が 1 台以上」を加える（満たさなければ rollback。replica を直してから再試行）。元々 replica が 0 台の partition は対象外 |
| V2 の後に ACK された書き込み（> L） | 通常の非同期レプリケーションの保証と同じ（replica に届く前に master を失えば失われうる）。順序（successor 先・replica 先）によらないが、successor 先は「successor が書き込みを受け始めた時点で、replica がまだ新 master の follower を始めていない」区間が長い。その区間に successor を失うと、replica 先より失う量が増えうる |

**試験（§6.2 の 2 に追加）**: 「V2 の後、replica が追いつく前に successor を失う」を決定的に作る。replica の follower の
起動と commit を遅らせる seam（`FLARE_TEST_FOLLOW_PAUSE_FILE`、`FLARE_TEST_HISTORY_COMMIT_DELAY_FILE`）で
replica を L に留め、V2 の後に successor へ書き込んで ACK を得てから successor を落とす。検査:
(a) ≤ L の ACK 済みの欠落が 0、(b) > L の ACK 済みは欠落してよいが、**NOT LOSS-FREE failover として alert が上がり、
欠落件数が結果に出る**（黙って失われない）、(c) replica が残した sealed の pending（E'）と、その replica が新 master に
昇格するときの epoch が衝突しない（**要確認**: 昇格の epoch の採番が sealed の `to_epoch` E' を超えること）、
(d) 履歴が二重にならない。successor 先・replica 先の両方向を試し、successor 先を既定にするかはこの結果で決める。
残る論点: sealed の replica が 0 台のときの既定（rollback）を設定で緩めるか。

### R5. POD_UID を stats に出す（意見 5。§4.2 の UID の項・§9 Q4 を置き換え）

- operator が pod template に downward API の環境変数 `POD_UID`（`metadata.uid`）を足し、flared が起動時に読んで
  stats に `pod_uid` として出す。pod template の変更なので、展開は rolling update を伴う
  （既存の pod は `pod_uid` を出さない）。
- binding は **(pod_uid, boot_id, incarnation, copy_id) の 4 つ組**で扱う。窓の前に API から読んだ UID と flared が
  名乗る `pod_uid` の一致を確かめ、窓の中の再検証は 4 つ組が事前の記録と**完全一致**であることを見る（API 読み取り無し）。
  `open`・`seal` は、引数の `pod_uid` が自分の `POD_UID` と一致しなければ拒否する（IP の再利用で別の pod に届いた
  open/seal を flared が最後に止める）。
- `pod_uid` を出さない pod が 1 つでもあれば、窓の中の API 無しの経路は使わず、S4-1 の経路（窓の前に UID を API で読む）に
  落ちる（互換）。
- 試験: pod を削除して同名・同 IP で作り直した直後の open/seal が `pod_uid` 不一致で拒否されること。stats の
  `pod_uid` が API の UID と一致すること。
残る論点: 全 pod が出すようになってから S4-3 を有効にするゲートと、rolling update の順序。

### R6. V1 の配布中に古い pod 経由で来る書き込み（意見 6。§9 Q5 を置き換え）

**実際の経路で確認した（`src/lib/cluster.cc`）。待ちであり、クライアントのエラーにならない。**

1. 古い map（master = 旧 master）の pod が書き込みを受けると、旧 master へ転送する（proxy リスト付き）。
2. 旧 master が V1 を適用済みなら、V1 は master/down の placeholder（partition の master key が空）。転送された書き込みは
   `local_proxy_request` だが、`_is_partition_master_sender`（`cluster.cc:3166`）は「送り元が自分の map で master」でなければ偽
   （送り元は slave）なので、replica としての適用の枝（`cluster.cc:2308〜2315`）に入らない。次の
   `p.master.node_key.empty()` の枝（`cluster.cc:2333〜2343`）で `write_section_leave()` して
   **`wait_map_change` で map の世代が変わるまで条件変数で待つ**。`master_wait_ms`（既定 20000 ms、
   `ini_option.h` の `default_master_wait_msec`）を超えて初めて `proxy_request_error_partition` を返す。
3. 待った書き込みは、V2 が旧 master に届いて master が successor になると、ループ先頭へ戻って successor へ転送される
   （転送が送られなかった場合の再ルーティング `reroute`、最大 5 回、がある。過去の障害の対処）。
4. 旧 master が V1 を適用する**前**に着いた転送はそのまま適用される（≤ L に含まれる。`fence_report` が
   `in_flight == 0` を待つ理由）。V1 の後に着いたものは上のとおり待つ。
5. 古い pod が自分も V1 を受けた後は、自分の map の master が空なので自分の側で待つ（書き込みは `cluster.cc:2321〜2343`、
   読み取りは `_read_wait_for_master`、`cluster.cc:1435`）。転送側の同期待ち（`q->sync()`）は `net_read_timeout`
   （既定 10 分）の範囲なので、20 s の待ちでは途中で切れない。

制約: **窓は `master_wait_ms` より十分小さく保つ**（超えるとエラーになる）。rollback や旧 master 不達で窓が延びる
場合（R3）にも当てはまるので、その間に alert を上げる。

**E2E に足す（S4-1 から）**: V1 の配布を 1 台の pod だけ遅らせる seam（node-sync の送信の遅延。既存の
`FLARE_TEST_DROP_FIRST_NODE_ADD` と同系統）で、遅らせた pod の LB 経路から高速書き込みを流し、
(a) クライアントのエラー 0、(b) その pod 経由の応答時間が「窓 + 遅延」で `master_wait_ms` 未満、
(c) 待った書き込みの ACK 済みが successor にあり、旧 master が V1 の後に適用していない、
(d) 待ちの失敗（`master_wait_end(false)`）の件数が 0。読み取りの待ち（`source_gated`・`follow_guard`）の E2E が
既にあるかは未確認なので、確認して足す。

### R-est. 改訂後の窓の見積り

| 変更 | 影響 |
|---|---|
| R2: follower を止めない + 遅れの確認 | tail の待ち = fence 時点の遅れ（閾値 20 ms 以下）+ follower を起こして 1 回の pull（kind 2〜10 ms、本番相当 5〜20 ms）。**起こさないと idle 周期（200 ms）が最悪そのまま足される** |
| R1: intent が payload を持つ | 窓の中の API 書き込みは 0 のまま。窓の前の書き込みは 1 回の CAS（窓の外） |
| R3: tail_behind は rollback | 正常時は変わらない。`tail_behind` の handover は失敗として記録され、窓は rollback の分（数十 ms〜数秒）延びる。**p100 は成功した handover と rollback した handover を分けて報告する** |
| R4: sealed の replica ≥ 1 | seal は replica へ並列（変わらない）。0 台のときは rollback |
| R5: UID を stats から | 窓の中の API 読み取り無し（変わらない） |

**新しい見積り（§7.1 を置き換え）**: 案 B（窓内の API 書き込み 0）で follower を起こす前提 —
kind **15〜55 ms**、本番相当 **30〜100 ms**（初版より +5〜15 ms）。follower を起こさず周期の設定だけを詰める場合は、
周期 10 ms で +最大 10 ms 程度。周期 200 ms のままなら +最悪 200 ms で、100 ms 級に届かない。
案 A（窓内に ConfigMap の CAS 1 回）は変わらず、+0.2〜0.5 s。R1 により、SAF-09 を文字どおり満たす案 B が成り立つので、
SAF-09 を理由に案 A へ戻る必要は無くなった（reviewer が R1 を受け入れた場合）。これらは推定で、kind の実測
（05c51ca5 の E2E）で置き換える。

### R7. 段の計画（意見 7。§8 を補う）

S4-1（flared 変更なし）が最初の段であることは変えない。S4-1 に入れるのは: R6 の E2E、R2-3 の fence 前の遅れの確認
（operator のみ。stats の `follow`・`latestSeq` の差）、R2-4(c) の周期の設定で代用できるかの確認。
S4-2 の flared 変更に加わるのは: seal での follower の停止と起こし（R2）、`leaderGen` と V2 の hid/digest の検査（R1）、
`pod_uid`（R5）、旧 master を source とする再接続の許可（R2）。S4-2・S4-3 は本改訂の後に再相談する。

### 改訂の対応表

| 意見 | 変更した節 | 残る論点 |
|---|---|---|
| 1 | R1（§4.3・§4.4・§5・§9 Q1 を置換） | `leaderGen` の採番元、token 無しの map の移行、V2 が L 非依存であることの確認 |
| 2 | R2（§3.1〜§3.3・§7 を修正） | 起こす実装の選択、遅れの閾値 |
| 3 | R3（§9 Q8 を置換、§3.2 の seal の行を修正） | 旧 master 不達の最長待ちと alert の閾値 |
| 4 | R4（§4.2 の順序・§9 Q3 を置換、§6.2 に試験を追加） | sealed の replica 0 台の既定、昇格 epoch の採番の確認 |
| 5 | R5（§4.2 の UID 項・§9 Q4 を置換） | UID 導入の rolling update の順序 |
| 6 | R6（§9 Q5 を置換、E2E を S4-1 に追加） | 読み取り経路の既存 E2E の有無 |
| 7 | R7（§8 は変更なし） | S4-2/S4-3 は再相談 |

---

## 0. 結論（初版。上の改訂 1 が優先）

1. **100 ms 級は、条件付きで届く。** 窓の中を「fence → 旧 master の最終 L を 1 回読む → tail drain →
   successor/replica を seal → V2 を successor へ、次に全 pod へ」に畳み、窓内の k8s API 書き込みを
   **0 回**にし、窓内の node RPC を**直接・並列・接続済み**にしたとき、窓の下限は
   本番相当（API RTT 0.2〜0.5 s、node RPC 1〜3 ms、ネットワーク SSD の fsync 2〜8 ms）で
   **おおよそ 30〜80 ms**、kind で **10〜40 ms**（§7）。
2. **窓内に API 書き込みが 1 回でも残ると、本番相当では 100 ms 級に届かない**（+0.2〜0.5 s）。
   そのため設計の中心は「窓内の CR status / history intent / node-map ConfigMap の書き込みを、
   窓の前の『条件付き pending』と窓の後の『確定』に分ける」ことにある（§4・§5）。
   ただしこれは SAF-09（「map は version が永続化された後にだけ送る」）の読み方に関わる。
   **reviewer の判断が要る（§9 Q1）。** 判断が否なら、窓内に ConfigMap の CAS を 1 回残す案 A
   （kind で 100〜150 ms、本番相当で 0.3〜0.6 s）が最良の上限になる。
3. flared に足すもの: 履歴の pending 記録を **open（S・L なし、旧 master の履歴に紐づく）→ sealed（S・L 確定）→ committed**
   の 3 段にし、旧 master に `fence_report`（L と各種カウンタを 1 回、原子的に）、
   successor/replica に `seal`（cursor が L に届くまで flared 側で待ち、届いたら S を確定して永続化。
   届かなければ拒否）を足す。commit は今の arm-gated commit（V2 の適用）を変えない。
4. 最初の段（Stage 1）は flared を変えず、operator だけで窓を数百 ms 〜 1.5 s 短縮できる見込み
   （窓内の逐次 API 書き込みと exec の残りを除く）。Stage 2 で flared の seal を入れ、Stage 3 で
   窓内の書き込みを 0 にする。最大の削減は Stage 2 + 3 の組で、単独の Stage 2 は
   API 書き込み 1〜2 回（案 A）を残す（§8）。

---

## 1. 現状（9c1182a1）と窓の定義

**窓**: 旧 master が V1 を適用して書き込みを受けなくなった時点から、successor が V2 を適用して
master として書き込みを受ける時点まで。クライアントの要求はこの間、各 pod の
`_read_wait_for_master` / 書き込みの master 待ち（`cluster.cc`、`wait_map_change`）で、
**map の世代が変わるまで条件変数で待つ**（ポーリングではない）。したがって窓が終わる時刻は
「各 pod が V2 を適用した時刻」で、待ちはそこで即座に解ける。pod ごとに V2 の到着が違うと、
その pod にいる要求の待ちはその分だけ長くなる。

前の job の後の窓内の逐次ステップ（`docs/handover-window.md` の計測を、前の job が削った後の形で並べたもの。
kind の計測は実行中で、数値は推定）:

| # | 窓内ステップ | 性質 | 種別 |
|---|---|---|---|
| 1 | V1 配布 + drain の読み取り（100 ms 周期） | 配布は node RPC、drain は stats 読み取りのポーリング | node RPC |
| 2 | `preparing` の status 書き込み | CAS（lease 確認つき） | API 書き込み |
| 3 | continuation prepare（旧 master/replica の stats、`promote_prepare`、`prepare`） | 直接読み取り + 変更系は exec | node RPC / exec |
| 4 | `committingReplicas` の status 書き込み | CAS | API 書き込み |
| 5 | V2 promotion commit（gate の読み取り、history intent の書き込み） | pod UID は API 読み取り、history は CAS | API 読み書き |
| 6 | arm（replica） | exec | exec |
| 7 | `V2 recorded` の status 書き込み | CAS | API 書き込み |
| 8 | targeted V2 send（node-map ConfigMap 書き込み、pod 一覧、node-sync） | API 書き込み + RPC | 混在 |
| 9 | `promoting` の status 書き込み | CAS | API 書き込み |
| 10 | arm（successor） | exec | exec |
| 11 | V2 publish（全 pod） | RPC | node RPC |

API 書き込み（CAS）が 5〜6 回、exec が数回残る。本番相当で API RTT が 0.2〜0.5 s なら、
**この構造のままでは窓は最良でも 2〜4 s で、100 ms には届かない。** 窓の大半は「API 書き込みの回数」と
「逐次の exec」であり、flared の仕事量ではない。

**前の job が移せなかったもの**（`docs/handover-window.md` 「What could NOT be moved」）:
continuation prepare・昇格の evidence・history intent は、旧 master の最終 sequence L（V1 の後の
drain barrier の後でしか決まらない）に依存する。本書はこの依存を、
「L に依存しない部分を事前に済ませ、L に依存する部分を fence の後の 1 回の seal に畳む」ことで切る。

---

## 2. 設計の原則

reviewer の指針（§6 S4）: **事前に全準備 → fence → tail drain → 単一の epoch/ownership commit → 配布確認。**
事前に計算した値は、直前に再読して完全一致しなければ、既存の経路へ中止する。

1. **事前に済ませるもの（旧 master がまだ書き込みを受けている間）**: successor・replica の選定、
   binding（pod UID・boot id・incarnation・copy id）の記録、新 epoch E' の mint、master_id' の候補、
   history の open 記録の永続化、operator の status/intent の「pending」書き込み、V1/V2 の version の予約、
   node RPC の接続の確立、pod 一覧・lease の読み取り。
2. **L に依存するものは、fence の後に 1 回だけ**: L の読み取り、tail drain の完了、S（successor 自身の WAL
   の最新 sequence）の確定、caught_up の判定、replica の cursor == L の確認。
3. **窓内の永続化は flared の中だけ**（pending 記録の seal と commit）。**窓内に k8s API の書き込みを置かない**
   （案 B）。置く場合は 1 回の CAS（案 A）。
4. **再検証**: fence の後に 1 回の並列読み取りで、事前に記録した値と完全一致を確かめる:
   old master の binding・epoch・master_id・incarnation・boot、successor と各 replica の binding・epoch・master_id、
   lease の世代、`proxy_write_dropped`・`proxy_write_failed` の各カウンタ（事前記録と同じ、または
   増えていても fence の report が示す L までに閉じている）。**1 つでも違えば seal を送らず、既存の
   rollback（V1' を旧 master へ）に落とす。**
5. **flared が最後の関門**: operator が誤っても、flared は seal の引数（hid・E・旧 master の
   master_id/incarnation・L・deadline）と自分の状態が一致しないものを拒否する。operator の再検証は
   早く中止するためのもので、安全性の最終根拠は flared の原子的な検査にする（既存の
   `history_commit` と同じ方針）。

---

## 3. flared 側: 「今 prepare し、fence で完了する」プロトコル

### 3.1 pending 記録の状態

今の pending 記録（`kReplPendingHistoryKey`、1 つだけ）は、S・L の証拠・`caught_up_at_prepare` を
prepare 時に持つ。これを 3 段に分ける。

| 状態 | 持つもの | 作る時刻 |
|---|---|---|
| **open** | hid、role、partition、successor、from_epoch E、to_epoch E'（mint 済み）、旧 master の master_id と incarnation、自分の incarnation、deadline、（任意）arm 済み version | fence の前（旧 master が書き込み中） |
| **sealed** | open の全部 + L、S（successor の WAL の最新 sequence）、master_id'（`cursor > seq` の分岐の結果）、caught_up | fence の後（tail drain 後） |
| **committed** | 既存の commit の結果（epoch・master_id・cursor・continuation 記録、pending 記録の削除） | V2 の適用時 |

`committed` に至る条件は変えない（arm された version と適用中の map の version の一致、map の master が
successor、deadline 内、incarnation 一致、`history_commit` の排他ロック内の再読み）。
**open 記録は commit できない。** sealed になって初めて arm と commit の対象になる（`history_commit` に
`state == sealed` の条件を足す）。これで、seal されていない replica/successor が V2 で commit する経路は無い。

### 3.2 新しい操作

すべて `history` の admin 行（`op_history.cc`）として足す。冪等（同じ hid・同じ引数は同じ結果）。

| 操作 | 送り先 | 時刻 | 内容 |
|---|---|---|---|
| `open <hid> <part> <successor> <E> <E'?> <deadline> <left_master_id> <left_incarnation> <V2>` | successor（`promote_open`、E' を mint して返す）と各 replica（E' を引数で渡す） | fence の前 | open 記録を永続化。検査は今の prepare と同じ（epoch == E、incarnation、他の pending が無い、generations が壊れていない）。S・L は持たない。replica の follower は今と同じく pending があれば開始しない（`cluster.cc:2852`、`history_replica_pending`）。**【改訂 R2】open は動いている follower を止めない（旧 master を source とする再接続は許す）。止めるのは seal だけ** |
| `fence_report <hid> <part> <V1> <wait_ms>` | 旧 master | fence の直後 | **原子的に**: V1 が適用済みで、この partition の master でなくなっており、書き込み区間に入っている要求が無いことを確認 → proxy 転送の `in_flight`・`held`・再送中が全宛先で 0 になるまで、最大 `wait_ms` サーバ側で待つ → L（最新 sequence）、epoch、master_id、incarnation、boot、宛先ごとの `proxy_write_dropped`/`failed`、`drained` を返す。待ちはサーバ側の条件変数で、operator の 100 ms ポーリングを置き換える。V1 が未適用なら `not_fenced` を返す（operator は再試行） |
| `seal <hid> <L> <left_master_id> <left_incarnation> <wait_ms> [<S> <master_id'>]` | successor（S なし）と各 replica（S あり） | tail drain | **【改訂 2: P1-2】cursor == L の待ちはロックの外**（follower は進み続ける）。届いたらロックを取り、ロックの中で cursor == L を再確認し、再確認に失敗したらロックを離して deadline まで再試行（手順は改訂 2 の P1-2）。操作は `g` を運び、ロック内で `op.g == stored_gen` を検査する（P1-1）。再確認が通ったら、epoch と master_id が旧 master のものと同じこと、follow が `following`/`idle` で needs_rebuild でないこと、incarnation が open と同じこと、deadline 内を**同じ排他ロックの中で**確かめ、successor は S = `GetLatestSequenceNumber()` と master_id'（`cursor > seq` の分岐を含む）を決め、replica は引数の S・master_id' を記録して、open → sealed を **1 回の WriteBatch（sync）** で永続化する。deadline までに届かなければ `refused:tail_behind`（open のまま。**【改訂 R3】継続なしの昇格にせず rollback する**） |
| `arm <hid> <V2>` | 既存。`seal` の引数に V2 を足して 1 往復にまとめる（V2 は予約済み、§4.3） | | 既存の arm（置換可能）と同じ意味 |
| `discard <hid>` | 既存 | | open・sealed のどちらも捨てる |

**S の流れ。** replica は新 master の WAL を S から継ぐので、replica の seal は successor の seal の
**後**にしか S を持てない。窓内の flared 往復は 2 段（successor の seal → replica の seal、後者は並列）。
replica の tail 待ちは、operator が `fence_report` の応答直後に replica へ別行 `await <hid> <L> <wait_ms>`
（読み取りだけ、状態を変えない）を送って successor の seal と並行させると、replica の seal を即答にできる。
最初の実装では省き、計測してから足す（§8）。

**`fence_report` が窓の中で L を返す理由。** 今は L を stats の `latestSeq` で、barrier の前後 2 回読み、
一致を確かめている（`HistoryContinuation.excluded` の `lb != la`）。V1 の適用後は旧 master が書き込みを
適用しないので L は動かない。`fence_report` は「V1 適用済みを確かめた上で、drain 後に 1 回だけ L を返す」ので、
前後 2 回の読み取りは `seal` が各 pod の中で行う検査（cursor == L、epoch、master_id）に置き換わる。
さらに、窓の最後（V2 の送信と並列）に旧 master の L を 1 回読み直し、L が同じことを確かめる
（違えば、すでに commit 済みでも、旧 master には V1 の後の書き込みが無かったことを証拠として残すだけで、
中止の判断には使わない。commit 後は戻れないため。検出は E2E の不変条件として扱う）。

### 3.3 stale な prepare の捨て方

open/sealed 記録が古くなる経路と、その扱い:

| 経路 | 扱い |
|---|---|
| operator が fence に進まず中止する（事前再検証の不一致、lease を失う、successor の失敗） | operator が `discard <hid>` を全員へ送る。送れなくても deadline で自動的に捨てる（今の起動時と定期の期限切れ破棄をそのまま使う） |
| operator が死ぬ（fence の前） | open 記録は deadline（`demotedMs + handoverMs` 相当だが、**fence の前は短い別の deadline** `openTtlMs`、既定 30 s）で捨てる。新しい leader は CR の pending を読んで discard を送る（§5） |
| 事前の間に旧 master が別の履歴へ進む（epoch が変わる、master が替わる） | seal が `epoch`/`master_id`/`incarnation` の不一致で拒否する。open は `history_replica_prepare` と同様、from_epoch が現在の epoch と一致する間だけ有効。epoch が動いたら（昇格・rebuild 等）open は seal できず、deadline で捨てる |
| replica が再起動する | open/sealed は永続化されている。ただし再起動で incarnation は同じでも boot が変わり、follower が止まった状態から始まる。**open で再起動した replica は、operator が再検証（boot id が事前記録と違う）で除外する。** sealed で再起動した場合は今の「prepare の後に replica が再起動」と同じ（pending は保留、V2 が来て arm が合えば commit、V1'・期限切れなら捨てる） |
| successor が再起動する | open でも sealed でも既存の中止（旧 master へ戻る）。open は永続化されているので再起動後も残るが、operator が再検証で除外し、discard を送る |
| 同じ partition で次の handover | 他の hid の pending があれば `refused:another_pending`。open の TTL が切れるまで次の handover は始まらない（短い TTL にする理由） |

**open 記録が旧 master の履歴に「紐づく」意味**: open は E（from_epoch）・旧 master の master_id と
incarnation を持つ。seal はそれらが、今の自分の epoch と、旧 master の `fence_report` が返した値に
一致することを要求する。履歴が動いていれば拒否される。

### 3.4 各当事者のクラッシュ・再起動の挙動

| 当事者 | 状態 | 挙動 |
|---|---|---|
| 旧 master | fence の前 | 何も変わらない。open 記録は旧 master には置かない（旧 master は pending を持たない） |
| 旧 master | fence の後に落ちる | V1 は適用済み（または未適用）。L は WAL の永続化された最後。再起動した旧 master は V1 の map（永続化済み）を読み、master にならない。replica/successor は cursor が L に届けば seal できるが、届かない末尾があれば `tail_behind`。**旧 master が落ちて L が確定できない場合、operator は `fence_report` を得られないので seal を送らず、今の「旧 master が落ちた」経路（failover 側の判断）に任せる。** 旧 master の WAL の末尾（ACK 済み、replica 未達）を失わないため、seal を送らないこと自体が必須（§6 の不変条件 I2） |
| successor | open | 再起動すると follower が再開し、open は残る。operator が binding 不一致で中止 |
| successor | sealed | 今の「prepare の後に successor が落ちた」と同じ: 既存の中止、V1' |
| successor | committed | 今と同じ（commit 済みで再起動、epoch E'、WAL_PIN は永続化済み） |
| replica | open / sealed / committed | 上の表のとおり。committed の replica が再起動して S から follower を再開する経路は今と同じ |
| flared が seal の永続化中に落ちる | WriteBatch は原子的。open のまま、または sealed のどちらか。operator は応答を得られず、再検証で状態を読み直す |

---

## 4. operator 側: 窓を畳む

### 4.1 窓の前（`fencePlanned` に至るまで）

現在の `requested → demoting` の前に、次を**この順で**済ませる。すべて窓の外で、時間は問わない
（数百 ms〜数秒でよい）。

1. successor・replica の選定と、binding（pod UID、boot id、incarnation、copy id）の読み取り、
   pod 一覧、lease の確認。R3・promotion gate の**暫定評価**（旧 master が現役の間の評価。
   最終の gate は fence の後に再評価する。暫定評価は「始めてよいか」の判断にだけ使う）。
2. `open` を successor と replica へ送る（E' はここで mint）。応答を揃える。応答の無い replica は継続から外す。
3. V1・V2 の version を**予約**する（§4.3）。
4. status を `fencePlanned`（新しい phase）で書く: hid、V1、V2（予約）、successor の binding、
   open した replica の一覧、E、E'、旧 master の binding、deadline、`openTtl`。
5. history intent を `pending`（§4.4）で書く。
6. node RPC の接続を、旧 master・successor・replica・全 pod へ張り、保持する。

### 4.2 窓の中

```
t0   fence:  V1 を旧 master へ（最初）、全 pod へ（並列）
t1   fence_report を旧 master へ（V1 の適用確認 + drain + L をサーバ側で待つ）
t2   事前の値の再検証（1 回の並列 stats 読み取り、全 pod、binding・epoch・counters）
t3   seal を successor へ（S なし、cursor == L を待つ）
t4   seal を各 replica へ（S あり、並列）+ 旧 master の L の読み直し（並列）
t5   V2 を successor へ（node-sync の targeted）
t6   V2 を全 pod へ（並列）。successor の応答（V2 適用済み、epoch E'）を確認
```

- t1〜t2 は並列にできる箇所がある（再検証の stats は、fence_report と同時に送れる。ただし L を
  使う比較は fence_report の後）。
- t3 の successor の gate（`handoverCommitAllows` 等）は、t2 の 1 回の読み取りの結果に対する純粋な判断
  （`promotion evidence`、`drainProven`）にする。**pod UID の API 読み取りは窓内から外す**:
  UID は pod 一覧（事前に取得、窓内の再読みは不要）と、flared 自身が返す boot id・incarnation・copy id の
  組で束縛する。pod の差し替え（同名・同 IP の別 pod）は boot id が変わるので検出される。UID の直接確認は
  窓の後の監査として行う（不一致なら、その pod を失ったものとして既存の経路に落とす）。
  **flared が pod UID を stats に出せば（downward API の環境変数 POD_UID）、窓内でも UID を比べられる**
  （§9 Q4）。
- 順序は **V2 を successor へ先に**（task の要件）。successor が先に master になっても replica は
  sealed の pending を持っていて follower を開始しない（`cluster.cc:2852`）。replica は V2 を受けて
  commit し、S から follower を開始する。replica が V2 を受けるまでの間、successor の WAL は
  `WAL_PIN`（commit 時に successor が S 以降を保持する）で保護されている。**今は replica が先に
  commit し successor が後だが、その順序に依存する安全性が無いことを、flared の commit 経路で確認する**
  （`history_commit` の successor 側は WAL_PIN を先に取ってから epoch を切り替える。replica 側の
  commit は successor の commit 済みかどうかを見ない）。順序の変更は E2E の遅延 seam
  （`FLARE_TEST_HISTORY_COMMIT_DELAY_FILE`）で両方向を試す（§6）。
- 窓の後（クライアントの待ちが解けた後）: replica への V2 の確認、`WAL_PIN` の release の判断、
  status と history intent の確定、node-map ConfigMap の永続化（案 B）、pod UID の監査。

### 4.3 version の予約（案 B の前提。【改訂 R1】予約だけでなく payload ごとの durable intent に置換）

SAF-09 は「新しい leader の世代が、永続化されたどの version よりも大きい」「map は、その version が
永続化されてから送る」。窓内に ConfigMap の書き込みを置かないために、窓の前の `fencePlanned` の
書き込み（または V1 の永続化の書き込み）で、**version の上限 `reservedVersion = V2`（と、その次の 1〜2）を
永続化**する。新しい leader の次の version は `reservedVersion` を超える（既存の「永続化された
どの version よりも大きい」規則に「予約済みも含める」と足すだけ）。窓内に送る map の version は
予約の範囲に限る。

- V2 の**内容**（successor が master の map）は、窓の後に ConfigMap へ永続化する。窓の前の `fencePlanned`
  status に、V2 の内容（successor の key だけで再構成できる）を入れておくので、leader が窓内で
  死んでも新しい leader が V2 の内容を決められる。
- これで SAF-09 の「version の一意・単調」は守られる。「内容を永続化してから送る」は緩む。
  **この緩みを認めるかが reviewer への最大の質問（§9 Q1）。**
- 緩みを認めない場合（案 A）: 窓内に ConfigMap の CAS を 1 回置く（t4 と並列に、t5 の前に完了を待つ）。
  窓は API RTT 分（本番相当 0.2〜0.5 s）長くなる。

### 4.4 history intent と authoritative history

今は commit の中で、authoritative-history の記録を resourceVersion つきで読み、書く
（`handover-window.md` §5）。案 B では:

- 窓の前: `pending` の intent（hid、V2、successor の binding、E、E'、`requires: successor sealed at L`）を
  CAS で書く（resourceVersion を記録）。
- 窓の後: intent を `confirmed`（E' と master_id' を含む）へ CAS。**intent の「確定」の読み取りと書き込みは
  窓の外**。確定前の読み手（failover の判断、node guard、`frozenKeys`、昇格の gate）は、
  `pending` を「**まだ旧履歴が authoritative。ただし successor が E' を名乗っているならそちらが真**」と
  扱う（§5.2）。
- generation check（resourceVersion の不一致で commit を中止する、前の job の項目 5）は、窓の前の書き込みと
  事前の再読みに移る。**窓内で履歴の記録が他者に書き換えられても検出できない**ので、その代わりに
  `fencePlanned` の後は、operator 自身以外が履歴の記録を書かないこと（lease の保持）を不変条件にする。
  lease を失えば窓内の送信を止める（§4.5、lease の世代の再検証）。

### 4.5 lease

窓内の lease は、窓の前の確認と、t2 の再検証（lease の世代 == 事前の値、残り時間が窓の想定の 2 倍以上）で
見る。窓内に renew はしない（`HandoverWindow.leaseStands` の延長）。残り時間が足りなければ fence に進まない。
lease を失った operator は seal と V2 の送信をしない（送信の直前に、ローカルのモノトニック時計で
lease の有効期限を確かめる。API 読み取りはしない）。

---

## 5. CR status 書き込み: 窓内で要るもの・前・後

`status.handovers` は、再起動した/新しい leader が読む台帳。規則は「処置を求める phase は、その処置の前に
台帳にある」（record-then-act）。案 B は、**処置の意図を窓の前にまとめて書き、窓内の処置の結果は
ノードが持つ証拠から導けるようにする**ことで、窓内の書き込みを無くす。

### 5.1 書き込みの配置

| 書き込み | 今 | 案 B | 理由 |
|---|---|---|---|
| `demoting`（V1 を送る意図） | 窓の前 | **`fencePlanned`（V1・V2・予約・binding・replica・E'・deadline）へ統合、窓の前** | V1 が配線に載るかもしれないので、再起動した leader は巻き戻すか進めるか決める必要がある |
| `preparing` | 窓内 | **不要** | pending 記録（open）は窓の前に作られ、`fencePlanned` に載る。窓内の seal は flared が原子的に決める。再起動した leader は flared の記録（open/sealed）を読んで状態を知る |
| `committingReplicas` + prepared 一覧 | 窓内 | **不要**（`fencePlanned` の replica 一覧は「seal を試みる集合」。実際に sealed になったものは flared の記録が持つ） | V2 を送る前に「どの replica が commit しうるか」を再起動した leader が知る必要がある。→ flared の sealed 記録と arm 済み version が持つ（読めば分かる） |
| `V2 recorded` | 窓内 | **不要**（V2 は予約済みで `fencePlanned` にある） | |
| `promoting` | 窓内（安全には不要、前の job で温存） | **不要** | |
| `committed`（successor が E' を名乗り、V2 を適用した） | なし（今は promoting の後に history/ConfigMap） | **窓の後**に書く（intent の確定、ConfigMap の永続化、status を `committed`） | クライアントの待ちが解けた後 |
| 中止時の `rollingBack`/`aborted` | 窓内/後 | 変わらない（中止は窓を延ばしてよい。ただし「中止して旧 master へ戻す」までの時間は §6 の障害注入で上限を見る） | |

### 5.2 各中間状態の再起動・leader 交代の論証

新しい leader は `fencePlanned`（と `pending` の intent）を読み、**ノードの実状態を 1 回並列に読んで**
次のどれかに分類する（flared の記録は永続化されているので、operator が死んでいても読める）。

| ノードの実状態（旧 master / successor / replica / map の version） | 分類 | 処置 |
|---|---|---|
| 旧 master が V1 未適用（map が V0）、pending は open だけ | **fence 前** | `discard` を全員へ。status を `aborted`（旧状態のまま）。何も失わない |
| 旧 master が V1 適用済み、successor は open（S 無し）、V2 を誰も適用していない | **fence 後・seal 前** | 既存の rollback: V1' を旧 master へ（版は予約済みの次）。open を discard。**ここが旧 master を最も長く止めたままにしうる状態**なので、leader の起動直後の最初の判断にする（`demoting` の巻き戻しと同じ優先度） |
| 旧 master V1 適用済み、successor sealed、V2 未適用 | **seal 後・V2 前** | 今の `committingReplicas`（V2 未適用）と同じ: 旧 master へ戻せる（誰も commit していない）。ただし戻すか進めるかは、deadline が残っていれば**進める**（`fencePlanned` に V2 の内容がある）。進める場合は V2 を（再）送信。戻す場合は V1' と discard |
| successor が V2 適用済み（epoch E'、committed） | **commit 後** | **戻らない**（今の規則: どれかが commit したら進む）。残りの pod へ V2 を配布し、replica の commit を確認、ConfigMap・intent・status を確定する。replica が V2 を取りこぼしていたら、V2 を再送する（arm は sealed の記録に残っている）。deadline を過ぎて replica の pending が捨てられたら、その replica は従来どおり full rebuild（継続しないだけ。安全性は変わらない） |
| successor が committed、旧 master がまだ V1 適用で止まったまま、ConfigMap は V1 のまま | 上と同じ | ConfigMap の V2 は新しい leader が `fencePlanned` の内容から書く。version は予約の範囲内 |
| 旧 master が落ちている（fence 後） | **旧 master 喪失** | seal 済みなら進める（successor は L まで持っているので ACK の損失は無い）。seal 前なら今の failover の判断へ（L が確定できなければ継続しない、§3.4） |
| intent が `pending` のまま、successor が E' を名乗る | commit 後 | intent を `confirmed` に確定する CAS をする。読み手（node guard 等）は pending を「successor が E' を名乗れば successor が真」と読む |
| intent が `pending` のまま、successor は E のまま | commit 前 | intent を `pending` のまま保つ（進める場合）か、破棄する（戻す場合） |

**どの中間状態でも成り立つ不変条件**: (a) 旧 master は fence の後に書き込みを受けない（V1 は永続化済み。
再起動しても master にならない）。(b) successor が commit するのは V2 の適用時だけで、
V2 は `fencePlanned` に 1 つだけ予約されている。(c) ノードの記録（sealed の L、arm 済み version、committed の epoch）が
真で、operator の status はその写し。この 3 つで、operator がどの時点で落ちても、新しい leader は
ノードを読めば前へ進むか戻るかを一意に決められる。

---

## 6. 安全性と E2E に足す障害注入

### 6.1 不変条件

- **I1 二重 master にならない**: V2 の適用で master になるのは successor だけ。旧 master は V1 の適用の後、
  V1' が来るまで master にならない。fence の後の旧 master は、V1 の永続化（map の ConfigMap と flared の
  永続化された map）により再起動後も master にならない。V1' と V2 が同時に存在しないことは、予約済みの
  version が 1 本の列だから（V1' は V2 を送る前にだけ作る。V2 を 1 台でも適用したら V1' は作らない）。
- **I2 ACK の損失が 0**: ACK 済みの書き込みは、L までに旧 master の WAL にある。successor は
  cursor == L でなければ seal できない。seal の無い successor は V2 の commit ができない（open は commit 不可）。
  `proxy_write_dropped`・`failed` が増えていれば、fence_report の `drained` が偽になるか、再検証で中止する
  （drop した書き込みは replica に無い）。
- **I3 順序**: L より後に旧 epoch の転送が replica へ届いても、commit の後は epoch が E' なので拒否される
  （既存の P2）。seal の前に届く転送は L までに含まれる（fence_report が `in_flight == 0` を見た後は
  新しい転送は生まれない）。
- **I4 既存の arm-skip と successor-hold**: 変更しない。arm は seal の中に入るが「置換可能、commit は arm された
  version にだけ」の意味は同じ。successor-hold（successor が Active/Master になるまで map を持つ側の保持）の規則は
  V2 の送信順序の変更（successor が先）で、保持の条件に影響しないことを単体で確認する。
- **I5 何でも中止できる**: sealed になるまでは、どの失敗も既存の rollback（V1'）に落ちる。
  sealed になって V2 が誰にも適用されていない間も、戻せる。誰かが commit したら戻さない。

### 6.2 E2E に足す障害注入

既存の node-ops-switch・history-continuation の handover suites に、次を足す。
それぞれ「0 エラー、ACK 済みの欠落 0、窓の上限（`W/2` ではなく新しい上限）」を検査する。

1. operator を**各ステップで落とす**: `fencePlanned` の書き込みの後、open の後、V1 送信の後、
   `fence_report` の後、seal（successor）の後、seal（replica）の後、V2 送信の途中（successor だけ適用）、
   V2 配布の途中、確定の書き込みの前。再起動した leader が §5.2 のとおりに進める/戻す。
2. **successor の落下**: open の後、seal の後、V2 の適用の直前、commit の永続化の途中（原子性）。
3. **旧 master の落下（fence の後）**: seal の前（継続しない、failover へ）、seal の後（進める）。
   ACK 済みの欠落が無いこと（`tail_behind` で seal が拒否され、進まないケースを含む）。
4. **V2 が一部の pod に届かない**（node-sync の送信を落とす seam）: successor には届き replica/他 pod に届かない。
   再送で収束すること、届かない replica の pending が deadline で捨てられ、その replica だけ full rebuild に
   なること、その間のクライアントの待ちの上限。
5. **lease の喪失**: fence の後、seal の後、V2 送信の前。lease の失効後に operator が V2 を送らない。
   新しい leader が引き継ぐ。
6. **tail が遅れる**: replica への転送を遅らせる seam（既存の dropped/delayed）で seal が `tail_behind` になり、
   既存の経路（rollback、または継続なしの昇格）に落ちること。窓の上限が `waitMs` で切れること。
7. **事前値の不一致**: fence の後（再検証の前）に、successor を再起動、epoch を進める、
   `proxy_write_dropped` を増やす、binding を変える。seal が送られず rollback すること。
8. **stale open**: open の後に operator を止めて `openTtl` を超える。次の handover が始められること。
9. **replica が先 / successor が先の commit の順序**: 遅延 seam を successor と replica の両方に入れる。
10. **履歴の記録が書き換えられる**（窓の前の intent の後、他者が書く）: 窓の前の再読みで中止すること（案 B で窓内の generation check を
    失うので、窓の前の検査の強さを試験で縛る）。
11. **高速書き込み下の窓の計測**: 要求ごとの応答時間 p100、100 ms 超の件数、p95/p99。2 s 超で失敗（S1 の合意どおり）。
    LB 経路を主、partition Service 経路と他 pod 経由を副。

---

## 7. 窓の見積り（ステップごと、kind と本番相当）

前提: 本番相当 = k8s API RTT 0.2〜0.5 s、node RPC（pod IP の admin ポート、接続済み）1〜3 ms、
ネットワーク SSD の同期書き込み（flared の WriteBatch sync）2〜8 ms。kind = API RTT 0.02〜0.08 s（要計測）、
node RPC <1 ms、fsync ≈ 1 ms。下の表は**推定**で、kind の実測（前の job の測定）で置き換える。

### 7.1 案 B（窓内に API 書き込みなし）

| ステップ | kind | 本番相当 | 備考 |
|---|---|---|---|
| t0 V1 を旧 master へ | 1 ms | 1〜3 ms | 接続済み。ConfigMap の永続化は窓の前 |
| t1 `fence_report`（V1 適用確認 + drain + L） | 2〜20 ms | 3〜30 ms | 大半は転送の in-flight が 0 になる待ち（書き込み負荷による）。要計測 |
| t2 事前値の再検証（並列 stats） | 2〜5 ms | 3〜8 ms | |
| t3 seal（successor、tail 待ち + 永続化） | 2〜10 ms | 5〜20 ms | cursor が L に届く待ち（レプリケーションの遅れ）+ fsync |
| t4 seal（replica、並列）+ 旧 master の L 読み直し | 2〜5 ms | 5〜12 ms | fsync |
| t5 V2 を successor へ（targeted） | 2 ms | 3〜5 ms | 適用と待ちの解除。successor は map の適用だけで commit（WriteBatch sync）を含む |
| t6 V2 を全 pod へ（並列） | 1〜3 ms | 2〜6 ms | その後に各 pod の待ちが解け、master への転送が始まる |
| **合計** | **≈ 10〜45 ms** | **≈ 25〜85 ms** | **最小限の達成値の見込み。100 ms 級に収まる** |

高書き込み負荷では t1・t3 の「転送の遅れ」が支配的で、**遅れが 50 ms を超えると窓も比例して延びる**
（窓 ≈ 遅れ + 固定費 30〜50 ms）。非同期レプリケーションの遅れは窓の理論的下限を決める
（旧 master が書き込みを止めた後の、replica への転送の完了時間）。この遅れを縮める手は、
窓の前に「旧 master の書き込みを短い間だけ絞る」ことだが、それは窓の定義を変える（絞っている間も
クライアントは待つ）ので対象外にする。

### 7.2 案 A（窓内に ConfigMap の CAS 1 回）

kind: 上の合計 + 20〜80 ms ≈ **30〜125 ms**。本番相当: 上の合計 + 200〜500 ms ≈ **0.3〜0.6 s**。
100 ms 級には届かず、2 s 以内（クライアントの上限）には余裕で入る。

### 7.3 前の job の後の現状（推定）

窓内に API 書き込み 5〜6 回 + exec 数回 + 100 ms 周期のポーリング: kind で 4〜5 s、
本番相当では API RTT が大きいので 6〜10 s 級になりうる（要計測）。

### 7.4 下限の論証

窓の下限 = 「旧 master が書き込みを止めてから、新 master が書き込みを受けるまでに、
(a) 旧 master の最後の書き込みが successor に着く時間（転送の遅れ）、
(b) successor の epoch 切り替えの永続化（fsync 1 回、seal 時の fsync 1 回を含め 2 回）、
(c) successor への map の到着と各 pod の待ちの解除（RTT 1〜2 回）」。
(a) は書き込み負荷による。(b)(c) は固定で、本番相当で 15〜40 ms。**したがって最小値は
本番相当で 30 ms 前後、負荷が高いと (a) が足される。** 「0 ms」は、旧 master が窓の間も書き込みを受けて
successor へ同期転送する案（S4 の論点 D、L1/L3 の前提を崩す）でしか届かない。対象外とする。

---

## 8. 段階的な実装計画（最小の段で最大の削減）

| 段 | 内容 | flared の変更 | 窓の見込み（kind / 本番相当） | テスト |
|---|---|---|---|---|
| **S4-1** | 窓内の逐次 API 書き込みの統合: `preparing`・`committingReplicas`・`V2 recorded`・`promoting` を**1 つ**（`fencePlanned` の窓の前の書き込み + 窓内に最大 1 回の status）へ畳む。pod UID の読み取りを窓外に。exec をすべて直接読み取りに（変更系の `arm`・`discard` も直接）。fence_report 相当を、既存の stats の 1 回の並列読み取りで代用。V1 と全 pod の配布を並列化。**flared 変更なし**で、窓内の API 書き込みを 5〜6 回 → 1〜2 回に | なし | 1〜1.5 s / 2〜3 s | 単体（`HandoverWindow` の新しい純粋な決定、phase の移行表）、既存の handover suites、障害注入 1（operator の落下）の `fencePlanned` 周辺。E2E の窓の上限を計測値 + 余裕へ |
| **S4-2** | flared の `open`/`seal`/`fence_report`、状態 open→sealed→committed。operator は窓内で `fence_report` → `seal`（successor）→ `seal`（replica、並列）→ V2。窓内に残る API 書き込みは**1 回（案 A の ConfigMap CAS）** | 要 | kind 100〜150 ms / 0.3〜0.6 s | flared 単体（cutter: open→seal→commit の状態遷移、冪等、`tail_behind`、deadline、incarnation 不一致、再起動で open/sealed が残る、seal と discard の排他）、operator 単体（再検証の不一致で中止、分類表 §5.2）、E2E の障害注入 1〜9 |
| **S4-3** | 窓内の API 書き込みを 0 に: version の予約、ConfigMap の永続化と intent の確定を窓の後へ、`pending` intent と読み手の規則（node guard・`frozenKeys`・failover）の更新。V2 を successor へ先に送る順序 | 小 | kind 10〜45 ms / 25〜85 ms | **reviewer の判断（Q1）後に着手**。SAF-09 の単体（予約を含む leader の世代）、障害注入 1・4・5・10、読み手の規則の単体、node-ops-switch の全 suite、窓の p100 の計測 |
| **S4-4** | 微調整: replica の `await`（tail 待ちを successor の seal と並行）、接続の保持、V2 配布の順序、再検証の stats の最小化。計測に基づく | 小 | 〜10 ms 短縮 | 窓の内訳の計測を E2E の出力へ |

**最小の段で最大の削減**: S4-1（flared 変更なし）が最も安く、現状 4〜5 s → 1〜1.5 s（kind）が見込める。
次の大きな削減は S4-2 の seal で、API 書き込みの削減と同時に「L に依存するもの」を flared の
原子的な検査へ移すので、その後の再起動の論証が軽くなる。100 ms 級には S4-3 まで要る。

---

## 9. 未解決の論点（reviewer への質問）

1. **【改訂 R1 で置換】（最重要）SAF-09 の緩み。** 「map は version が永続化された後にだけ送る」を、
   「version の**予約**（上限）が永続化されていれば、内容（successor が master の map）は窓の後に永続化してよい」
   と読み替えてよいか。否なら案 A（窓内に CAS 1 回）で、100 ms 級は kind のみ、本番相当は 0.3〜0.6 s が最良の上限。
2. **history intent の `pending`。** 確定前の intent を読み手が「successor が E' を名乗ればそちらが真」と読む規則は、
   failover・昇格 gate・node guard の安全性の議論（`design-authoritative-history.md` の「遷移はこれだけ」）を
   変える。変更した遷移表を別途レビューに出す。`pending` の期間（窓の前〜後）に、別の経路が履歴を動かさないことを
   lease の保持で縛るが十分か。
3. **【改訂 R4 で保証範囲を明示】successor を先に V2 とする順序。** replica が V2 を受けるまで successor が書き込みを受け、WAL_PIN で
   保護される。replica の取りこぼしは deadline で full rebuild に落ちる（継続しないだけ）。この順序の変更を許すか
   （今は replica が先に commit）。
4. **【改訂 R5 で持たせる設計に変更】pod UID を flared に持たせるか。** downward API の POD_UID を stats に出せば、窓内の binding を
   API 無しで UID まで比べられる。持たせない場合、窓内の同一性は boot id・incarnation・copy id で見て、UID は
   窓の後の監査にする（同名・同 IP の別 pod は boot id が違うので検出されるという論証でよいか）。
5. **【改訂 R6 で確認済み: 待ちでありエラーにならない】V1 を全 pod へ配る必要。** 旧 master が V1 を適用すれば書き込みは止まるが、他の pod は V1 を受けるまで
   旧 master へ転送する。転送された旧 master は master でないので拒否する（クライアントはエラーでなく、
   待ちになるか？）。V1 を並列に配って待たない設計だが、「旧 master への転送の拒否が、クライアントへのエラーに
   ならない」ことを flared のコードで確かめるべき（本書では未確認）。
6. **窓の定義（クライアントの待ちの上限は V2 が各 pod に届く時刻）。** 本書の窓は successor への V2 の適用までで、
   他の pod の待ちはそれ + 並列配布の遅れ（数 ms）。S1 の計測は LB 経路の p100 を主判定にするので、
   窓ではなくクライアントの応答時間で合格を判定する。
7. **高書き込み下の転送の遅れ。** 窓の下限を決める (a) の実測値（kind と本番相当）がまだ無い。
   前の job の kind 計測の後に、書き込み負荷を変えて（毎秒の書き込み数）`fence_report` の drain の待ちを測る。
   これが 50 ms を超える負荷では 100 ms 級の約束は負荷に依存する、と明記する必要があるか。
8. **【改訂 R3 で置換: 継続なしの昇格は不可、旧 master が生きていれば rollback】flared の `seal` の待ち（`wait_ms`）の上限。** 既定 200 ms などで、超えたら継続なしの昇格に落ちるのか、
   handover 全体を中止するのか（今の `tailWaitMs` の扱いに合わせる案と、窓を最小にするため中止する案）。
   （旧案の「継続なしで進める」は取り下げ。）

---

## 付録: 現状のコードで確認した事実

- pending 記録は 1 つ（`kReplPendingHistoryKey`）。`history_promote_prepare` は S = `GetLatestSequenceNumber()`、
  `cursor > seq` の master_id 分岐、`caught_up_at_prepare`（cursor == L かつ master_id 一致）を prepare 時に決める
  （`storage_rocksdb.cc:3451〜`）。これらがすべて L（fence の後）に依存するのが、前の job が事前に移せなかった理由。
- `history_commit` は排他ロックの中で pending を読み直し、deadline・incarnation を確かめ、1 回の WriteBatch（sync）で
  epoch・master_id・（replica は）cursor=S・rebuilt_from を切り替える。successor は commit の前に WAL_PIN を取る。
- replica の follower は pending があれば開始されない（`cluster.cc:2852`）。
- 要求の master 待ちは map の世代の条件変数で待つ（`cluster.cc` の `wait_map_change`）。ポーリングは無く、
  V2 の適用が窓の終わりを決める。
- `HistoryContinuation.excluded` の継続の条件は、cursor == L、同じ epoch・master_id、in_flight == 0、
  同じ binding、L の前後一致。本書の `seal` は、このうち flared が自分で検査できるもの（cursor == L、epoch、
  master_id、incarnation）を原子的に検査し、operator は binding・counters・lease を再検証する。
