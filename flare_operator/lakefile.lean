import Lake
open Lake DSL

package flare_operator where
  leanOptions := #[
    ⟨`pp.unicode.fun, true⟩,
    ⟨`autoImplicit, false⟩
  ]

/-- The SIGTERM flag of the leader (c/sigterm.c, Operator/Sigterm.lean): the
    handler only sets a flag, the leader loop releases its lease at a safe
    boundary. Linked into every executable of the package. -/
target sigterm.o pkg : System.FilePath := do
  let oFile := pkg.buildDir / "c" / "sigterm.o"
  let srcJob ← inputTextFile <| pkg.dir / "c" / "sigterm.c"
  let weakArgs := #["-I", (← getLeanIncludeDir).toString]
  buildO oFile srcJob weakArgs #["-fPIC"] "cc" getLeanTrace

extern_lib libflaresigterm pkg := do
  let ffiO ← sigterm.o.fetch
  let name := nameToStaticLib "flaresigterm"
  buildStaticLib (pkg.nativeLibDir / name) #[ffiO]

/-- The operator: every module but the E2E harness (FlareOperator.E2E is
    its own library below) and FlareOperator.Main, the root of the executable
    flare_operator. Main is not in this library: as a library module and as an
    executable root it was elaborated twice in one build ("Built
    FlareOperator.Main" twice), the library's Main:c.o has no `main`, and a
    compiler cache could store an object of a Main.c read while it was being
    rewritten (an empty object under the full file's key: `undefined reference
    to main` at link). Nothing imports Main. A new top-level directory under
    FlareOperator/ is listed here. -/
@[default_target]
lean_lib FlareOperator where
  globs := #[.one `FlareOperator.Kubectl, .one `FlareOperator.TcpServer,
    .submodules `FlareOperator.Crypto, .submodules `FlareOperator.Flare,
    .submodules `FlareOperator.Health, .submodules `FlareOperator.K8s,
    .submodules `FlareOperator.Metrics, .submodules `FlareOperator.Migration,
    .submodules `FlareOperator.Operator, .submodules `FlareOperator.Repro,
    .submodules `FlareOperator.Server, .submodules `FlareOperator.StateMachine]

@[default_target]
lean_exe flare_operator where
  root := `FlareOperator.Main

/-- The E2E harness, compiled at -O0 like the unit checks: its suites are
    long constant scripts (E2E/Tests/ContinuousReplicationLimits.c took 28 min
    of C compile at -O3 in a cache-miss build, kjob-run-flare-operator-8ad1);
    it drives kubectl and waits, so -O0 costs nothing at run time. Nothing in
    the operator imports it. -/
lean_lib FlareOperatorE2E where
  globs := #[.submodules `FlareOperator.E2E]
  moreLeancArgs := #["-O0"]

lean_exe flare_e2e where
  root := `FlareOperator.E2E.Main
  moreLeancArgs := #["-O0"]

lean_exe circuit_breaker_sim where
  root := `FlareOperator.StateMachine.CircuitBreakerSimMain

/-- The unit checks, a library of their own compiled at -O0: each constant
    check is specialised into tens of thousands of C lines (UnitTests.lean
    ~2,900 lines -> UnitTests.c ~520,000 lines), which -O3 compiled in ~75 min
    on CI and -O0 in about a minute. The checks run in well under a second
    either way. Not part of FlareOperator, so the operator never builds them. -/
lean_lib FlareOperatorTests where
  globs := #[.submodules `FlareOperatorTests]
  moreLeancArgs := #["-O0"]

/-- Executable unit checks for the pure decision code (see UnitTests.lean). -/
lean_exe flare_unit where
  root := `FlareOperatorTests.UnitTests
  moreLeancArgs := #["-O0"]

/-- Peak memory of the operator's pod listing against a fake kubectl
    (scripts/measure-operator-pod-list.sh). Prints; asserts nothing. -/
lean_exe flare_podlist_probe where
  root := `FlareOperatorTests.PodListProbe
  moreLeancArgs := #["-O0"]

/-- history-tracking 10: deterministic replay of the promotion decision
    (docs/analysis-rc67-matrix-failures-2026-10-15.md). Prints; asserts nothing. -/
lean_exe ht10_replay where
  root := `FlareOperator.Repro.HistoryTracking10
