# ActiveRecord::AsyncConnectionPool

Lets fibers share a small pool of physical database connections, so the number of connections doesn't grow with the
number of concurrent fibers. For Rails apps on fiber servers (Falcon) and fiber job runners.

Requires Ruby >= 3.3 and ActiveRecord 8.1 (>= 8.1, < 8.2).

## Why?

With `config.active_support.isolation_level = :fiber`, ActiveRecord gives every fiber its own lease in the connection
pool. Once any code takes a sticky lease (`lease_connection`, `.connection`, both used widely by Rails and gems), the
fiber holds that physical connection until the request or job ends. A fiber waiting on an HTTP call, a sleep, or an
idle stream (SSE, MCP, websockets) keeps its connection while doing nothing, so concurrency is capped by the pool size,
which is capped by what the database accepts.

With `raw_pool: true`, ActiveRecord still hands every fiber its own adapter (the pool of adapters is large by default),
but adapters don't own a physical connection. Physical ("raw") connections live in a small shared raw pool, and an
adapter attaches one only while it:

- runs a statement,
- has a transaction open (from `BEGIN` to `COMMIT` or `ROLLBACK`), or
- is pinned (explicitly with `pin { }`, or because it changed session state, see below).

Otherwise the raw connection goes back to the pool for other fibers.

## Installation

Add this line to your application's Gemfile:

```ruby
gem 'active_record-async_connection_pool'
```

And then execute:

```bash
$ bundle
```

Enable it per database in `config/database.yml`, and set the isolation level to `:fiber`:

```yaml
production:
  adapter: postgresql
  database: app_production
  raw_pool: true
  max_raw_connections: 10
```

```ruby
# config/application.rb
config.active_support.isolation_level = :fiber
```

Without `raw_pool: true` a database behaves exactly as stock ActiveRecord.

Rails' generated `database.yml` sets `max_connections: <%= ENV.fetch("RAILS_MAX_THREADS") { 5 } %>` under `default:`,
which every environment inherits. That caps the adapter pool at 5, so the sixth fiber waits on ActiveRecord's queue
even when raw connections are free. Remove `max_connections` (and `pool`) from databases with `raw_pool: true`, or set
it well above `max_raw_connections`. A warning is logged at boot when the adapter pool is no larger than the raw pool.

### Configuration

These keys go in the database's `database.yml` entry:

