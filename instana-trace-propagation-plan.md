# Instana Trace-Context Propagation Fix — Implementation Plan

**Branch:** `feature/2025.06.04.13-smr` (current)
**Owner:** TBD
**Related trace:** `74b755c4e8eefeb1` (72 s unaccounted in waterfall)
**Status:** Patch #1 applied (uncommitted); remaining work scoped below.

---

## 1. Background

Instana's waterfall for `POST SubNav/process` showed the root span at 72.52 s with children summing to <1 s. Analysis of the raw trace (4,090 spans) revealed ~72,178 ms of wall-clock time living in **orphan subtrees** — spans whose `parentId` pointed at a span that was no longer active on the thread recording them.

### Root cause

ICE hands work off to other threads through three mechanisms:

1. `CompletableFuture.supplyAsync(...)` without an explicit executor → `ForkJoinPool.commonPool`.
2. `IceConcurrentTaskExecutor.execute/submit(...)` → wraps the task in `IceTaskRunner` / `IceCallableRunner` and runs it on a pooled thread.
3. Spring `@Async` methods → proxy dispatches the call to an executor.

All three paths propagate **ICE context** (`clientId`, `journeyIdentifier`, `requestId`) but **none propagate Instana span context**. Any `@Span(type = INTERMEDIATE)` executed on the worker thread has no active parent, so it either starts a detached trace or attaches to a stale/ended span. The result is a fragmented waterfall where aggregate time is unaccounted for.

### Fix principle

At every thread boundary, the submitter must emit a correlation signal (EXIT header or captured span context) and the worker thread must re-activate it before user code runs.

---

## 2. Scope

### In scope

- Extend `IceTaskRunner` and `IceCallableRunner` to capture & restore Instana span context.
- Add a Spring `TaskDecorator` equivalent for `@Async` boundaries.
- Fix the five bare `CompletableFuture.supplyAsync` callsites.
- Validate with a representative trace after each phase.

### Out of scope

- Changes to ICE functional behaviour.
- Changes to thread-pool sizing or pool topology.
- Instana agent upgrades.
- Frontend/RUM correlation.

---

## 3. Work already done

| # | Change | File | State |
|---|--------|------|-------|
| P1 | `INTERMEDIATE` → `ENTRY` on `doProcessPayload` | `pbs-0080-runtime/ice-runtime-uiservice-impl/.../AsyncProcessor.java:101` | Applied, **uncommitted** |

Reference patch: `/sessions/awesome-upbeat-darwin/mnt/diagnostics-workbench/trace-propagation-fix.patch`.

---

## 4. Phased implementation

### Phase 0 — Validate Patch #1 (blocking for phases 1–3)

**Goal:** Confirm the ENTRY fix actually collapses the 72 s gap before investing in broader work.

Steps:
1. Build `ice-runtime-uiservice-impl` with Patch #1.
2. Deploy to the same environment that produced trace `74b755c4e8eefeb1`.
3. Re-run the workflow that produced the original 72 s trace.
4. Export the new trace and compare:
   - Parent `sdk.uiservice-processFull-with-wait-for-tearDown` duration still ~72 s.
   - Children should now sum to within a few hundred ms of parent (not < 1 s).
   - Orphan subtree count in the exported JSON should drop to near-zero for that trace.

**Exit criteria:** Gap between parent duration and merged child intervals is < 5 % of parent duration.

If Phase 0 fails, stop and re-examine whether the worker thread is actually taking the `doProcessPayload` path (vs. the sibling `doProcessPayloadWithNoWaitForTearDown` which was already ENTRY).

---

### Phase 1 — Trace-context propagation in `IceTaskRunner` / `IceCallableRunner`

**Goal:** Fix ~30 `taskExecutor.execute/submit` callsites in one place.

#### 1.1 `IceTaskRunner.java`

File: `pbs-0010-core/ice-core/ice-core-impl/src/main/java/com/majesco/ice/core/threadpool/IceTaskRunner.java`

Changes:
- Add field to hold the captured Instana span context (exact type per SDK version; usually an opaque handle).
- In `afterPropertiesSet()` (runs on submitter thread), capture the active span context via the Instana SDK.
- In `run()`, re-activate the captured context around `this.task.run()`, closing the scope in a `finally`.

Pseudocode pattern:

```java
// new field
private Object capturedSpanContext;

@Override
public void afterPropertiesSet() throws Exception {
    // existing clientId / journey / requestId capture ...
    this.capturedSpanContext = SpanSupport.getActiveSpanContext(); // per SDK
}

@Override
public final void run() {
    // existing appContext / sentinel setup ...
    Object scope = null;
    try {
        if (this.capturedSpanContext != null) {
            scope = SpanSupport.activate(this.capturedSpanContext);
        }
        this.task.run();
    } finally {
        if (scope != null) {
            SpanSupport.close(scope); // or AutoCloseable pattern
        }
        // existing tearDown ...
    }
}
```

**SDK method names:** confirm against the version in `com.instana.sdk.support.SpanSupport` currently on the classpath. The capture/activate/close triplet exists in all recent SDK versions; the exact signature varies.

