/-
  StateMachine/LeftDigest.lean — the canonical, domain separated encoding and the SHA-256 digests of
  the old master continuation's evidence chain (docs/design-old-master-continuation.md, 3.1.1) and of
  the copy state record (4.2.1a). Pure. The flared side is src/lib/left_digest.h; both read the same
  golden file (test/lib/left_digest_golden.txt, written by the independent python reference), so the
  two languages produce the same 32 bytes.

  enc(kind, fields) = prefix (ASCII, NUL terminated, one per kind) ‖ schema version (1 byte) ‖
  for every field, in the kind's order: tag (1 byte, the 1-based position) ‖ len (u32 BE) ‖ value.
  Integers are u64 BE, booleans one byte, strings as their UTF-8 bytes, a copy id is
  "<uuid>:<generation>". There is no optional field. boot_id and the pod UID are in no digest.

  The operator never trusts a digest it was handed: d01 is recomputed from the operator's OWN reads
  (the ledger's H0 binding and the fence report's L) and compared with what the successor echoes.
-/
import FlareOperator.Crypto.Sha256

namespace FlareOperator.LeftDigest

open FlareOperator.Crypto (sha256 toHex fromHex?)

/-- One field of an encoding. `raw` is a digest given as its 32 raw bytes. -/
inductive Item where
  | s (v : String)
  | u (v : Nat)
  | b (v : Bool)
  | raw (v : ByteArray)

def schemaVersion : UInt8 := 1

def prefixD01 : String := "flare/old-master-continuation/d01/v1"
def prefixD2 : String := "flare/old-master-continuation/d2/v1"
def prefixDg : String := "flare/old-master-continuation/dg/v1"
def prefixCopyState : String := "flare/copy_state/v1"

private def u32be (n : Nat) : ByteArray :=
  ByteArray.mk #[(n >>> 24).toUInt8, (n >>> 16).toUInt8, (n >>> 8).toUInt8, n.toUInt8]

private def u64be (n : Nat) : ByteArray :=
  ByteArray.mk <| (List.range 8).toArray.map fun i => (n >>> ((7 - i) * 8)).toUInt8

private def itemBytes : Item → ByteArray
  | .s v => v.toUTF8
  | .u v => u64be v
  | .b v => ByteArray.mk #[if v then 1 else 0]
  | .raw v => v

/-- The canonical encoding of `items` under the kind's prefix. -/
def enc (pre : String) (items : List Item) : ByteArray := Id.run do
  let mut out := pre.toUTF8
  out := out.push 0
  out := out.push schemaVersion
  let mut tag : Nat := 0
  for it in items do
    tag := tag + 1
    let v := itemBytes it
    out := out.push tag.toUInt8
    out := out ++ u32be v.size
    out := out ++ v
  return out

def digestOf (pre : String) (items : List Item) : ByteArray := sha256 (enc pre items)

/-- d01: H0 and H1 bound together. `copyId`s are with their generation. -/
structure D01 where
  hid : String
  partition : Nat
  gen : Nat
  leaderEpoch : Nat
  mapVersion : Nat
  fromEpoch : String
  lastLsn : Nat
  leftCopyId : String
  leftMasterId : String
  leftIncarnation : String
  succMasterId : String
  succIncarnation : String
  succCopyId : String
  deriving Repr, BEq

def D01.items (x : D01) : List Item :=
  [.s x.hid, .u x.partition, .u x.gen, .u x.leaderEpoch, .u x.mapVersion, .s x.fromEpoch, .u x.lastLsn,
   .s x.leftCopyId, .s x.leftMasterId, .s x.leftIncarnation, .s x.succMasterId, .s x.succIncarnation,
   .s x.succCopyId]

def D01.digest (x : D01) : ByteArray := digestOf prefixD01 x.items
def D01.hex (x : D01) : String := toHex x.digest

