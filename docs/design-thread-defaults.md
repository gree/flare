# thread-pool-size, proxy-concurrency, mutex-slot: what they bound, and the defaults

flared defaults (`src/flared/ini_option.h`): `thread-pool-size` 5, `proxy-concurrency` 2,
`mutex-slot` 64. An older deployment ran 16 / 8 (or the core count above 8) / 1024.
Result of the measurement below: **the defaults stand** (no old value was better).
The three are settable from the CR (`spec.rocksdb.threadPoolSize`, `proxyConcurrency`,
`mutexSlot`).

## What each bounds

| option | bounds | reload (SIGHUP) |
|---|---|---|
| `thread-pool-size` | the **idle** thread objects a pool keeps for reuse (`thread_pool::clean`: a finished thread is kept while `_pool.size() < max`). There are two pools of this size (request pool, other pool). It is not a cap on request threads (that is `max-connection`) and not on proxy threads (that is `proxy-concurrency`). A larger value saves a `pthread_create` when a burst of connections follows a quiet period; a smaller one frees the idle stacks sooner. | yes ("(dynamic)"): `flared::reload` calls `set_max_pool_size` on both pools. A smaller value is reached as threads finish; idle objects already kept stay until used. |
| `proxy-concurrency` | forwarding threads (one connection each) per destination node, in `cluster::_get_proxy_thread`: while a node has fewer than N, new `handler_proxy` threads are started; a request picks one by `key_hash % n`, so the order of the writes of one key to one replica is kept at any N. Writes to replicas and proxied reads share them. Each thread runs its queue one request at a time, so N is the number of forwards in flight to one node; `noreply-window-limit` (0 = off) lets a thread send N-1 forwards without waiting for a reply, `max-total-thread-queue` (0 = unbounded) bounds the queued requests of all of them (at the bound a forward is dropped and counted `proxy_write_dropped`). `cluster-replication-concurrency` takes this value when it is not set. | no: read at start (`flared::startup`). Takes effect on restart. |
| `mutex-slot` | the size of the per-key `pthread_rwlock_t` table of the storage (`key hash % slots`): a set/add/replace/delete takes the write lock, a get the read lock, so two keys that hash to the same slot serialize. A larger table lowers the chance of that; its cost is one rwlock per slot (56 B on x86-64 glibc) and a longer `_mutex_slot_wrlock_all` (dump / flush take every slot). | no: the table is built when the storage opens. Takes effect on restart. |

## Measurement

Local cluster: 1 master + 2 replicas, RocksDB, 250k keys (10% of 6 KB, the rest 1 KB, ~700 MB
per node), a paced open-loop load (Poisson arrivals, latency from the scheduled send time),
set:get 1:3, 10% 6 KB values, 96-128 persistent connections spread over the three nodes.
`scripts/thread_defaults_bench.py` (one configuration per run, JSON per run). 8 vCPU host shared
with the load generator; flared binaries are the repository build.

Production profile = 900 commands/s in all (300 per node); 5x = 4500; stress = 12000 (4000 per
node, 2x the quoted per-pod peak). 60 / 45 / 40 s per run. client latency in ms.

| load | config | set p50 / p99 / max | get p50 / p99 / max | CPU s (3 nodes) | master threads |
|---|---|---|---|---|---|
| 1x | default (5/2/64) | 0.94 / 2.24 / 9.0 | 0.88 / 2.15 / 5.7 | 15.7 | 13 |
| 1x | thread-pool-size 10 / 16 | 0.95 / 2.28 / 11.6, 9.1 | 0.88 / 2.17 / 6.8, 3.1 | 15.8 / 16.0 | 13 |
| 1x | proxy-concurrency 4 / 8 | 0.95 / 2.32 / 8.6, 0.94 / 2.27 / 8.4 | 0.89 / 2.17 / 8.0, 0.88 / 2.13 / 10.7 | 16.2 / 16.4 | 17 / 25 |
| 1x | mutex-slot 256 / 1024 | 0.96 / 2.29 / 10.5, 0.95 / 2.25 / 9.4 | 0.89 / 2.18 / 6.7, 0.89 / 2.15 / 7.2 | 15.8 / 16.0 | 13 |
| 5x | default | 0.73 / 1.43 / 8.7 | 0.68 / 1.36 / 8.5 | 39.7 | 18 |
| 5x | thread-pool-size 10 / 16 | 0.73 / 1.43 / 9.1, 8.6 | 0.68 / 1.36 / 9.7, 8.6 | 39.2 / 39.5 | 16 / 17 |
| 5x | proxy-concurrency 4 / 8 | 0.73 / 1.45 / 15.5, 0.73 / 1.46 / 16.0 | 0.68 / 1.36 / 15.7, 0.68 / 1.37 / 17.4 | 40.8 / 42.6 | 28 / 65 |
| 5x | mutex-slot 256 / 1024 | 0.73 / 1.43 / 15.9, 10.3 | 0.68 / 1.36 / 7.1, 13.3 | 39.1 / 40.0 | 15 / 17 |
| 13x (two runs each) | default | 0.65 / 1.36-1.38 / 22.0, 17.6 | 0.62 / 1.32 / 23.5, 18.3 | 66.7, 67.6 | 13-16 |
| 13x | proxy-concurrency 8 | 0.66 / 1.42, 1.38 / **1011, 1059** | 0.62 / 1.34, 1.32 / **1012, 1060** | 74.8, 74.3 | 44-47 |
| 13x | proxy-concurrency 1 | 0.64-0.65 / 1.36-1.37 / 16.1, 15.8 | 0.62 / 1.32 / 15.7, 16.1 | 62.3, 63.2 | 11-12 |
| 13x | mutex-slot 1024 | 0.65 / 1.36 / 9.2, 12.4 | 0.62 / 1.32 / 9.9, 14.6 | 67.1, 66.5 | 13-15 |
| 13x | thread-pool-size 16 | 0.66 / 1.37 / 16.1, 0.65 / 1.36 / 9.2 | 0.62 / 1.32 / 15.4, 8.5 | 67.0, 66.3 | 13 |