| Key                   | Default                                                        | Meaning                                                 |
|-----------------------|----------------------------------------------------------------|---------------------------------------------------------|
| `raw_pool`            | off                                                            | Enables the gem for this database                       |
| `max_raw_connections` | 5                                                              | Physical connections the raw pool opens at most         |
| `session_state`       | `ActiveRecord::AsyncConnectionPool.session_state` (`:pin`)     | `:pin` or `:raise`, see [Session state](#session-state) |
| `reset_on_checkin`    | `ActiveRecord::AsyncConnectionPool.reset_on_checkin` (`false`) | Reset every raw connection when it returns to the pool  |

The adapter pool, which limits fibers holding an adapter, is sized by `max_connections` (or `pool`) when set. When
neither is set it is raised to 1024, since the raw pool is what limits real connections.

The defaults for `session_state` and `reset_on_checkin` can be changed globally, for example in an initializer:

```ruby
ActiveRecord::AsyncConnectionPool.session_state = :raise
ActiveRecord::AsyncConnectionPool.reset_on_checkin = true
```

A database's own key overrides them. When `raw_pool` is on, `session_state` and `max_raw_connections` are validated:
`ArgumentError` unless `session_state` is `pin` or `raise` and `max_raw_connections` is a positive integer. The keys
can also be given in a database URL (`?raw_pool=true&max_raw_connections=10`), where `false`, `0`, `off` and an empty
value are false.

A waiter for a raw connection waits up to the pool's `checkout_timeout`, then raises
`ActiveRecord::ConnectionTimeoutError`.

### Falcon

```ruby
# config/application.rb
config.active_support.isolation_level = :fiber
```

```yaml
# config/database.yml
production:
  adapter: postgresql
  url: <%= ENV['DATABASE_URL'] %>
  raw_pool: true
  max_raw_connections: 5
```

A Falcon process can then hold thousands of open streams and in-flight requests on 5 database connections. Use
`max_raw_connections` per process, as you would the pool size.

### Supported adapters

| Adapter      | Supported | Queries yield to other fibers                      |
|--------------|-----------|----------------------------------------------------|
| `postgresql` | yes       | yes                                                |
| `trilogy`    | yes       | yes                                                |
| `sqlite3`    | yes       | no, a query blocks the thread (it runs in-process) |
| `mysql2`     | no        | no, its C calls block the reactor                  |

Subclasses of a supported adapter class inherit its support, except CockroachDB's adapter, which is refused. An
unsupported adapter with `raw_pool: true` raises `ActiveRecord::AsyncConnectionPool::UnsupportedAdapterError` at boot.

## Pinning

`pin` keeps the same raw connection attached for the block. Use it for anything that lives in the database session:
`SET`, `LISTEN`, temp tables, session advisory locks, and so on. It's available on the connection and on the pool:

```ruby
ActiveRecord::Base.connection_pool.pin do |connection|
  connection.execute('SET statement_timeout = 5000')
  connection.execute('LISTEN events')
  # ...
end

ActiveRecord::Base.with_connection do |connection|
  connection.pin do
    connection.execute('CREATE TEMPORARY TABLE ids (id bigint)')
    # ...
  end
end
```

The pool form leases a connection, pins it for the block and yields it. Without `raw_pool`, `pin` just yields.
`connection.raw_pinned?` tells whether the raw connection is pinned now (ActiveRecord's own `pinned` flag is
unrelated: it marks a connection pinned with `pin_connection!`).

`connection.raw_connection` (the driver's connection) pins the raw connection until the lease ends and taints it, as its
session state is unknown afterwards. The `get_advisory_lock` and `release_advisory_lock` adapter methods (PostgreSQL and
trilogy) pin from the first lock until the last is released.

## Session state

Session state (a `SET`, a `LISTEN`, a temp table) belongs to a raw connection, which other fibers will use next. The
gem reads each statement's SQL, and when one leaves state in the session:

- inside a `pin { }`, the raw connection is tainted: when the pin ends it is reset or closed instead of being shared as
  is;
- outside a pin, the policy in `session_state` applies:
  - `:pin` (the default) pins the adapter's raw connection until the lease ends (the request or job), taints it, logs a
    warning (with the calling line) and instruments `session_state`;
  - `:raise` raises `ActiveRecord::AsyncConnectionPool::UnpinnedSessionStateError`, so such statements are found in
    development and tests.

```ruby
connection.execute('SET statement_timeout = 5000')
# :pin    => the connection stays pinned until the lease ends, with a warning
# :raise  => raises UnpinnedSessionStateError

connection.pin { connection.execute('SET statement_timeout = 5000') } # fine under both
```

Statements run by Rails or the gem themselves (`configure_connection`, resets) aren't checked.

### What is detected

Statements are split and lexed the way the database does, so quoted text and comments are ignored.

PostgreSQL statements are read by one of two detectors, chosen with
`ActiveRecord::AsyncConnectionPool.postgresql_detector` (in an initializer) or the
`ASYNC_CONNECTION_POOL_POSTGRESQL_DETECTOR` environment variable:

- `:auto` (the default): `:pg_query` when the [pg_query](https://github.com/pganalyze/pg_query) gem can be loaded,
  `:lexer` otherwise
- `:pg_query`: PostgreSQL's own parser, through pg_query. If the gem can't be loaded, setting it or setting up a pool
  raises `ActiveRecord::AsyncConnectionPool::DetectorUnavailableError`
- `:lexer`: the gem's own lexer, with no dependency

pg_query isn't a dependency of this gem: add `gem 'pg_query'` to your Gemfile to use it. Both detectors detect the forms
below, but pg_query reads names from the parse tree, so quoted ones (`"pg_advisory_lock"(1)`, `"pg_temp".t`) are
detected too. SQL pg_query can't parse (syntax newer than its parser) is treated as changing session state, and
instruments `parse_error`, as does any error reading the parse tree. Results are cached per SQL string (the last 1,000).

PostgreSQL:

- `SET` (but not `SET LOCAL`, `SET TRANSACTION`, `SET CONSTRAINTS`), `RESET`, `set_config(..., false)` (anything but a
  literal `true` third argument)
- `LISTEN`, `PREPARE` (but not `PREPARE TRANSACTION`), `LOAD`
- `CREATE TEMP` objects and objects created in `pg_temp` (a table with `ON COMMIT DROP` is not state), and
  `SELECT/WITH ... INTO TEMP` or `INTO pg_temp.name`
- `DECLARE ... WITH HOLD`
- `pg_advisory_lock`, `pg_advisory_lock_shared` and the `pg_try_` forms (not the transaction-scoped `xact` forms)
- `DO` and `CALL`, whatever they contain
- `DISCARD ALL` and `DEALLOCATE`, which leave the gem's records of the session (prepared statements, settings)
  stale until the raw connection is reset; not `UNLISTEN`, the other `DISCARD`s or `NOTIFY`

SQLite:

- `PRAGMA name = value` and `PRAGMA name(value)` (reading pragmas and `table_info` and the like are not)
- `ATTACH`, `DETACH`, `load_extension()`
- `CREATE TEMP ...` objects, and objects created in the `temp` schema

MySQL (trilogy):

- every `SET`, including `SET TRANSACTION`, and `CALL`
- user variables assigned with `:=` or `INTO @var`
- `GET_LOCK()`, `CREATE TEMPORARY TABLE`, `PREPARE`
- `LOCK TABLES`, `LOCK INSTANCE`, `FLUSH TABLES ... WITH READ LOCK`, `USE`, `HANDLER`
- lexing follows the session's `sql_mode` (`NO_BACKSLASH_ESCAPES`, `ANSI_QUOTES`)

### Reset

A tainted raw connection is made clean before another fiber gets it, when it's detached (`reset_on_checkin: true` does
this for every raw connection):

- PostgreSQL runs `DISCARD ALL` and configures the connection again
- SQLite and MySQL can't reset a session in place, so the raw connection is closed (a new one is opened when needed)

A connection that can't be reset, or is in a transaction or broken, is closed.

### Limitations

- Detection reads SQL text only, with either PostgreSQL detector. Functions, triggers, stored procedures and dynamic
  SQL can change session state invisibly (`SELECT my_function()` that runs a `SET`). Wrap such calls in `pin { }`, or
  set `reset_on_checkin: true`. PostgreSQL's `DO` and `CALL` and MySQL's `CALL` are always treated as changing state.
- PostgreSQL SQL is only inspected, by either detector, when it contains one of the words the detected forms need
  (`set`, `listen`, `temp`, `advisory`, ...). A name spelled without them, such as the Unicode-escaped identifier in
  `SELECT U&"pg_\0061dvisory_lock"(1)`, is not detected.
- Private in-memory SQLite databases (`:memory:`, `mode=memory` without `cache=shared`) have a single raw connection,
  shared by every fiber. Closing it would delete the database, so a tainted one is kept, and a warning is logged once
  that session state carries over.
- `recycle!` and `disconnect!` close idle raw connections, so, as in stock ActiveRecord, they close a private
  in-memory SQLite database and its data is lost.
- Only `:memory:` and `file:` URIs with `:memory:` or `mode=memory` count as private in-memory SQLite databases.
  Other in-memory forms, such as `file:x?vfs=memdb`, are treated as files, so their connections may be closed and
  reopened empty.
- SQLite blocks the thread during a query, so pooling there frees idle fibers' connections but queries don't overlap.
  Trilogy yields during a query. `mysql2` isn't supported.
- The PostgreSQL lexer matches function calls by their unquoted name: `SELECT "pg_advisory_lock"(1)` (a quoted
  identifier) and objects created in a quoted `"pg_temp"` schema are not detected. pg_query detects both.
- On MySQL, Rails' `quote_string` borrows a raw connection (it escapes through the driver).
- MariaDB's `/*M!...*/` executable comments are lexed as code, as MySQL's `/*!...*/` are. On MySQL proper, `/*M!...*/`
  is an ordinary comment, so detection can read a statement hidden in one as a real statement and a crafted statement
  can slip past it there. Don't rely on detection as a security boundary.
- Schema changes made by another process surface as `ActiveRecord::PreparedStatementCacheExpired` inside
  transactions, exactly as in stock Rails.

## Notifications

Instrumented with `ActiveSupport::Notifications`:

| Name                                                | Payload                  | When                                                             |
|-----------------------------------------------------|--------------------------|------------------------------------------------------------------|
| `attach.active_record_async_connection_pool`        | `connection`             | An adapter attaches a raw connection (a block)                   |
| `detach.active_record_async_connection_pool`        | `connection`, `closed`   | An adapter gives it back; `closed` if closed instead of returned |
| `pin.active_record_async_connection_pool`           | `reason`                 | A pin starts (for `pin { }`, a block spanning the pin)           |
| `unpin.active_record_async_connection_pool`         | `reason`, `connection`   | A lease pin ends                                                 |
| `wait.active_record_async_connection_pool`          | `wait_time`              | A fiber waits for a raw connection (a block)                     |
| `session_state.active_record_async_connection_pool` | `sql`, `policy` (`:pin`) | A statement was pinned under `session_state: :pin`               |
| `parse_error.active_record_async_connection_pool`   | `sql`, `error`           | pg_query couldn't parse or read SQL: it counts as session state  |

`reason` is `:explicit` for `pin { }`, and for lease pins `:session_state`, `:raw_connection`, `:advisory_lock`,
`:pin_connection` (a pinned connection, as in transactional tests) or `:preconnect`.

A `pin { }` is one `pin` event whose start and finish are the pin's, so its duration is how long the raw connection
was pinned. A lease pin has no block to span: it fires `pin` (an instant event) when it starts and `unpin`, with the
same `reason`, when it ends, which is when the lease ends, the last advisory lock is released, or the adapter is
disconnected.

```ruby
ActiveSupport::Notifications.subscribe('wait.active_record_async_connection_pool') do |event|
  Rails.logger.warn("raw pool wait: #{event.payload[:wait_time]}s")
end
```

## Pool stats

`connection_pool.stat` gains a `raw` key:

```ruby
ActiveRecord::Base.connection_pool.stat[:raw]
# => { size: 5, connections: 3, busy: 1, idle: 2, waiting: 0, pinned: 1 }
```

- `size`: the limit (`max_raw_connections`)
- `connections`: raw connections open now (busy + idle)
- `busy`, `idle`: those attached to an adapter, and those waiting in the pool
- `waiting`: fibers waiting for a raw connection
- `pinned`: busy connections that are pinned

## Pool maintenance

ActiveRecord's pool maintenance applies to the raw connections as well:

| ActiveRecord                         | Raw pool                                                                       |
|--------------------------------------|--------------------------------------------------------------------------------|
| `idle_timeout` (`flush`)             | closes idle raw connections unused for longer                                  |
| `max_age` (`retire_old_connections`) | retires idle raw connections older than that                                   |
| `keepalive` (`keep_alive`)           | health checks idle raw connections unused for longer, closing unhealthy ones   |
| `min_connections` (`preconnect`)     | opens raw connections up to the minimum, no further than `max_raw_connections` |
| `recycle!`                           | marks the raw connections for replacement (closes idle ones now)               |
| `disconnect`, `discard!` (fork)      | closes the raw connections, or drops them without closing after fork           |

Each hook applies only its own limit, so a reaper run health checks each idle raw connection at most once.
`idle_timeout` and `max_age` close the longest idle raw connections first and leave `min_connections` open (except
`flush!`, which closes every idle one, as ActiveRecord's does); a failed health check closes one regardless. A private
in-memory SQLite database's only connection is never closed by `idle_timeout` or `max_age`. Busy raw connections are
never touched.

## Development

```bash
$ mise install                # Ruby, plus the PostgreSQL client and sqlite3 CLI
$ docker compose up -d --wait # PostgreSQL (port 5435) and MySQL (port 3307)
$ bin/rspec                   # SQLite
$ bin/rubocop
```

The specs run against a dummy Rails application in `spec/dummy`. The adapter is selected with `DATABASE_ADAPTER`
(`sqlite3`, `postgresql`, `trilogy`), and the server with `DATABASE_HOST`, `DATABASE_PORT`, `DATABASE_USERNAME` and
`DATABASE_PASSWORD`:

```bash
$ DATABASE_ADAPTER=postgresql DATABASE=async_connection_pool_test DATABASE_HOST=127.0.0.1 DATABASE_PORT=5435 \
    DATABASE_USERNAME=async_connection_pool DATABASE_PASSWORD=async_connection_pool bin/rspec
$ DATABASE_ADAPTER=trilogy DATABASE=async_connection_pool_test DATABASE_HOST=127.0.0.1 DATABASE_PORT=3307 \
    DATABASE_USERNAME=async_connection_pool DATABASE_PASSWORD=async_connection_pool bin/rspec
```

The PostgreSQL specs run under `:auto` (pg_query, which is in the Gemfile's test group); set
`ASYNC_CONNECTION_POOL_POSTGRESQL_DETECTOR=lexer` to run them under the lexer. The detector specs run both regardless.

`bin/rspec spec/falcon` runs the gem under a real Falcon server, with 100 open SSE streams and bursts of requests
sharing two raw connections, then plain Rails and GraphQL endpoints (with and without graphql-ruby's
AsyncDataloader) whose queries sleep in the database, on a second server with ten raw connections.
`bin/rails-adapter-tests sqlite3|postgresql|trilogy` runs ActiveRecord's own test suite for an adapter with
`raw_pool` forced on (`trilogy` against the MySQL server above).

## License

The gem is available as open source under the terms of the [MIT License](https://opensource.org/licenses/MIT).