/-- d2: every item of the successor's record (v2), in the record's order. `d01` = the 32 raw bytes. -/
structure D2 where
  d01 : ByteArray
  recordVersion : Nat := 2
  hid : String
  partition : Nat
  gen : Nat
  leaderEpoch : Nat
  fromEpoch : String
  lastLsn : Nat
  leftCopyId : String
  leftMasterId : String
  leftIncarnation : String
  toEpoch : String
  seq : Nat
  caughtUp : Bool
  completed : Bool
  masterId : String
  incarnation : String
  copyId : String
  mapVersionC : Nat
  committedAtMs : Nat

def D2.items (x : D2) : List Item :=
  [.raw x.d01, .u x.recordVersion, .s x.hid, .u x.partition, .u x.gen, .u x.leaderEpoch, .s x.fromEpoch,
   .u x.lastLsn, .s x.leftCopyId, .s x.leftMasterId, .s x.leftIncarnation, .s x.toEpoch, .u x.seq,
   .b x.caughtUp, .b x.completed, .s x.masterId, .s x.incarnation, .s x.copyId, .u x.mapVersionC,
   .u x.committedAtMs]

def D2.digest (x : D2) : ByteArray := digestOf prefixD2 x.items
def D2.hex (x : D2) : String := toHex x.digest

/-- dg: the operator's grant. `d2` = the 32 raw bytes. -/
structure Dg where
  d2 : ByteArray
  grantId : String
  leaderEpoch : Nat
  mapVersion : Nat
  expiresMs : Nat
  leftCopyId : String
  hid : String

def Dg.items (x : Dg) : List Item :=
  [.raw x.d2, .s x.grantId, .u x.leaderEpoch, .u x.mapVersion, .u x.expiresMs, .s x.leftCopyId, .s x.hid]

def Dg.digest (x : Dg) : ByteArray := digestOf prefixDg x.items
def Dg.hex (x : Dg) : String := toHex x.digest

/-- The copy state record's digest (4.2.1a). `hid` is "-" for none. -/
structure CopyState where
  copyId : String
  kind : String
  epoch : String
  gen : Nat
  hid : String
  seqBefore : Nat
  nOps : Nat
  deriving Repr, BEq

def CopyState.items (x : CopyState) : List Item :=
  [.s x.copyId, .s x.kind, .s x.epoch, .u x.gen, .s x.hid, .u x.seqBefore, .u x.nOps]

def CopyState.digest (x : CopyState) : ByteArray := digestOf prefixCopyState x.items
def CopyState.hex (x : CopyState) : String := toHex x.digest

/-- The field types of each kind, in order (the golden file lists items as text). `h` = a digest as hex. -/
def kindTypes : String → Option String
  | "d01" => some "suuuusussssss"
  | "d2" => some "husuuusussssubbsssuu"
  | "dg" => some "hsuuuss"
  | "copy_state" => some "sssusuu"
  | _ => none

def kindPrefix : String → Option String
  | "d01" => some prefixD01
  | "d2" => some prefixD2
  | "dg" => some prefixDg
  | "copy_state" => some prefixCopyState
  | _ => none

/-- Items of the golden file's text form -> typed items (none = a malformed line). -/
def parseItems (types : String) (raw : List String) : Option (List Item) :=
  if types.length != raw.length then none else
  (types.toList.zip raw).mapM fun (t, v) =>
    match t with
    | 's' => some (Item.s v)
    | 'u' => v.toNat?.map Item.u
    | 'b' => if v == "0" then some (Item.b false) else if v == "1" then some (Item.b true) else none
    | 'h' => (fromHex? v).bind fun b => if b.size == 32 then some (Item.raw b) else none
    | _ => none

/-- The digest (hex) of the text form of a golden line's items under `kind`. -/
def goldenHex (kind : String) (rawItems : List String) : Option String := do
  let types ← kindTypes kind
  let pre ← kindPrefix kind
  let items ← parseItems types rawItems
  pure (toHex (digestOf pre items))

end FlareOperator.LeftDigest
