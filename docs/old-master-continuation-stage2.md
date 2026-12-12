# 旧 master の継続（P6）段 2: operator 側の実装の記録

Issue `flare-old-master-discard`（P6）。設計: `docs/design-old-master-continuation.md` 改訂 12（reviewer 承認済み）§13.1「段 2・段 3」の operator の部分。
基準: `230c878d`（段 1、flared）。**定数表が未承認（`Limits.shipped.reviewed = false`、`valid` は偽）の間、operator は窓に継続の印を付けない。** 印の付く経路は全て `markDecision` の先にあり、本番では `limitsNotApproved` で止まる。試験は自前の定数表を渡して印を強制する。

## 入れたもの（項目 → 場所 → 試験）

| 項目 | 場所 | 試験（Lean `flare_unit`、`UnitTestsLeftCopy`） |
|---|---|---|
| 正準符号化と digest（d01 / d2 / dg / copy_state）。SHA-256 は既存の `Crypto.Sha256`。**flared と同じ golden ファイルを読んで一致**（55 行） | `StateMachine/LeftDigest.lean`、`FlareOperatorTests/left_digest_golden.txt`（`test/lib/left_digest_golden.txt` の複製。Lean のビルドは `flare_operator/` だけを見るため。`scripts/check_left_golden_copy.sh` と `gen_left_digest_golden.py <2 つのパス>` で同一に保つ） | golden 全行、型付きの base の一致、項目 1 つの変更、ドメイン分離、d2→dg の連鎖 |
| 台帳の記録 `leftCopy`（`Entry.leftCopy`、JSON、strict な読み戻し。印の無い entry は今まで通りの JSON） | `StateMachine/LeftCopy.lean`、`Handover.lean` | 往復、キーが出ない、壊れた leftCopy は entry ごと失敗 |
| レビュー済み定数表（全値 placeholder、`reviewed = false`）。部分的・範囲外・未承認は「表なし」 | `LeftCopy.lean`（`Limits`、`continuationApproved`） | 出荷表は無効、9 通りの不正な表 |
| **印の判定** `markDecision`: 定数表・窓・両側の flared（`left_guard`）・旧 master の copy_id（整合）・後継の binding（master_id / incarnation / copy_id、entry の記録と同じ、同じ lineage）・後継の WAL pin が空き・引数が安全、の**全部**が揃うときだけ | `OldMasterContinuation.lean` | 24 通りの失敗（それぞれ別の理由で、どれも印を付けない）、出荷表では常に不承認 |
| P0（`history left_pending`）の送信と**確認**（旧 master 自身の stats: marker `pending <hid>`・copy_state `left_pending`・guard ok。応答だけでは確認としない）。確認できなければ P0 を取り消して**印の無い窓**として進める | `windowLeftMark`（`Operator/Handovers.lean`）、`p0Confirmed` | P0 の各応答、確認の各欠け |
| 衝突した P0 の掃除（ledger のどの entry も名指さない `pending` marker は hid で cancel） | `orphanP0`、`windowPre` | marker の各形 |
| **fence 点**の記録: demoting entry の write（V1 より前）が `fenceIntent` を立てる。P0 が確認されていない記録は fence 点に進めない | `atFencePoint`、`mayRecordFence` | 全状態・別 hid |
| 印のある窓の **marked `fence_report`**（F1〜F5）と `fence_marker_durable 1` の確認 | `windowSeq`、`fenceReportMarkedCmd`、`markerDurable` | 行の形（flared の 16 引数）、durable 語 |
| **d01 を operator 自身の読みから再計算**（台帳の H0 束縛 + fence 報告の L。報告の master_id / incarnation / epoch が束縛した旧 master のものか、L > 0）し、seal に `left_copy_id d01_map_version d01` を載せる。作れなければ記録は `fallback`、seal は印なし | `sealPlan`、`afterFenceReport`、`SealArgs.left` | golden の d01 と一致、各不一致、全状態 |
| **V1' の guard（R-NR3）**: fence 点の後は V1' を決して送らない。唯一の関所（`rollbackGuard` の呼び出し元）を `guardRollback` に置換。生きている旧 master は「もう一度 handover」（既存の `reHandover` の枝＝successor の discard 確認 → fresh window / halt）、記録は `abortedAfterFence`。印の無い窓・fence 点の前は `Handover.rollbackGuard` と同一 | `guardRollback`、`afterFenceAbort`、`Handovers.lean` | 状態 × phase × listed × terminating の 400 通り超で `.send` が 0、印の無い経路は同一 |
| **旧 master を昇格させない（R-NR）**: `abortedAfterFence` / fence 後の fallback の旧 master を held keys に足す。`left_guard` が fenced / hold / broken / unknown / undecided と報告する copy は昇格候補として `forbidden`（`PromotionEvidence.classify` の外側の薄い wrapper。`classify` 自体と証明は無変更） | `leftFencedKeys`、`classifyGuarded`、`Main.lean`・`Handovers.lean` の呼び出し | 状態表、wrapper の等価性 |
| **fence 点の前の cancel**: fence 点が記録されなかった（write の失敗）窓の P0 は `left_pending_cancel` で戻す。fence が始まっていたと答えられたら `abortedAfterFence`（何も戻さない） | `cancelDue`、`afterCancel`、`Handovers.lean` | 全状態 × 全 phase で fence 点の後に cancel は出ない |
| **後継の記録 v2 の読み戻しと再検査**（R-D1〜R-D4）: 記録の束縛項目を台帳と項目ごとに比べ、d01 と d2 を生の項目から再計算し、許可表（completed・caught_up・S/L>0・E'≠E・map_version_c の範囲・committed_at の範囲）を見る。`h2_field_mismatch:<項目>` | `parseRecord`、`checkRecord` | 肯定（flared の記録の形）＋ 17 項目を d2 を作り直しても拒否 |
| pin owner の確認（後継の stats: `wal_pin_left_owner` = copy_id、`wal_pin_left_hid` = hid、loss なし） | `pinOwnerTaken` | 各欠け |
| **grant（H3）の判定**: 記録の検証済み・lease 世代と map version の不変・後継が E' で同じ master_id / incarnation / copy_id・pin owner・旧 master の copy_id（世代込み）が束縛したもの・旧 master が `fenced` を報告・Master に割り当てられていない・`latest == L`・再合流の上限内。**どれか 1 つでも崩れれば fallback（既存の rebuild / discard-before-copy）**、旧 master がまだ読めないときだけ wait。1 回限りの id と `dg`（golden と同じ構成）、期限は再合流の上限以内 | `grantDecision`、`afterGrant`、`leftRejoinGrantCmd` | 10 の fallback の理由、wait、全状態 |
| **operator の再起動**（`resume`）: 各状態で旧 master の読みに応じて proceed / cancel P0（fence 点の前だけ）/ keep fenced / fallback / done。**どの状態の結果も旧 master を戻さない** | `resume`、`keepAfterDone` | 全状態 × 意図 × 読みの組合せ、JSON の往復で同じ判断 |

