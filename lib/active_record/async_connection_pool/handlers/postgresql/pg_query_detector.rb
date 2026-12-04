# typed: true
# frozen_string_literal: true

module ActiveRecord
  module AsyncConnectionPool
    module Handlers
      class PostgreSQL < Handler
        # Decides whether SQL leaves state in the session from PostgreSQL's own parse tree, through the pg_query gem,
        # so quoting, comments and identifiers are read exactly as the server reads them. Each statement of the SQL is
        # checked; SQL pg_query can't parse (newer server syntax) counts as session state.
        module PgQueryDetector
          # Results are cached per SQL, up to this many, least recently used first out.
          CACHE_SIZE = 1_000
          # Longer SQL (bulk inserts, mostly) is rarely repeated, so it is parsed every time rather than cached.
          CACHEABLE_BYTES = 16_384
          PARSE_ERROR = 'parse_error.active_record_async_connection_pool'

          # Function calls are only looked for when one of these words is in the SQL.
          FUNCTION_HINT = /advisory|set_config/i
          ADVISORY_LOCKS = %w[
            pg_advisory_lock pg_advisory_lock_shared pg_try_advisory_lock pg_try_advisory_lock_shared
          ].freeze
          # `pg_temp` is the session's temp schema; `pg_temp_N` names it too. Any case, so a quoted `"PG_TEMP"` (another
          # schema) errs on the side of session state.
          TEMP_SCHEMA = /\Apg_temp(?:_\d+)?\z/i
          # The names `SET [SESSION] TRANSACTION ...` and `SET TRANSACTION SNAPSHOT` parse to. Upper case, so they
          # never name a custom setting, which needs a dot (`"TRANSACTION.x"`, `transaction.x`).
          TRANSACTION_SETTINGS = ['TRANSACTION', 'TRANSACTION SNAPSHOT'].freeze
          # `CURSOR_OPT_HOLD` in PostgreSQL's parsenodes.h.
          CURSOR_OPT_HOLD = 0x0020
          # Statements that always leave state: `DO` and `CALL` run server-side code, whatever it does; `DEALLOCATE`
          # leaves the raw connection's statement pool listing statements that are gone.
          ALWAYS = %i[listen_stmt prepare_stmt load_stmt do_stmt call_stmt deallocate_stmt].freeze
          # Creating statements besides the `create_*_stmt` ones: aggregates, operators, base types and collations;
          # composite types; views.
          CREATING = %i[define_stmt composite_type_stmt view_stmt].freeze

          # Thread-safe, size-bounded map from SQL to its result, dropping the least recently used entry.
          class Cache
            #: (Integer size) -> void
            def initialize(size)
              @size = size
              @entries = {} #: Hash[String, bool]
              @mutex = Mutex.new
            end

            #: (String sql) -> bool?
            def [](sql)
              @mutex.synchronize do
                return nil unless @entries.key?(sql)

                @entries[sql] = @entries.delete(sql)
              end
            end

            #: (String sql, bool result) -> void
            def []=(sql, result)
              @mutex.synchronize do
                @entries.delete(sql)
                @entries[sql] = result
                @entries.shift while @entries.size > @size
              end
            end

            #: () -> Integer
            def size
              @mutex.synchronize { @entries.size }
            end

            #: () -> void
            def clear
              @mutex.synchronize { @entries.clear }
            end
          end

          @cache = Cache.new(CACHE_SIZE)

          class << self
            #: Cache
            attr_reader :cache

            # Whether the pg_query gem loads. Tried once.
            #
            #: () -> bool
            def available?
              return @available unless @available.nil?

              @available = begin
                require 'pg_query'
                true
              rescue LoadError => error
                @load_error = error
                false
              end
            end

            # Loads pg_query, or raises `DetectorUnavailableError`.
            #
            #: () -> void
            def load!
              return if available?

              raise DetectorUnavailableError,
                    'postgresql_detector is :pg_query, but the pg_query gem ' \
                    "can't be loaded (#{@load_error&.message}). Add gem 'pg_query' to the Gemfile, " \
                    'or set postgresql_detector to :auto or :lexer.'
            end

            # Whether any statement in `sql` leaves state in the session. Never raises: SQL that can't be parsed is
            # session state, and instruments `parse_error` (once per SQL while it stays cached).
            #
            #: (String sql) -> bool
            def session_state?(sql)
              cached = @cache[sql]
              return cached unless cached.nil?

              result = detect(sql)
              @cache[sql] = result if sql.bytesize <= CACHEABLE_BYTES
              result
            end

          private

            #: (String sql) -> bool
            def detect(sql)
              parsed = parse(sql)
              return true unless parsed

              parsed.tree.stmts.any? { |raw| statement?(raw.stmt) } ||
                (sql.match?(FUNCTION_HINT) && function_call?(parsed))
            end

            # `PgQuery::ParseError` is an `ArgumentError`, as is the parser refusing the string (a NUL byte).
            #
            #: (String sql) -> untyped
            def parse(sql)
              PgQuery.parse(sql)
            rescue ArgumentError => error
              ActiveSupport::Notifications.instrument(PARSE_ERROR, sql:, error:)
              nil
            end

            # Whether the statement itself leaves state, by its node type.
            #
            #: (untyped node) -> bool
            def statement?(node)
              type = node&.node
              return false unless type
              return true if ALWAYS.include?(type)

              stmt = node.inner
              case type
              when :variable_set_stmt then variable_set?(stmt)
              when :declare_cursor_stmt then stmt.options.anybits?(CURSOR_OPT_HOLD)
              when :discard_stmt then stmt.target == :DISCARD_ALL
              when :create_stmt then temp_relation?(stmt.relation) && stmt.oncommit != :ONCOMMIT_DROP
              when :create_table_as_stmt then temp_into?(stmt.into)
              when :select_stmt then temp_into?(select_into(stmt))
              when :explain_stmt then statement?(stmt.query) # EXPLAIN ANALYZE runs the statement
              else created_temp?(type, stmt)
              end
            end

            # Whether a creating statement (any `create_*_stmt`, so new kinds are covered) makes its object in the temp
            # schema.
            #
            #: (Symbol type, untyped stmt) -> bool
            def created_temp?(type, stmt)
              (type.start_with?('create_') || CREATING.include?(type)) && temp_target?(stmt)
            end

            # A relation or qualified name in the statement's own fields, or in a statement it wraps (`CREATE FOREIGN
            # TABLE`'s), names the temp schema. Queries and expressions (`Node` fields) are not looked into.
            #
            #: (untyped message) -> bool
            def temp_target?(message)
              message.class.descriptor.any? do |field|
                value = field.type == :message && field.get(message)
                case value
                when PgQuery::RangeVar then temp_relation?(value)
                when Google::Protobuf::RepeatedField then temp_name?(value)
                when PgQuery::Node, nil, false then false
                else temp_target?(value)
                end
              end
            end

            # `SET`/`RESET` of the session, `SET SESSION AUTHORIZATION`, `ROLE` and `SESSION CHARACTERISTICS`
            # included. `SET LOCAL` and `SET TRANSACTION [SNAPSHOT]` end with the transaction; `SET CONSTRAINTS` is a
            # statement of its own.
            #
            #: (untyped stmt) -> bool
            def variable_set?(stmt)
              !stmt.is_local && TRANSACTION_SETTINGS.exclude?(stmt.name)
            end

            # `INTO` sits on the leftmost `SELECT` of a set operation.
            #
            #: (untyped select) -> untyped
            def select_into(select)
              return nil unless select

              select.into_clause || select_into(select.larg)
            end

            #: (untyped into) -> bool
            def temp_into?(into)
              !into.nil? && temp_relation?(into.rel) && into.on_commit != :ONCOMMIT_DROP
            end

            #: (untyped relation) -> bool
            def temp_relation?(relation)
              !relation.nil? && (relation.relpersistence == 't' || TEMP_SCHEMA.match?(relation.schemaname))
            end

            #: (untyped names) -> bool
            def temp_name?(names)
              first = names.first
              names.size > 1 && first.is_a?(PgQuery::Node) && TEMP_SCHEMA.match?(first.string&.sval.to_s)
            end

            # A call anywhere in the tree to a session advisory lock, or to `set_config` without a literal `true`
            # third argument, by its unqualified name. Walks only message fields, without recursing (fiber stacks are
            # small), which is many times faster than `PgQuery::ParserResult#walk!`.
            #
            #: (untyped parsed) -> bool
            def function_call?(parsed)
              pending = [parsed.tree]
              while (message = pending.pop)
                return true if message.is_a?(PgQuery::FuncCall) && session_function?(message)

                pending.concat(children(message))
              end
              false
            end

            # A node holds one of hundreds of node types: only the one set is read.
            #
            #: (untyped message) -> Array[untyped]
            def children(message)
              case message
              when Google::Protobuf::RepeatedField then message.to_a
              when PgQuery::Node then message.node ? [message.inner] : []
              else message.class.descriptor.filter_map { |field| field.get(message) if field.type == :message }
              end
            end

            #: (untyped call) -> bool
            def session_function?(call)
              name = call.funcname.last&.string&.sval
              return true if ADVISORY_LOCKS.include?(name)
              return false unless name == 'set_config'

              constant = call.args[2]&.a_const
              constant&.boolval&.boolval != true
            end
          end
        end
      end
    end
  end
end
