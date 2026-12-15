/-
  Operator/Sigterm.lean - a clean SIGTERM of the operator, seen as a flag.

  Without a handler SIGTERM ends the process at once (tini forwards it, see
  Dockerfile.operator): the lease stays held until it expires and the next
  leader waits for that (15 s) while the master's preStop gets no answer.
  With the handler installed (c/sigterm.c: it only sets a flag) the leader
  can stop acting at a safe boundary and release its lease
  (LeaseKeeper.releaseVerdict). A crash or SIGKILL runs no handler: the
  lease expires as before.
-/

namespace FlareOperator.Sigterm

/-- Install the handler (leader loop only; a standby keeps the default action). -/
@[extern "flare_sigterm_install"] opaque install : IO Unit

/-- True once a SIGTERM was received after `install`. -/
@[extern "flare_sigterm_requested"] opaque requested : IO Bool

end FlareOperator.Sigterm
