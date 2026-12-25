/-
  Pure part of the reservation E2E E11 (PR #290): was the move of the proxy started WITH a destination?
  The move record's reason is rewritten by later phases, so the evidence is the operator's
  FlareCordonMoveStarted event of that move: "moving pod P (role) off cordoned node N: started (method[; nodes …]), request ID".
  Unit-tested in UnitTestsReservation.lean. Anything that cannot be tied to the move is NOT a pass.
-/

namespace FlareOperator.E2E.ProxyMoveEvidence

private def contains (s sub : String) : Bool := (s.splitOn sub).length > 1

/-- The verdict on the move `moveId` of pod `pod` from the FlareCordonMoveStarted messages:
    `.ok true` = started with a destination, `.ok false` = started without one (the unplanned move),
    `.error why` = no start event of this move could be found (unobserved, counts as a failure). -/
def verdict (pod moveId : String) (startMessages : List String) : Except String Bool :=
  if moveId.isEmpty then .error s!"the move of {pod} has no id in the record" else
  match startMessages.filter fun m => contains m s!"moving pod {pod} (" && m.endsWith s!", request {moveId}" with
  | [] => .error s!"no FlareCordonMoveStarted event of {pod} for request {moveId}"
  | ms => .ok (ms.all fun m => contains m "started (" && contains m "; nodes ")

end FlareOperator.E2E.ProxyMoveEvidence
