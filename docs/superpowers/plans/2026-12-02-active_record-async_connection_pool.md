# active_record-async_connection_pool Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or
> superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** A gem that lets fibers share a small pool of physical database connections by moving raw driver connections
between per-fiber ActiveRecord adapters, attaching only for a statement, an open transaction, or a pin.

**Architecture:** ActiveRecord's `ConnectionPool` keeps handing out adapter objects (one per lease, never shared).
A new `RawPool` per `ConnectionPool` holds the physical connections. A module prepended to each concrete adapter
attaches a raw connection in `with_raw_connection` and detaches it when no transaction, pin or statement needs it.
Per-adapter `Handler` classes hold everything driver-specific: per-session state, cleanliness, reset and
session-state detection.

**Tech Stack:** Ruby >= 3.3, activerecord >= 8.1, pg, sqlite3, async (test only), RSpec, RuboCop, Tapioca (inline
RBS signatures, as in the sibling gems).

**Spec:** `docs/superpowers/specs/2026-12-02-active_record-async_connection_pool-design.md`

## Global Constraints

- Gem name `active_record-async_connection_pool`, namespace `ActiveRecord::AsyncConnectionPool`.
- `required_ruby_version >= 3.3`, `add_dependency 'activerecord', '>= 8.1'`. No runtime dependency on `async`.
- Layout, `.rubocop.yml`, `bin/`, CI shape, gemspec metadata and `# typed: true` + inline `#:` RBS signature style
  are copied from `~/Projects/active_record-atomic_counter`.
- Opt-in per database config: with `raw_pool` absent or false, behavior is identical to stock ActiveRecord.
- database.yml keys: `raw_pool` (bool), `max_raw_connections` (Integer, default 5), `session_state` (`pin` | `raise`,
  default from `ActiveRecord::AsyncConnectionPool.session_state`, which defaults to `:pin`), `reset_on_checkin`
  (bool, default from `ActiveRecord::AsyncConnectionPool.reset_on_checkin`, which defaults to `false`).
- When `raw_pool` is on and neither `max_connections` nor `pool` is given, the adapter pool size is `1024`.
- Raw-pool checkout timeouts raise `ActiveRecord::ConnectionTimeoutError` whose message contains `raw connection`.
- Notification names end in `.active_record_async_connection_pool`: `attach`, `detach`, `pin`, `wait`,
  `session_state`.
- Two fibers must never have statements in flight on one raw connection; a raw connection whose state is unknown is
  closed, never reused.
- Commit messages: one line, at most 50 characters, no trailers (user's global rule; overrides any default
  attribution).
- Specs that exercise multiplexing must not use transactional fixtures (`pin_connection!` pins and hides detach).

## Review Focus

1. A fiber stopped (`Async::Stop`, timeout) mid-statement while attached: the raw connection must be closed, not
   returned. Test in Task 6.
2. A connection error during a statement with `allow_retry`, triggering `reconnect!` while attached: the dead raw
   connection is removed from the raw pool and the replacement is the one returned. Test in Task 4.
3. An exception inside `transaction` that rolls back: detach happens after the `ROLLBACK`, never before. Test in
   Task 4.
4. Multi-statement SQL and SQL that only mentions a keyword (`SELECT 'SET x = 1'`, `-- LISTEN` comment): no false
   positive, and `SELECT 1; SET x = 1` is caught. Test in Task 5.
5. `fork` after raw connections exist: the child discards inherited raw connections without closing the parent's
   sockets. Test in Task 3.

---

### Task 1: Gem skeleton, configuration and spec harness

**Files:**
- Create: gem skeleton mirroring `~/Projects/active_record-atomic_counter` (`Gemfile`, gemspec, `.rubocop.yml`,
  `.rspec`, `bin/*`, `Rakefile`, `MIT-LICENSE`, `.github/workflows/ci.yml` with SQLite and PostgreSQL jobs,
  `spec/dummy/**` with no models besides `ApplicationRecord` and a `Widget(name:string)` table)
- Create: `lib/active_record/async_connection_pool.rb`, `lib/active_record/async_connection_pool/version.rb`,
  `lib/active_record/async_connection_pool/errors.rb`, `lib/active_record/async_connection_pool/database_options.rb`
- Test: `spec/active_record/async_connection_pool/database_options_spec.rb`