Short-lived connections (a new connection every 5 requests, where the idle pool is used): at 1x
and 5x the default, 10 and 16 differ by less than 0.01 ms at p50 and p99 (5x: 0.78 / 1.78,
0.78 / 1.79, 0.78 / 1.79).

Every run: no client error, no `proxy_write_dropped`, no `proxy_write_held`; the replicas'
sequence number trails the master's by 3-8 (in flight 0-8) except one `proxy-concurrency 8` run
at 13x (lag and in-flight 521 in one sample).

## Reading

- `thread-pool-size`: no difference at any load, with persistent or short-lived connections.
  The pool bounds idle objects only; 5 is enough. Kept.
- `mutex-slot`: no difference (the key space of 250k over 64 slots does not contend at these
  rates: the lock is held for one RocksDB get/put). Kept at 64; a larger table costs memory
  and a slower flush-all/dump for nothing measured.
- `proxy-concurrency`: more threads per destination is **worse**: +7% CPU at 5x, 2.5-3.5x the
  threads, and at 13x a reproducible ~1 s stall (max 1011 / 1059 ms, in both runs; the cause was not
  isolated, the extra forwarding threads started under load are the suspect). 1 was not worse than 2 on this loopback pair (a real
  network with a slow replica may want more, so 2 stays; it is settable). Kept.

Limits: loopback (no network latency to the replicas), one host shared with the load
generator, 250k keys. A cluster with a slow replica or a high-latency link is the case where a
larger `proxy-concurrency` could help: set it from the CR and restart.

## Supported maxima

The CRD bounds each field (`format: int32`, `minimum: 1`, `maximum`), and flared refuses a value
outside the same range when it comes from the ini (`src/lib/option_limits.h`): at start it prints
the reason and exits; on a reload it logs `out of range`, keeps the current value (the two
start-only options are only named, the next start would refuse them). Budget: no single setting
may take more than about 1% of a 6 GiB pod (~60 MiB) or more than 2048 pids.

Cost per unit, measured (x86-64 glibc, 128 KB thread stack as flared's default; a synthetic
program, the flared figures are those of the table above):

| option | unit cost | measured | maximum | at the maximum |
|---|---|---|---|---|
| `mutex-slot` | one `pthread_rwlock_t` = 56 B, allocated and initialised in the storage ctor (`new pthread_rwlock_t[n]`, all pages touched) | 64: 0.1 MiB; 65536: 3.6 MiB; 1048576: 56.1 MiB, init 27 ms, lock-all/unlock-all (flush, dump) 13 ms; 4194304: 224 MiB; 16777216: 896 MiB, 415 ms | **1048576** (2^20) | 56 MiB = 0.9% of 6 GiB; the old 1024 is 1/1024 of it. A value near int32's maximum (2.1e9 x 56 B = 120 GB) would fail the pod at start. Nothing measured gains from more than 1024. |
| `proxy-concurrency` | one thread + one connection per destination node (stack 128 KB virtual, ~8.4 KiB resident at idle, plus the kernel's task and the socket); flared: 13 threads at the default, 25 at 4, 65 at 8 (5x load, 2 destinations) | 8 was worse than 2: +7% CPU, 65 threads against 18, a ~1 s stall at 13x | **16** | 16 per destination x 50 destination nodes = 800 threads (~20 MiB resident, 800 sockets). 8 is the largest value measured, and it was not better. |
| `thread-pool-size` | one idle thread object (a blocked pthread: ~8.4 KiB resident, 128 KB virtual, the kernel task); two pools | 16 idle threads 0.3 MiB; 1024: 8.5 MiB; 4096: 33.5 MiB, created in 65 ms | **1024** | 2 pools x 1024 = 2048 idle threads: ~17 MiB resident (about 50 MiB with the kernel's task and stack), 2048 pids, 256 MiB virtual. max-connection defaults to 128; more idle objects than connections ever held is not used. |

## Safety-evidence

`thread-pool-size`, `proxy-concurrency`, `mutex-slot` are rendered into extra.conf by
`RocksdbConfigSpec.entries` (prefix-free proofs in `ExtraConfProofs.lean`). The operator's
extra.conf rewrite already SIGHUPs; only `thread-pool-size` is applied by it, the other two wait
for a restart (stated in the CRD descriptions).