## 設計の文面を実装で決めた点

1. **印の付く時点**: 設計は「窓の H0 に付く」。operator は窓の開く（successor / replicas の open）直後、V1 の前に決める。fence 点（印の記録）は、既存の「demoting entry を CAS で書いてから V1 を送る」順序に乗せた（新しい API 書き込みは足していない）。P0 の送信は台帳に記録される前。再起動で落ちて記録が無いときの P0 は、次の窓の `windowPre` の `orphanP0` が戻す（次の印のある窓の P0 の上書きでも戻る）。
2. **d01 の「operator 自身の読み」**: L は fence の後にしか決まらないので、d01 は marked `fence_report` の応答から作る（H0 の束縛 = 台帳の `leftCopy`、L = 報告）。後継が生の項目から再計算して違えば `refused:d01_mismatch`（flared の段 1）。
3. **fence 点の後の abort は既存の `reHandover` の枝に乗せた**（R-NR3 iv）。`rollbackGuard` の唯一の呼び出し元は変えず、判定関数だけ `guardRollback` に差し替えた。旧 master の pod が listed でないときの `hold` は従来のまま。
4. **fresh window は印を持たない**: 記録は hid に束縛され（`marked` は `l.hid == e.hid`）、`windowReHandover` が新しい hid を作った時点で、古い記録は何も禁じず、何も許さない。
5. **終わった entry の保持**: `phase = done` の entry は今は ledger から消える。印のある継続が `recorded / granted / installed` の間だけ保持する（`keepAfterDone`）。その間の entry は handover の step を取らず、新しい handover の開始を止めない（`prev` から除く）。grant の発行・失効・追いつき監視の IO は段 3。
6. **grant の命令 `history left_rejoin_grant` は flared にまだ無い**（段 1 の文書の「段 2 に残るもの」= `decide_left_copy`・`repl_left_confirm`・`repl_left_installed`・install の batch）。operator はその行を作る関数と ledger 上の状態遷移までを持ち、送信の IO は付けていない。
7. **`PromotionEvidence.classify` は変えない**: 証明（`PromotionForbiddenProofs`）がその定義を展開するため。`left_guard` の統計を読む wrapper `classifyGuarded` を 6 か所の呼び出し元に差した（`left_guard` の無い応答は従来と同じ値を返す。全体の等価性は試験で縛る）。

## 段 3・4 に残るもの

- **flared 側の再合流**（段 1 の文書の「段 2 に残るもの」）: `decide_left_copy`（D0〜D18）、`left_copy_rejoin`、`repl_left_confirm`（確認 latch）、`repl_left_installed`、`left_rejoin_grant`、install の 1 batch、人の承認の discard / rebuild の出口（`gate_allow` の token の消費と別 data_dir の rebuild）、pin の renew の operator 命令。operator の grant はこれらが入るまで送れない。
- **operator の IO**（段 3）: grant の送信・CAS・失効・revoke（次の handover の intent に同乗）、`repl_continuation` の probe の送信と `checkRecord` の呼び出し（記録 → recorded）、`wal_pin release … left:<copy_id>` の送信（追いつき後）、`installed → caughtUp` の監視、Event / metric、CRD schema の読み戻しの E2E、HOLD の forbidden 分類（`PromotionEvidence` の `continuedFor` との結線）、`Limits` の承認の手順。
- **kind の E2E**（段 4）: 設計 §13.2 の一覧（`…-abort-after-fence-*`、`…-pre-fence-cancel`、`…-unmarked-rollback-unchanged` ほか）と、実測 V8（書き込み量）・V9（fence の fsync）・V11・V18（abort の費用）。有効化は定数の承認（別の承認）。
- **未検証**: operator の IO の配線（`windowLeftMark`・marked fence report・guard の差し替え）は、本番では常に定数表で止まるため、実際の flared との往復は段 4 の E2E まで走らない。単体では、判断・行・台帳を縛っている。

## 検証の範囲

- `kjob lake build FlareOperator flare_operator flare_e2e flare_unit`、`kjob lake exe flare_unit`（新規の `UnitTestsLeftCopy` は golden・印・配線の行・R-NR・cancel・seal・記録・grant・再起動・台帳の各群）。
- 既存の単体は変更なし（`Handover.Entry` に既定値つきの項目を 1 つ、`SealArgs` に既定値つきの項目を 1 つ足した。印の無い経路の行と JSON は変わらないことを試験で縛る）。
- 実行していないもの: kind 上の E2E、flared との往復。