**Interfaces:**
- Produces:
  - `ActiveRecord::AsyncConnectionPool.session_state` / `.session_state=` (`:pin | :raise`)
  - `.reset_on_checkin` / `.reset_on_checkin=` (bool)
  - `Error < ActiveRecord::ActiveRecordError`, `UnsupportedAdapterError < Error`,
    `UnpinnedSessionStateError < Error`
  - `DatabaseOptions.new(db_config)`, with `#enabled? -> bool`, `#max_raw_connections -> Integer`,
    `#session_state -> Symbol`, `#reset_on_checkin? -> bool`, `#adapter_pool_size -> Integer?` (1024 when enabled and
    unset, else nil, meaning leave ActiveRecord's value)

- [ ] **Step 1: `git init`, commit the existing spec and plan docs**

```bash
git init && git add docs && git commit -m "Add design and implementation plan"
```

- [ ] **Step 2: Write the failing spec** `database_options_spec.rb`, building `ActiveRecord::DatabaseConfigurations::HashConfig`s:
  - `raw_pool` absent → `enabled?` false, `adapter_pool_size` nil
  - `raw_pool: true` → `max_raw_connections == 5`, `session_state == :pin`, `reset_on_checkin? == false`,
    `adapter_pool_size == 1024`
  - `raw_pool: true, max_connections: 50` → `adapter_pool_size` nil
  - `session_state: 'raise'` → `:raise`; `session_state: 'bogus'` → raises `ArgumentError` naming `session_state`
  - global `session_state = :raise` with no key → `:raise`; key `pin` overrides it

- [ ] **Step 3: Run `bin/rspec spec/active_record/async_connection_pool/database_options_spec.rb`.** Expected: FAIL,
  uninitialized constant.

- [ ] **Step 4: Implement the skeleton and `DatabaseOptions`.** The entry file requires `active_record` and the gem
  files, and defines the two global accessors. It installs nothing yet.

- [ ] **Step 5: Run the spec and `bin/rubocop`.** Expected: PASS, no offenses.

- [ ] **Step 6: Commit** `git commit -m "Add gem skeleton and database options"`

### Task 2: RawPool

**Files:**
- Create: `lib/active_record/async_connection_pool/raw_entry.rb`, `lib/active_record/async_connection_pool/raw_pool.rb`
- Test: `spec/active_record/async_connection_pool/raw_pool_spec.rb` (no database; uses a fake handler and `Object.new`
  raw connections)

**Interfaces:**
- Consumes: `Handler` duck type: `#close(raw)`, `#healthy?(raw) -> bool` (fake in this task, real in Task 3)
- Produces:
  - `RawEntry`
    - `#raw` (driver connection)
    - `#owner` (adapter or nil)
    - `#created_at`, `#last_used_at` (monotonic Float)
    - `#tainted` / `#taint!`
    - `#pinned` (bool, set by the adapter)
    - `#state -> Hash` (handler scratch space: statement pool, applied session settings, configured timezone)
  - `RawPool.new(handler:, size:, checkout_timeout:)`
  - `#checkout(timeout = checkout_timeout) { -> raw } -> RawEntry`: returns an idle entry, or, below `size`, yields to
    build a new raw connection and wraps it. When neither is possible it waits FIFO. On timeout it raises
    `ActiveRecord::ConnectionTimeoutError` with `raw connection` in the message. Each wait is instrumented as `wait`
    with payload `{ wait_time: }`.
  - `#checkin(entry)`: makes the entry idle, or hands it straight to the first waiter.
  - `#remove(entry)`: closes via the handler and frees the slot for a waiter.
  - `#maintain(idle_timeout:, max_age:, keepalive:)`: closes idle entries past `idle_timeout`, retires idle entries
    older than `max_age`, and checks `healthy?` on idle entries unused for longer than `keepalive`.
  - `#discard!`: drops every entry without calling `close`, for use after fork.
  - `#stat -> { size:, busy:, idle:, waiting:, pinned: }`

- [ ] **Step 1: Write failing specs:**
  - `checkout yields once per new connection up to size`
  - `checkin then checkout reuses the entry without yielding`
  - `third checkout on size 2 waits and receives the first checked-in entry` (threads)
  - `waiters are served FIFO`: three waiting fibers under `Async`, receiving entries in arrival order
  - `waiting yields to the fiber scheduler`: inside `Async`, a fiber blocked in `checkout` doesn't stop a sibling
    fiber from completing a `sleep 0.01` loop
  - `timeout raises ActiveRecord::ConnectionTimeoutError` with message matching `/raw connection/`
  - `remove frees a slot for a waiter`
  - `maintain closes idle entries past idle_timeout and leaves busy ones`
  - `stat` reports exact counts across the above
  - `discard! never calls handler.close`

- [ ] **Step 2: Run the specs.** Expected: FAIL.

- [ ] **Step 3: Implement it.** Use a `Thread::Mutex` for state, plus one `Thread::Queue` per waiter popped with
  `timeout:`. Both yield to the fiber scheduler on Ruby >= 3.2 and are thread-safe, so the pool serves reactor fibers,
  Puma threads and ActiveRecord's reaper thread alike. Don't reuse ActiveRecord's `ConnectionPool::Queue`: its
  `BiasedConditionVariable` favors waiters by `Thread.current`.

- [ ] **Step 4: Run the specs.** Expected: PASS.

- [ ] **Step 5: Commit** `git commit -m "Add raw connection pool"`

### Task 3: Handler registry, attach/detach core and pool wiring (SQLite file DB)

**Files:**
- Create: `lib/active_record/async_connection_pool/handler.rb` (base class and registry),
  `lib/active_record/async_connection_pool/handlers/sqlite3.rb` (minimal: `close`, `healthy?`, `clean?`; Task 7 fills
  in the rest), `lib/active_record/async_connection_pool/adapter_extension.rb`,
  `lib/active_record/async_connection_pool/pool_extension.rb`
- Modify: `lib/active_record/async_connection_pool.rb` (installation via load hooks)
- Test: `spec/active_record/async_connection_pool/handler_spec.rb`,
  `spec/active_record/async_connection_pool/attach_detach_spec.rb`, `spec/active_record/async_connection_pool/fork_spec.rb`

**Interfaces:**
- Consumes: `DatabaseOptions` (Task 1), `RawPool` / `RawEntry` (Task 2)
- Produces:
  - **`Handler` registry**
    - `Handler.register(adapter_class_name, handler_class, load_hook:, excludes: [])`: registers the handler and,
      from `ActiveSupport.on_load(load_hook)`, prepends `AdapterExtension` to the adapter class.
    - `Handler.for(adapter_class) -> Class`: nearest registered ancestor by `is_a?`/`<=`. Raises
      `UnsupportedAdapterError` naming the adapter class when nothing matches or the match excludes it.
  - **`Handler` instance**, `Handler#initialize(db_config, options)`. Base defaults in brackets:
    - `max_raw_connections(requested) -> Integer` [requested]
    - `adopt(adapter, entry)` [no-op]
    - `release(adapter, entry)` [no-op]
    - `clean?(entry) -> bool` [true]
    - `reset(adapter, entry) -> bool` [false]
    - `close(raw)`, `healthy?(raw) -> bool` (abstract)
    - `session_state_statement?(sql) -> bool` [false]
  - **`AdapterExtension`, public**
    - `#attached? -> bool`
    - `#pin { }` (instrumented as `pin` with payload `{ reason: :explicit }`)
    - `#pinned? -> bool`
  - **`AdapterExtension`, nodoc**
    - `#async_raw_pool -> RawPool?`: nil means the extension is inert.
    - `#detach!`
    - `#lease_pin!(reason)`
    - `#release_lease_pins!`
    - `#without_session_state_detection { }`: Task 5 fills in the detection itself.
  - **`PoolExtension`** (prepended to `ConnectionAdapters::ConnectionPool`)
    - `#raw_pool -> RawPool?`
    - `#pin { |conn| }`: `with_connection` plus `conn.pin`
    - `checkin` calls `release_lease_pins!` and `detach!` before `super`.
    - `stat` merges `raw: raw_pool.stat`.
    - `discard!` and `disconnect!` reach the raw pool.
    - `reap` / `flush` / `keep_alive` / `retire_old_connections` also call `raw_pool.maintain` with the pool's
      `idle_timeout`, `max_age` and `keepalive`.
    - `pin_connection!` / `unpin_connection!` take and release a lease pin with reason `:pin_connection`.
    - The adapter pool size comes from `DatabaseOptions#adapter_pool_size` when non-nil.

- [ ] **Step 1: Write failing `handler_spec.rb`:**
  - Subclass resolution: a dummy `Class.new(SQLite3Adapter)` resolves to the SQLite3 handler.
  - Exclusion: registering with `excludes: [that subclass]` raises `UnsupportedAdapterError` whose message includes
    the subclass name.
  - An unregistered adapter class raises.

- [ ] **Step 2: Write failing `attach_detach_spec.rb`** against a SQLite *file* database with `raw_pool: true`,
  `max_raw_connections: 1`, and transactional fixtures off:
  - `two leased adapters run queries alternately on one raw connection`: two threads each `lease_connection` and run
    `SELECT 1` in turns. The raw pool stats show `size == 1`, and the adapters are distinct objects.
  - `adapter is detached after a statement outside a transaction`: `attached?` is false and `raw_pool.stat[:idle] == 1`.
  - `adapter stays attached for a materialized transaction`: attached inside after the first query, and a second
    thread's checkout times out until the transaction commits.
  - `lazy transaction does not attach until first statement`
  - `rollback detaches after ROLLBACK` (Review Focus 3): raise inside `transaction`, and assert that the SQL log shows
    `rollback transaction` before the `detach` event.
  - `raw_connection accessor pins until the lease is released`
  - `pin keeps the same raw connection across statements and releases after the block`
  - `pin_connection! pins until unpin_connection!`
  - `connected? is true while detached`
  - `disconnect! while attached removes the raw connection from the raw pool`
  - `reconnect during allow_retry replaces the raw entry` (Review Focus 2): close the attached raw connection
    underneath the adapter, then run a retryable query. `raw_pool.stat[:size] == 1` and the old entry is gone.
  - `stat includes raw counts`
  - `raw_pool absent leaves stock behavior`: `connection_pool.raw_pool` is nil.

- [ ] **Step 3: Write failing `fork_spec.rb`** (Review Focus 5):
  - After a query, `Process.fork`. In the child, `connection_pool.discard!` and assert `raw_pool.stat[:size] == 0`.
  - The parent's next query succeeds on its existing raw connection.

- [ ] **Step 4: Run the three specs.** Expected: FAIL.

- [ ] **Step 5: Implement.**
  - `AdapterExtension#with_raw_connection` keeps a depth counter. On first entry while detached it calls
    `raw_pool.checkout { connect-and-configure through the adapter's own reconnect path }`, sets `@raw_connection`,
    the entry's `owner`, and `@verified`/`@last_activity` from the entry, then calls `handler.adopt`.
  - On exit at depth 0 it calls `detach!` if no materialized transaction is open (`transaction_open?` plus the current
    transaction's `materialized?`) and nothing is pinned.
  - `detach!` calls `handler.release`. If the entry is tainted or `reset_on_checkin?`, it calls `handler.reset`, which
    closes the entry when it returns false. It closes the entry if `!handler.clean?`, otherwise checks it in. Then it
    nils `@raw_connection`.
  - Lifecycle overrides:
    - `connected?`, `active?` and `verify!` short-circuit to true while detached.
    - `disconnect!` and `discard!` act on the attached entry only.
    - `reconnect!` while attached removes the old entry and builds a replacement through `checkout`.
  - Every override defers to `super` when `async_raw_pool` is nil.

- [ ] **Step 6: Run the specs, then the whole suite.** Expected: PASS.

- [ ] **Step 7: Commit** `git commit -m "Attach raw connections per statement"`

### Task 4: Retry, failure and transaction edge cases

**Files:**
- Modify: `lib/active_record/async_connection_pool/adapter_extension.rb`
- Test: `spec/active_record/async_connection_pool/failure_spec.rb`

**Interfaces:**
- Consumes: Task 3 extension.

- [ ] **Step 1: Write failing specs (SQLite file DB, `max_raw_connections: 1`):**
  - `exception raised by the driver mid-statement outside a transaction closes or returns the entry per clean?`: with
    a handler stub whose `clean?` returns false, `raw_pool.stat[:size] == 0` afterwards.
  - `nested transactions detach only after the outermost commit`
  - `requires_new savepoint rollback keeps the connection attached`
  - `exception in after_commit callback still leaves the adapter detached`
  - `with_connection non-sticky lease releases both adapter and raw on block exit`

- [ ] **Step 2: Run them.** Expected: FAIL where the Task 3 code mishandles the case. Any that already pass stay as
  regression tests.

- [ ] **Step 3: Fix detach.** The rule: on an exception, detach only after the transaction manager has finished
  rolling back.

- [ ] **Step 4: Run the full suite.** Expected: PASS.

- [ ] **Step 5: Commit** `git commit -m "Harden detach on errors and rollbacks"`

### Task 5: Session-state detection, policy and tainting

**Files:**
- Create: `lib/active_record/async_connection_pool/session_state.rb`
- Modify: `adapter_extension.rb` (hooks `perform_query`), `handler.rb`
- Test: `spec/active_record/async_connection_pool/session_state_spec.rb` (pure splitter tests plus SQLite behavior)

**Interfaces:**
- Consumes: `Handler#session_state_statement?`, `RawEntry#taint!`, `#lease_pin!`
- Produces:
  - `SessionState.statements(sql) -> Array[String]`: splits on `;` outside single quotes, double quotes,
    dollar-quoted strings and comments, and strips leading comments and whitespace from each part.
  - `SessionState.matches?(sql, patterns) -> bool`: true when any statement starts with one of the patterns
    (case-insensitive, anchored). Handlers build `session_state_statement?` from this.
  - Adapter behavior: `perform_query` runs detection unless inside `without_session_state_detection`.
    - Pinned: taint the entry.
    - Unpinned with `:pin`: `lease_pin!(:session_state)`, taint, instrument `session_state` with
      `{ sql:, policy: :pin }`, and log a warning containing `pin` and the SQL.
    - Unpinned with `:raise`: raise `UnpinnedSessionStateError` before the statement is sent. The message contains
      the SQL and the word `pin`.

- [ ] **Step 1: Write failing specs:**
  - Splitter: `"SELECT 'a;b'; SET x = 1"` → two statements; `"-- SET x\nSELECT 1"` → `["SELECT 1"]`;
    `"SELECT $$;$$"` → one statement.
  - `matches?` is false for `"SELECT 'SET x = 1'"` and true for `"SELECT 1; SET x = 1"` (Review Focus 4).
  - With a stub handler matching `/\ASET /i` on SQLite, `session_state: :pin`:
    - `SET` outside a pin → `pinned?` true until lease release, and a `session_state` event fired.
    - After release, the entry was reset or closed: `raw_pool.stat[:size] == 0`, since the stub returns false from
      `reset`.
  - With `session_state: :raise`: raises `UnpinnedSessionStateError`, and the raw connection never saw the
    statement (the stub records statements).
  - Inside `pin { }`: no event and no raise, but the entry is tainted and closed when the pin ends.
  - Inside `without_session_state_detection { }`: not tainted.

- [ ] **Step 2: Run.** Expected: FAIL.

- [ ] **Step 3: Implement it as described above.**

- [ ] **Step 4: Run the full suite.** Expected: PASS.

- [ ] **Step 5: Commit** `git commit -m "Detect and pin unpinned session state"`

### Task 6: PostgreSQL handler

**Files:**
- Create: `lib/active_record/async_connection_pool/handlers/postgresql.rb`
- Test: `spec/active_record/async_connection_pool/handlers/postgresql_spec.rb` (tagged `:postgresql`, skipped unless
  `DATABASE_ADAPTER=postgresql`)

**Interfaces:**
- Consumes: the `Handler` base, `SessionState.matches?`
- Produces: `Handlers::PostgreSQL` registered for `ActiveRecord::ConnectionAdapters::PostgreSQLAdapter`
  (load hook `:active_record_postgresqladapter`), excluding `ActiveRecord::ConnectionAdapters::CockroachDBAdapter`
  by name, matched only when that constant is defined.

- [ ] **Step 1: Write failing specs** against Postgres with `max_raw_connections: 1`, two leased adapters A and B:
  - **Prepared statements per raw connection:** A and B both run `Widget.where(id: 1).to_a` with prepared statements
    on. No `PG::DuplicatePstatement`, and `pg_prepared_statements` shows one statement, not two.
  - **Statement eviction:** when the statement pool evicts, `DEALLOCATE` runs on the right raw connection.
  - **Notice receiver:** A runs `DO $$ BEGIN RAISE WARNING 'x'; END $$` with `db_warnings_action` set. The warning is
    reported for A and not B, then the reverse.
  - **`schema_search_path=` reconciliation:**
    - A sets `schema_search_path = 'a_schema,public'`. After detach, B's `SHOW search_path` is the configured
      default.
    - A's next query runs with `a_schema,public`, and `SET search_path` is issued only when the raw connection's
      applied value differs. `client_min_messages=` and `session_auth=` get the same pair of assertions.
  - **Default timezone:** with `ActiveRecord.default_timezone` changed between A and B, timestamps decode correctly
    for each.
  - **Detection:**
    - Matches: `SET x.y = 1`, `SET SESSION`, `RESET`, `SELECT set_config('x.y', '1', false)`, `LISTEN c`,
      `CREATE TEMP TABLE t ()`, `SELECT pg_advisory_lock(1)`, `SELECT pg_try_advisory_lock(1)`, `PREPARE`,
      `DECLARE c CURSOR WITH HOLD FOR`.
    - Doesn't match: `SET LOCAL x.y = 1`, `SELECT pg_advisory_xact_lock(1)`,
      `CREATE TEMP TABLE t () ON COMMIT DROP`, `SELECT set_config('x.y', '1', true)`.
    - The function-call forms are matched anywhere in the statement, not only at its start.
  - **`SET` inside a transaction:** with `:pin`, a `SET` inside a transaction pins. After the lease ends, B's
    `SHOW x.y` is empty, because the reset ran `DISCARD ALL`.
  - **Reset:** returns true, `DISCARD ALL` runs, then `configure_connection` (`SHOW intervalstyle` is `iso_8601`
    again).
  - **Advisory locks:** `get_advisory_lock` pins until `release_advisory_lock`.
  - **`clean?`:** false when `transaction_status` isn't `PQTRANS_IDLE`.
  - **Stopped fiber** (Review Focus 1): inside `Async`, a task running `SELECT pg_sleep(5)` is stopped after 0.05s.
    The raw entry is removed (`raw_pool.stat[:size] == 0`), and the next query from another fiber succeeds.

- [ ] **Step 2: Run** `DATABASE_ADAPTER=postgresql bin/rspec spec/active_record/async_connection_pool/handlers/postgresql_spec.rb`.
  Expected: FAIL.

- [ ] **Step 3: Implement `Handlers::PostgreSQL`.**
  - **`adopt`:**
    - Swaps the adapter's `@statements` for `entry.state[:statements]`, created on first adopt as
      `PostgreSQLAdapter::StatementPool.new(adapter, statement_limit)`, and repoints that pool's `@connection` at the
      adapter.
    - Points the routing notice receiver (installed once per raw connection) at the adapter through `entry.owner`.
    - Reconciles `schema_search_path`, `client_min_messages` and the session authorization against
      `entry.state[:settings]`, inside `without_session_state_detection`.
    - Syncs `@mapped_default_timezone` from `entry.state`.
  - **`release`:** writes the applied settings back into `entry.state`.
  - **Setter wrappers:** the adapter's `client_min_messages=` and `session_auth=` record the desired value, plus
    `schema_search_path=`, whose desired value is already in `@schema_search_path`.
  - **`reset`:** `DISCARD ALL` followed by `configure_connection`, both inside `without_session_state_detection`.
    Clears `entry.state[:settings]` and resets the statement pool.
  - **Advisory locks:** `get_advisory_lock` / `release_advisory_lock` call `lease_pin!(:advisory_lock)` and release
    it when the lock count returns to 0.
  - **Stopped fiber:** an exception or `Async::Stop` raised while a statement is in flight marks the entry for
    `remove`, since its transaction status can't be trusted.

- [ ] **Step 4: Run the spec, then the full suite under both adapters.** Expected: PASS.

- [ ] **Step 5: Commit** `git commit -m "Add PostgreSQL handler"`

### Task 7: SQLite handler

**Files:**
- Modify: `lib/active_record/async_connection_pool/handlers/sqlite3.rb`
- Test: `spec/active_record/async_connection_pool/handlers/sqlite3_spec.rb`

**Interfaces:**
- Produces: `Handlers::SQLite3` registered for `SQLite3Adapter` (load hook `:active_record_sqlite3adapter`).

- [ ] **Step 1: Write failing specs:**
  - **`:memory:`:** `max_raw_connections(10) == 1` for `database: ':memory:'` and for a `file::memory:` URI without
    `cache=shared`. Two fibers see the same in-memory table.
  - **Detection:**
    - Matches: `PRAGMA foreign_keys = OFF`, `ATTACH DATABASE`, `CREATE TEMP TABLE`, `CREATE TEMPORARY TABLE`.
    - Doesn't match: read-only `PRAGMA table_info(widgets)`, `PRAGMA foreign_keys`.
  - **Referential integrity:** `disable_referential_integrity { }` pins for its block, issues no `session_state`
    event, and leaves `PRAGMA foreign_keys` at 1 for the next adapter.
  - **Read uncommitted:** a `read_uncommitted` transaction restores the previous setting on the same raw connection.
  - **Reset:** returns false, so tainted connections are closed.

- [ ] **Step 2: Run.** Expected: FAIL.

- [ ] **Step 3: Implement.**
  - Wrap `disable_referential_integrity` in `pin` plus `without_session_state_detection`.
  - Key `@previous_read_uncommitted` through `entry.state`.
  - Detect memory databases with the adapter's own `@memory_database` logic, applied to the config.

- [ ] **Step 4: Run the full suite.** Expected: PASS.

- [ ] **Step 5: Commit** `git commit -m "Add SQLite handler"`

### Task 8: Fiber-server integration and observability

**Files:**
- Test: `spec/integration/fiber_server_spec.rb` (both adapters), `spec/integration/notifications_spec.rb`
- Modify: `Gemfile` (`async` in the test group)

**Interfaces:**
- Consumes: everything above.

- [ ] **Step 1: Write failing specs:**
  - **Fiber server:** with `isolation_level = :fiber` set in an `around` hook, `max_raw_connections: 2` and adapter
    pool 1024, 200 Async fibers each run query, then `sleep 0.05`, then query. All finish in under 2s. The peak of
    `raw_pool.stat[:busy]` stays at or below 2, and the total `wait` event time is under 1s.
  - **Idle fibers:** 100 fibers hold a lease and sleep, and none of them holds a raw connection
    (`raw_pool.stat[:busy] == 0` while they sleep).
  - **Thread isolation:** under `isolation_level = :thread` with 10 threads, the same assertions hold.
  - **`load_async`:** `Widget.all.load_async` under the raw pool returns rows.
  - **Notifications:** `attach`, `detach`, `pin` (with `reason`), `wait` (with `wait_time`) and `session_state` all
    fire with the documented payloads.

- [ ] **Step 2: Run.** Expected: either FAIL, or PASS straight away. Any that pass stay as regression tests; fix any
  failures in the owning file.

- [ ] **Step 3: Run the full suite under both adapters.** Expected: PASS.

- [ ] **Step 4: Commit** `git commit -m "Add fiber integration specs"`

### Task 9: ActiveRecord adapter test suites under the gem

**Files:**
- Create: `bin/rails-adapter-tests` (clones `rails/rails` at the installed `activerecord` version tag into `tmp/rails`,
  then runs `bundle exec rake test:postgresql` / `test:sqlite3` in `activerecord/` with
  `RUBYOPT="-r$(pwd)/spec/support/force_raw_pool.rb"`)
- Create: `spec/support/force_raw_pool.rb` (loads the gem and sets every database config to `raw_pool: true`,
  `max_raw_connections: 2`)
- Modify: `.github/workflows/ci.yml` (adds a `rails_suite` job per adapter)

- [ ] **Step 1: Run `bin/rails-adapter-tests sqlite3`.** Record any failures.

- [ ] **Step 2: For each failure:**
  - If it's a real bug, fix it in the owning file with a regression spec, and commit each fix as
    `Fix <short cause>`.
  - If the Rails test asserts stock internals that the gem changes by design (for example one exact connection
    object across statements), add it to `spec/support/rails_suite_excludes.yml` with a one-line reason.

- [ ] **Step 3: Repeat steps 1 and 2 for `postgresql`.**

- [ ] **Step 4: Run both suites.** Expected: zero failures outside the exclude list.

- [ ] **Step 5: Commit** `git commit -m "Run Rails adapter suites in CI"`

### Task 9b: Falcon app-server integration

Added 2026-12-02 at the user's request. The spec calls for a Falcon-based integration test; Task 8 only drove fibers
directly inside an Async reactor.

**Files:**
- Create: `spec/falcon_app/` (a minimal Rails app: `config/application.rb`, `config/database.yml`, routes, two
  controllers, `config.ru`, `falcon.rb` if needed)
- Create: `spec/falcon/falcon_server_spec.rb`, `spec/support/falcon_server.rb` (boots Falcon in a subprocess on a free
  port, waits until it's ready, and tears it down)
- Modify: `Gemfile` (test group: `falcon`, `async-http`), `.github/workflows/ci.yml` (a `falcon` job with an adapter
  matrix)

**Interfaces:**
- Adapter selection: `DATABASE_ADAPTER` env var (`sqlite3` | `postgresql`; `trilogy` once Task 10 lands), plus the same
  `DATABASE_*` env vars as `spec/dummy`. The app's database.yml sets `raw_pool: true`, `max_raw_connections: 2`, and
  leaves the adapter pool at the gem's 1024 default.
- The app sets `config.active_support.isolation_level = :fiber` in its own config, not in a test hook.
- Endpoints:
  - `GET /work`: query, then an outbound HTTP call to `GET /slow` (which sleeps 0.2s), then query; returns JSON.
  - `GET /slow`: sleeps 0.2s, then returns 200.
  - `GET /stream`: queries once, then streams SSE events every 0.5s for 3s without touching the database.
  - `GET /_stats`: test-only; returns the pool's `stat` including `raw`.

- [ ] **Step 1: Write failing specs** (run under each `DATABASE_ADAPTER`):
  - **Requests:** 300 concurrent `/work` requests via an `async-http` client all return 200 with the expected body.
  - **Concurrent load:** 100 `/stream` connections stay open while the 300 `/work` requests run; all streams deliver
    every event.
  - **Connection count:** sampled every 50ms during the run, it never exceeds 2.
    - Postgres: count rows in `pg_stat_activity` for the app's `application_name`, queried from a separate connection
      outside the app.
    - SQLite: `/_stats` `raw.connections`.
  - **Idle streams:** while only the 100 streams are open (after the `/work` burst finishes), `raw.busy == 0`, and
    adapter-pool busy is at least 100 (streams hold leases but no raw connection).
  - **No leaks:** after everything closes, `raw.busy == 0` and the adapter pool has no leased connections.
- [ ] **Step 2: Run** `DATABASE_ADAPTER=sqlite3 bin/rspec spec/falcon` and the Postgres equivalent.
  Expected: FAIL until the app and harness exist.
- [ ] **Step 3: Implement the app and harness.** Fix any gem bug found in its owning lib file, with a regression
  spec in the gem's suite.
- [ ] **Step 4: Run each adapter 3 times.** Expected: PASS every time.
- [ ] **Step 5: Add a CI job** with `matrix: adapter: [sqlite3, postgresql]`, using a Postgres service for the
  postgresql leg.
- [ ] **Step 6: Commit** `git commit -m "Add Falcon integration specs"`

### Task 10: MySQL (trilogy), conditional

**Files:**
- Create: `lib/active_record/async_connection_pool/handlers/trilogy.rb`,
  `spec/active_record/async_connection_pool/handlers/trilogy_spec.rb`

- [ ] **Step 1: Spike** (no commit): inside `Async`, run `SELECT SLEEP(0.5)` over trilogy in one fiber while a
  sibling fiber ticks every 10ms. If the ticks continue, trilogy yields to the scheduler. If they stop, it doesn't:
  report back to the user and stop this task.

- [ ] **Step 2: Write failing specs.**
  - Detection matches: `SET @x = 1`, `SET SESSION`, `SELECT GET_LOCK('x', 0)`, `CREATE TEMPORARY TABLE`, `PREPARE`.
  - Detection doesn't match: `SET TRANSACTION`.
  - Reset closes the connection (returns false).
  - The fiber-server integration spec passes for trilogy.

- [ ] **Step 3: Implement** with the load hook `:active_record_trilogyadapter`. `mysql2` is not registered; the
  README explains why.

- [ ] **Step 4: Run, then commit** `git commit -m "Add trilogy handler"`

### Task 11: README

**Files:**
- Create: `README.md` (same section order as `active_record-atomic_counter`: what it does, why, installation,
  configuration keys, `pin`, `session_state` policy with examples, tainting and `reset_on_checkin`, supported
  adapters and what doesn't yield, notifications, limitations)

- [ ] **Step 1: Write it.** Every config key and default must match Global Constraints.

- [ ] **Step 2: Commit** `git commit -m "Add README"`
