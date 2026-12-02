# active_record-async_connection_pool: design

Status: draft for review, 2026-12-02. Target: ActiveRecord 8.1 (studied against 8.1.4.1), Ruby 4.0.

## Intent

Make ActiveRecord usable under fiber servers (Falcon) and fiber job runners (a companion gem,
`good_job-async_executor`, designed separately) without the database connection count tracking the number of
concurrent fibers.

Today, with `config.active_support.isolation_level = :fiber`, every fiber gets its own lease in the connection pool
(`ConnectionPool#connection_lease` keys leases by `IsolatedExecutionState.context`). Once any code takes a sticky lease
(`lease_connection`, or the soft-deprecated `.connection`, both called widely by Rails and gems), the fiber holds that
connection until the executor releases it at the end of the request or job. A fiber parked on an HTTP call, a stream
or a sleep keeps its connection. So concurrency is capped by the pool size, and the pool size is capped by what the
database will accept.

Two workloads must both work:

- **Long-lived, mostly idle fibers**: MCP streams, SSE, websockets. These may sit for minutes and should hold no
  database connection while idle.
- **High-throughput short requests and I/O-bound jobs**: thousands of concurrent fibers sharing a small number of
  database connections.

## Goals

- A fiber holds a real database connection only while it is running a statement, holding an open transaction, or
  explicitly pinned. Otherwise the connection is back in a shared pool.
- Works for any Rails app on a supported adapter, not only the apps that first adopt it. How a given app is configured
  today is not a constraint.
- Adapters: PostgreSQL (`pg`) and SQLite (`sqlite3`) are required. MySQL (`trilogy`, `mysql2`) is a nice-to-have.
- Adding an adapter means writing a handler for that adapter; nothing else in the gem changes.
- Waiting for a connection yields to the fiber scheduler instead of blocking the thread.
- Still correct under threads (Puma, `load_async`'s thread pool, GoodJob's thread executor), so an app can mix fibers
  and threads in one process.

## Non-goals

- Replacing PgBouncer for cross-process multiplexing. This pools within one process.
- Changing ActiveRecord's public API. Apps keep calling `lease_connection`, `with_connection`, `transaction`, etc.
- Making blocking database drivers non-blocking. A driver that blocks the thread (see MySQL below) still blocks the
  reactor while a query runs; the gem only stops idle fibers from holding connections.

## Anti-goals (failure even if it "works")

- **Silent session-state loss.** A statement that relies on session state (`SET`, session advisory locks, `LISTEN`,
  temp tables, prepared statements) running on a different physical connection than the one that holds that state.
  Wrong answers without an error are the worst possible outcome. When the gem cannot guarantee continuity it must pin
  or raise, never guess.
- **Cross-fiber interleaving on one physical connection.** Two fibers must never have statements in flight on the
  same raw connection.
- **State bleeding between fibers through the adapter object.** The adapter object a fiber holds must never be handed
  to another fiber while the first still references it.

## Approaches considered

1. **Pool raw connections underneath per-fiber adapters (chosen).** Each fiber gets its own `AbstractAdapter`
   instance, which is cheap and never shared. A second, bounded pool holds the physical driver connections
   (`PG::Connection`, `SQLite3::Database`, `Trilogy`). An adapter attaches a raw connection when it needs one and
   detaches it when its transaction ends or when a statement outside a transaction completes. In effect: PgBouncer's
   transaction mode, in-process. Chosen because the adapter objects that user code and Rails internals hold references
   to never change hands; only the raw connection moves, at points the gem controls.
2. **Return a proxy from `lease_connection`.** The proxy checks out a real adapter per call and holds it across a
   transaction. Rejected: the adapter's surface (transaction manager, query cache, schema cache, identity checks,
   per-adapter state) is large and grows each release. Every missed method is a place fiber state can leak.
3. **External PgBouncer plus a very large ActiveRecord pool.** Possible today without code. Rejected: still one socket
   per fiber, PostgreSQL only, silently loses session state, and adds infrastructure.

## Design (as decided)

### Two pools

- **Adapter pool**: ActiveRecord's existing `ConnectionPool`. Its `max_connections` (formerly `pool`) becomes the
  number of adapter objects, i.e. how many fibers can hold a lease at once. It can be large (thousands), because an
  unattached adapter holds no socket or file handle.
- **Raw pool**: new, one per `ConnectionPool` (so per database config, role and shard). Bounded by a new
  database.yml key. It owns creating, configuring, health-checking, aging and closing physical connections.

### Attach and detach

- **Attach** happens where an adapter needs the raw connection: in `with_raw_connection` (every statement in Rails 7.1+
  goes through it) and in the public `raw_connection` accessor.