#### 1.2 `IceCallableRunner.java`

Apply the identical pattern to the `call()` method.

#### 1.3 Null-safety & no-agent case

`SpanSupport` is a no-op when the Instana agent isn't attached. Mirror the defensive pattern already in `SpanUtil` — swallow exceptions so unit tests and local runs never fail because of tracing glue.

#### 1.4 Unit tests

- New tests in `ice-core-impl`'s test module:
  - Submitter has active span → worker thread sees non-null captured context.
  - Submitter has no active span → worker runs normally, no NPE.
  - Task throws → scope is still closed; existing `caughtException` flow unaffected.

#### 1.5 Acceptance

Pick a callsite that today fragments (e.g., `AsyncEventExecutor:85`), trigger it with an active trace, and verify the downstream `@Span(INTERMEDIATE)` spans nest under the caller in Instana.

---

### Phase 2 — `@Async` boundary

**Goal:** Fix the seven `@Async` sites in verticles / email service / pre-cacher.

#### 2.1 `TaskDecorator`

Create `IceInstanaTaskDecorator` implementing `org.springframework.core.task.TaskDecorator`. The decorator captures the Instana span context in `decorate(Runnable)` (submitter thread) and wraps the runnable to re-activate it (worker thread). Same capture/restore semantics as Phase 1.

#### 2.2 Register on `@Async` executor(s)

Find the `ThreadPoolTaskExecutor` bean(s) used by Spring `@Async` (check `@EnableAsync` config and any `AsyncConfigurer` implementation in `pbs-0010-core`). Attach the decorator via `.setTaskDecorator(new IceInstanaTaskDecorator())`.

If the same decorator also composes ICE context capture (optional consolidation), wire it once; otherwise keep Instana-only and leave existing ICE propagation untouched.

#### 2.3 Acceptance

Fire an event flowing through `SendgridEmailService:56` or a `PostgresRecordVerticle` site with an active trace; confirm the `@Async` method's spans appear as children of the caller.

---

### Phase 3 — Bare `CompletableFuture.supplyAsync` callsites

**Goal:** Five callsites that bypass `iceTaskExecutor` entirely.

| # | File | Line | Recommended approach |
|---|------|------|----------------------|
| a | `UIServiceImpl.java` | 485 | Route through `iceCommonThreadPoolExecutor` |
| b | `UIServiceImpl.java` | 598 | Route through `iceCommonThreadPoolExecutor` (EXIT header at :597 already exists; paired ENTRY now in AsyncProcessor) |
| c | `FileUploadController.java` | 262 | Route through `iceCommonThreadPoolExecutor` |
| d | `TenantManagementService.java` | 218 | Route through `iceCommonThreadPoolExecutor` |
| e | `SandboxManagementController.java` | 728 | Route through `iceCommonThreadPoolExecutor` |

Change shape (per callsite):

```java
// before
CompletableFuture.supplyAsync(() -> doWork());

// after
CompletableFuture.supplyAsync(() -> doWork(), iceCommonThreadPoolExecutor);
```

After Phase 1, this auto-propagates both ICE *and* Instana context because the executor wraps the submitted `Runnable`/`Supplier` in an `IceTaskRunner`/`IceCallableRunner` equivalent. Note: `CompletableFuture.supplyAsync(Supplier, Executor)` calls `executor.execute(runnable)` where `runnable` wraps the supplier — so the existing `IceConcurrentTaskExecutor.execute(Runnable)` override kicks in. Confirm this path in one test before fanning out.

**Fallback (if routing through the executor is infeasible at a given callsite):** apply the EXIT-header + ENTRY-span pattern, mirroring `UIServiceImpl:597 ↔ AsyncProcessor:191`.

#### 3.1 Executor choice per callsite

Default to `iceCommonThreadPoolExecutor`. Revisit if any site has long blocking work that would swamp the shared pool; in that case use a dedicated pool already defined in `CoreConfig.java` (`iceAsyncFlowThreadPoolExecutor`, `iceConnectorThreadPoolExecutor`, `preCacheThreadPoolExecutor`, `iceCacheEvictionThreadPoolExecutor`).

#### 3.2 Acceptance

For each callsite, capture a trace that hits it and verify the child spans nest under the initiating request.

---

### Phase 4 — Optional hardening

Only tackle if Phase 0–3 leave residual gaps.

- **`BaseStepHandler.handleStep` (line 141) INTERMEDIATE → ENTRY.** Promote only if step-handler spans still orphan after Phase 1.
- **Promote hot-path INTERMEDIATE spans to ENTRY** where the code is genuinely a new logical boundary (rare — generally prefer fixing propagation over promoting spans).
- **Coverage script**: add a CI grep to fail PRs that introduce `CompletableFuture.supplyAsync(` without a second arg, or `new Thread(` bypassing the executors.

---

## 5. File-by-file change list