- **Detach** happens when the adapter is attached and none of these hold:
  - a materialized transaction is open (`transaction_manager` has a materialized, open transaction),
  - the adapter is pinned (see below),
  - a statement is in flight.
  Lazy, unmaterialized transactions don't need a raw connection; attaching happens at materialization, which already
  runs inside `with_raw_connection`.
- Detach returns the raw connection to the raw pool only if it is clean: the transaction status is idle, no pin was
  leaked, and no session state was detected (see Session-state detection). A raw connection in an unknown state is
  closed, not reused.

### Pinning

Some operations leave state in the database session that later statements depend on. The adapter must stay attached
to the same raw connection until that state is cleared.

- **Explicit API**: `pool.pin { ... }` / `connection.pin { ... }` keeps the current raw connection attached for the
  block. This is the documented answer for session `SET`, `LISTEN`, temp tables and similar.
- **Automatic pins**, applied by the gem for things ActiveRecord itself does:
  - Session advisory locks taken through the adapter helpers (`get_advisory_lock` / `release_advisory_lock`, used by
    migrations): pinned from acquire until the matching release.
  - Calls to the public `raw_connection` accessor: pinned until the lease is released, since the caller can do
    anything with the handle.
  - `ConnectionPool#pin_connection!` (used by tests and system tests): treated as a pin.
  - SQLite `disable_referential_integrity` (runs `PRAGMA foreign_keys = OFF` / `PRAGMA defer_foreign_keys = ON`
    outside a transaction, then yields; fixture loading uses it): pinned for its block. *(Claude's call.)*
- **Rails' own session setters** (PostgreSQL `schema_search_path=`, `client_min_messages=`, `session_auth=`, and
  their equivalents in other adapters): the adapter records the desired value; on attach, the handler compares it with
  the raw connection's current value (tracked per raw connection) and issues the `SET` only when they differ. These
  never pin and never trigger the detector. This is how apartment-style per-request `search_path` switching keeps
  working. *(Claude's call.)*

### Session-state detection

Session state can be created inside a transaction as well as outside it: in PostgreSQL a plain `SET`, `LISTEN`,
`CREATE TEMP TABLE` (without `ON COMMIT DROP`), `pg_advisory_lock` / `pg_try_advisory_lock`, and `PREPARE` all survive
`COMMIT`. A connection carrying such state still reports an idle transaction status, so the transaction-status clean
check alone would return it to the raw pool and hand the state to the next fiber. Detection therefore runs on every
statement, inside or outside a transaction, whenever the adapter is not already pinned.

- **What is detected**: per handler. For PostgreSQL at least `SET`/`SET SESSION` (not `SET LOCAL`), `RESET`,
  `set_config(..., false)`, `LISTEN`, `CREATE TEMP`/`TEMPORARY TABLE` without `ON COMMIT DROP`, session-level advisory
  lock functions (`pg_advisory_lock`, `pg_try_advisory_lock`, shared variants), `PREPARE`, `DECLARE ... WITH HOLD`.
  For SQLite, `PRAGMA` statements other than read-only ones, `ATTACH`, `CREATE TEMP`. For MySQL, `SET` (session),
  `GET_LOCK`, `CREATE TEMPORARY TABLE`, `PREPARE`.
- **Not detected, by design**: transaction-scoped forms that end at `COMMIT`/`ROLLBACK` (`SET LOCAL`,
  `pg_advisory_xact_lock`, `ON COMMIT DROP`), and the Rails setters above.
- **On detection, behavior is configurable** with `session_state: :pin | :raise` (database.yml key, overridable
  globally):
  - `:pin` (default, *Claude's call*): the adapter is pinned to its current raw connection for the rest of the lease,
    i.e. until the fiber's request or job releases its connection. An `ActiveSupport::Notifications` event and a
    log warning name the statement and its caller, so it can be found and wrapped in an explicit `pin` or removed.
    Apps and gems work unchanged; the cost is that the fiber holds a connection the way it does today.
  - `:raise`: raises `ActiveRecord::AsyncConnectionPool::UnpinnedSessionStateError` naming the statement and `pin`,
    before the statement is sent.
  - Default is `:pin` so adopting the gem never breaks a working app; `:raise` is for apps that want to guarantee
    no fiber holds a connection without asking.
- **Tainting** *(Claude's call, added while planning)*: detection also runs inside pins, explicit or automatic, but
  there it only marks the raw connection as tainted, with no event and no raise. When the last pin ends, a tainted raw
  connection is reset through the handler (PostgreSQL: `DISCARD ALL` and reconfigure) before going back to the pool.
  If the handler can't reset, it is closed. Without this, a `SET` inside `pin { }`, or GoodJob's advisory lock, would
  leak to the next fiber once the pin ended. Statements Rails itself issues and undoes (`configure_connection`, the
  session setters above, SQLite's `disable_referential_integrity`) are not checked at all.
- **Detection is best effort.** Session state created by functions, procedures or triggers can't be seen from SQL
  text. For that, `reset_on_checkin: true` (off by default, *Claude's call*) runs the handler's reset when a raw
  connection returns to the pool: PostgreSQL `DISCARD ALL`, then re-running `configure_connection` (encoding,
  `variables:`, `intervalstyle`, timezone, search path). It costs a round trip on every detach, which is why it is off.

### GoodJob's advisory locks

GoodJob's `:advisory` lock strategy does **not** use the adapter helpers. In good_job 4.x it takes the lock with
`pg_try_advisory_lock(...)` inside the `WHERE` of its dequeue query and releases with `pg_advisory_unlock` and
`pg_advisory_unlock_all()`. Under `session_state: :pin` the detector pins on the dequeue query, which is correct. Under
`:raise` the dequeue raises. The companion gem `good_job-async_executor` therefore wraps each job's dequeue-to-release
span in an explicit `pin` whenever the lock strategy holds a session lock, so GoodJob works under either setting. This
gem's contract to the companion is the public `pin { }` API; nothing GoodJob-specific lives here.

### Per-session state that must move with the raw connection

Today the adapter caches state that really lives in the database session. With raw connections moving between
adapters, that state must be kept per raw connection. Found so far (8.1.4.1):

- **Prepared statements (PostgreSQL)**: `@statements` is a per-adapter `StatementPool` that names statements `a1`,
  `a2`, ... from a per-adapter counter. Two adapters sharing a raw connection would collide on names and believe
  statements exist that don't. The statement pool must be keyed by raw connection. `StatementPool#dealloc` reaches
  into `@raw_connection` directly and must target the right one.
- **Notice receiver (PostgreSQL)**: `configure_connection` installs a notice receiver closure that appends to the
  configuring adapter's `@notice_receiver_sql_warnings`. Warnings would be delivered to the wrong adapter. The receiver
  must route to whichever adapter is currently attached.
- **`@schema_search_path` (PostgreSQL)**: `schema_search_path=` skips the `SET` if the adapter's cached value matches.
  The cache must be per raw connection, or the setter must always run.
- **Type maps and encoders (PostgreSQL)**: `add_pg_encoders`, `add_pg_decoders` and
  `update_typemap_for_default_timezone` set type maps on the `PG::Connection`. They must run once per raw connection
  at configure time and again when the adapter's `default_timezone` differs from the one the raw connection was
  configured with.
- **`@previous_read_uncommitted` (SQLite)**: saved and restored around `read_uncommitted` transactions; the same
  per-raw-connection treatment.
- **`@affected_rows_before_warnings` (mysql2)**: read right after a statement; must be captured before detach.
- **Adapter bookkeeping**: `@verified`, `@last_activity`, `@raw_connection_dirty` and `@connected_since` describe the
  physical connection, so they move to the raw pool entry.

The builder must audit each supported adapter for more of these; there is no exhaustive list in Rails.

### Direct `@raw_connection` access

Outside `with_raw_connection`, the adapters read `@raw_connection` directly in about 75 places in 8.1.4.1. Nearly all
are lifecycle methods: `connect`, `reconnect`, `reset!`, `disconnect!`, `discard!`, `active?`, `connected?`,
`configure_connection`, type-map setup. The gem overrides these lifecycle methods so they act on the raw pool, or on
the attached raw connection. A detached adapter reports `connected?` as true (it can attach at any time) and
`active?` as the raw pool's health. Every remaining direct access must be shown to run only while attached (for
example `cancel_any_running_query`, which runs during rollback) or be overridden.

Deviation (as built): a detached adapter's `active?` (and `verify!`) returns true, like `connected?`, rather than
reporting the raw pool's health. A detached adapter holds no connection to be inactive, and pinging an idle raw
connection from `active?` would take one from the pool for every caller (ActiveRecord's reaper and checkout checks among
them); the raw pool's own health is kept by `keepalive` checks on idle raw connections and by the retry on attach.

### Waiting for a connection

- The raw pool's wait queue must yield to the fiber scheduler and wake waiters in FIFO order.
- ActiveRecord's own `ConnectionPool::Queue` favors waiters by `Thread.current` (`BiasedConditionVariable`). Under
  fibers all waiters share a thread, so that favoring is wrong. Waits for the adapter pool should hardly ever happen
  with a large adapter pool, but if the gem keeps using that queue, its fairness under fibers needs verifying or
  replacing.
- `checkout_timeout` applies to both pools. Raw-pool timeouts raise ActiveRecord's existing
  `ConnectionTimeoutError`, with a message that says which pool ran out.

### Pool maintenance

- Rails 8.1's `keepalive`, `max_age`, `idle_timeout` and `min_connections` describe physical connections. The gem
  applies them to the raw pool. The adapter pool keeps ActiveRecord's own reaping of dead owners.
- The reaper runs on its own thread today. Raw-pool maintenance must be safe whether the app runs under a reactor or
  not.
- Fork safety: raw connections must be discarded in the child after fork, matching ActiveRecord's existing
  `discard!` behavior.

### Adapter handlers

One handler per adapter class captures what differs between drivers: building and configuring a raw connection,
health checking, the per-session state listed above, and how to tell whether a raw connection is clean (transaction
status idle, no pending results). The core supplies attach, detach, pinning, the raw pool and waiting.

Handlers are looked up by adapter class with inheritance (`is_a?`), so subclasses such as PostGIS get the
PostgreSQL handler. A handler can declare subclasses it does not cover; the PostgreSQL handler excludes the
CockroachDB adapter, whose session and transaction semantics differ. An adapter whose nearest handler excludes it, or
that has no handler, refuses to enable the raw pool at boot with an error naming the adapter class. *(Claude's call.)*

- **PostgreSQL**: required. `pg` 1.5+ waits on sockets through the fiber scheduler, so queries yield. Transaction
  status (`PG::Connection#transaction_status`) gives a reliable "is this clean" check.
- **SQLite**: required.
  - `sqlite3` runs in-process; a query blocks the thread for its duration. The win is only that idle fibers hold no
    connection.
  - `:memory:` databases (and `file::memory:` URIs without shared cache) are a separate database per connection.
    Multiplexing would let a fiber see a different database from one statement to the next. For these, the raw pool
    is fixed at one connection, so every fiber sees the same database. **Builder's call (flagged):** fixed at one
    rather than refusing to start, because it is never wrong, only serialized.
  - Write locking is unchanged: `busy_timeout` and `BEGIN IMMEDIATE` behave as today.
- **MySQL**: nice-to-have, and the same handler shape.
  - `trilogy`: needs checking whether its socket waits go through the fiber scheduler. If they do, it gets the same
    benefit as `pg`.
  - `mysql2`: makes blocking C calls, so queries block the reactor no matter what. Pooling still frees idle fibers'
    connections, but the docs must say that queries don't yield.
  - Session state to audit: `@affected_rows_before_warnings`, `SET` variables from `variables:` in database.yml (set
    at configure time, so safe), and `GET_LOCK` advisory locks (pin).

### Configuration

- Opt-in per database config. Without it, the pool behaves exactly as ActiveRecord does today.
- New database.yml keys (names are the builder's call; suggested): `raw_pool: true`, `max_raw_connections: N`,
  `session_state: pin|raise` (decided: must exist and be configurable), `reset_on_checkin: false`.
  When on, `max_connections` sizes the adapter pool, and its default should be raised and documented.
- The gem requires `isolation_level = :fiber` only to be useful under fibers, not to be correct. Under `:thread` it
  still works: threads share raw connections the same way.

### Observability

- `ActiveSupport::Notifications` events for attach, detach, pin start and end, and raw-pool wait (with wait time).
- `pool.stat` gains raw-pool fields: size, busy, idle, waiting, pinned.

## Constraints

- Ships as a gem that prepends modules onto ActiveRecord classes. It does not fork Rails.
- It depends on ActiveRecord internals (`with_raw_connection`, lifecycle methods, `StatementPool`, the transaction
  manager). CI must run the full ActiveRecord adapter test suites for each supported adapter with the gem loaded,
  across the supported Rails versions. Those suites are the primary safety net.
- Supported Rails range: 8.1 and up at first. Supporting older versions is the builder's call, driven by how much the
  internals differ.
- Style follows the user's other `active_record-*` gems (RSpec, RuboCop config, layout).

## Left to the builder

- Exact module layout, class names and config key names.
- Whether the raw pool reuses pieces of `ConnectionPool` (for example its `Queue`) or is written fresh.
- The complete audit of per-session adapter state and direct `@raw_connection` access per adapter, per supported
  Rails version.
- Whether `trilogy` yields to the fiber scheduler, and so how far MySQL support goes in the first release.
- A Falcon-based integration test: N fibers well above `max_raw_connections`, each doing query, then sleep or HTTP,
  then query. It should show that no fiber waits on the raw pool while others are idle, and that session state never
  crosses fibers.