| Phase | File | Change type |
|-------|------|-------------|
| 1.1 | `pbs-0010-core/.../threadpool/IceTaskRunner.java` | Add span capture/restore |
| 1.2 | `pbs-0010-core/.../threadpool/IceCallableRunner.java` | Add span capture/restore |
| 1.4 | `pbs-0010-core/.../threadpool/IceTaskRunnerTest.java` | New tests |
| 1.4 | `pbs-0010-core/.../threadpool/IceCallableRunnerTest.java` | New tests |
| 2.1 | `pbs-0010-core/.../threadpool/IceInstanaTaskDecorator.java` | New class |
| 2.2 | `pbs-0010-core/.../threadpool/bootstrap/CoreConfig.java` (or AsyncConfig) | Register decorator |
| 3.a | `pbs-0080-runtime/.../uiservice/impl/UIServiceImpl.java:485` | Add executor arg |
| 3.b | `pbs-0080-runtime/.../uiservice/impl/UIServiceImpl.java:598` | Add executor arg |
| 3.c | `.../FileUploadController.java:262` | Add executor arg |
| 3.d | `.../TenantManagementService.java:218` | Add executor arg |
| 3.e | `.../SandboxManagementController.java:728` | Add executor arg |

---

## 6. Validation strategy

Per phase, re-run the standard journey that produced trace `74b755c4e8eefeb1` and:

1. Export trace JSON via the Instana API or the local analyzer.
2. Run the existing analyzer in this repo (`diagnostics-workbench`) to compute:
   - Root duration.
   - Merged child-interval wall-clock.
   - Orphan subtree count and merged orphan duration.
3. Record before/after numbers in a simple table in the PR description.

Target after all phases: **orphan merged duration < 2 % of root duration** on the reference trace.

---

## 7. Rollout

- Feature flag: existing `Feature.ENABLE_DETAILED_SPAN_ANNOTATIONS` covers `SpanUtil.annotate` calls but does *not* gate Phase 1–3 propagation. Propagation is behaviourally safe (no-op when agent absent) and should go in ungated.
- Deploy order: `pbs-0010-core` first (Phase 1 + 2). Verify in non-prod. Then `pbs-0080-runtime` (Phase 3).
- Rollback: revert the PR(s); no schema / data / config coupling.

---

## 8. Risks

| Risk | Likelihood | Mitigation |
|------|-----------|-----------|
| Span scope not closed on exception path | M | `finally { scope.close(); }` in runners; unit test with throwing task |
| SDK method names differ across Instana SDK versions | M | Confirm against `SpanSupport` on classpath before coding; encapsulate in a thin helper |
| Shared `iceCommonThreadPoolExecutor` gets saturated by Phase 3 additions | L | Monitor pool queue depth post-deploy; swap to dedicated pool if needed |
| Double-activation when caller already has active span on pooled thread from prior task | L | Capture context is per-task; runners set-then-close each time |
| Performance overhead of capture/activate on every task | L | Instana's `SpanSupport` is designed for this; overhead is microseconds |

---

## 9. Estimates (rough)

| Phase | Eng-days |
|-------|---------|
| 0 — validation | 0.5 |
| 1 — runners | 1.5 (incl. tests) |
| 2 — @Async decorator | 0.5 |
| 3 — supplyAsync callsites | 0.5 |
| 4 — optional hardening | 0.5 |
| **Total** | **~3.5 days** |

---

## 10. Open questions

1. Exact Instana SDK version on the classpath — confirms capture/activate API surface.
2. Is there already a Spring `AsyncConfigurer` with a configured `TaskExecutor`, or does `@Async` fall back to Spring's `SimpleAsyncTaskExecutor`? (affects Phase 2 wiring)
3. Does `CompletableFuture.supplyAsync(Supplier, Executor)` actually exercise `IceConcurrentTaskExecutor.execute(Runnable)` — verify with a dry-run before Phase 3 fan-out.
4. Any customer environment where the Instana agent is intentionally absent? (drives defensiveness expectations in runners)

---

## 11. Reference — audit results

**Bare `CompletableFuture.supplyAsync` (5 sites):** `FileUploadController:262`, `UIServiceImpl:485`, `UIServiceImpl:598`, `TenantManagementService:218`, `SandboxManagementController:728`.

**`taskExecutor.execute/.submit` on lambdas/method-refs (~20 sites):** `ConnectorCacheService` (4), `ProcessingEventListener:133`, `BaseBroadcastEventListener:104`, `ConnectorRestExecutorPool:65`, `FlowPreCacher` (4), `AsyncEventExecutor:85`, `StartTransactionOperationHandler:336`, `ExecuteAsyncFlowEventListener:71`, `LoginSuccessEventHandler` (2), `NewRuntimeContainerRelationLoaderBasedOnObjectTree` (3), `FullPayloadGenerator:576`.

**`@Async` annotations:** `RedisRecordVerticle:103`, `PostgresRecordVerticle` (5), `PostgresSequenceVerticle:43`, `PostgresDatabaseMetadataRepository:194`, `SendgridEmailService:56`, `FlowPreCacherImplAsync:89`.

**Correctly emitting EXIT correlation today:** only `UIServiceImpl:454`, `:526`, `:597`.
