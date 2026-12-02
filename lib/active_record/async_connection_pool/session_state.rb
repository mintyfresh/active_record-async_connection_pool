# typed: true
# frozen_string_literal: true

require 'strscan'

module ActiveRecord
  module AsyncConnectionPool
    # Splits SQL into statements, the way the database's own lexer would, so handlers can tell whether any of them
    # leaves state in the database session. Quoted text and comments are skipped, so a `;` or a keyword inside them is
    # not mistaken for a statement.
    module SessionState
      # How one database lexes quotes and comments.
      #
      # - `comments`: skipped like whitespace. MySQL's executed comments (`/*!...*/`, `/*+...*/`) are run, so only
      #   their opener and the closing `*/` are skipped.
      # - `nested`: whether `/* */` comments nest.
      # - `tokens`: strings and quoted identifiers, tried in order before plain text.
      # - `dollar`: whether `$tag$` opens a dollar-quoted string.
      Dialect = Struct.new(:comments, :nested, :tokens, :dollar, keyword_init: true)

      SINGLE = /'(?:[^']|'')*'?/
      DOUBLE = /"(?:[^"]|"")*"?/
      BACKTICK = /`(?:[^`]|``)*`?/
      # A word, `$` included, so `a$b$` is one identifier rather than the start of a dollar quote.
      WORD = /[\p{Alnum}_][\p{Alnum}_$]*/
      # Anything else up to a character that can start a token or comment in some dialect.
      OTHER = %r{[^;'"$/\-#`\[*\p{Alnum}_]+}
      # A `$tag$` delimiter. A `$` after an identifier character belongs to the identifier, and `$1` is a positional
      # parameter, so neither opens a dollar-quoted string.
      DOLLAR_TAG = /(?<![\p{Alnum}_$])\$(?:[\p{Alpha}_][\p{Alnum}_]*)?\$/
      # Without these there is one statement and no comment to strip.
      SPLITTING = %r{;|--|/\*|\#}

      DIALECTS = {
        # Rails turns `standard_conforming_strings` on, so only `E'...'` strings take backslash escapes.
        postgresql: Dialect.new(
          comments: [/--[^\n]*/], nested: true, dollar: true,
          tokens: [/(?<![\p{Alnum}_$])[Ee]'(?:[^'\\]|\\.|'')*'?/m, SINGLE, DOUBLE]
        ),
        sqlite: Dialect.new(
          comments: [/--[^\n]*/], nested: false, dollar: false,
          tokens: [SINGLE, DOUBLE, BACKTICK, /\[[^\]]*\]?/]
        ),
        # `--` starts a comment only before whitespace, a control character or the end, so `1--1` is arithmetic.
        mysql: Dialect.new(
          comments: [%r{/\*[!+]\d*}, %r{\*/}, /--(?=[\s\p{Cntrl}]|\z)[^\n]*/, /\#[^\n]*/], nested: false, dollar: false,
          tokens: [/'(?:[^'\\]|\\.|'')*'?/m, /"(?:[^"\\]|\\.|"")*"?/m, BACKTICK]
        ),
      }.freeze

      # `:any` reads the SQL as every known dialect would, for an adapter whose dialect is unknown.
      DIALECT_NAMES = [*DIALECTS.keys, :any].freeze

      @anchored = Concurrent::Map.new

      class << self
        # The statements in `sql`, split on `;` outside quotes and comments, each stripped of leading comments and
        # whitespace. Empty statements are dropped. With `:any`, the statements of every dialect's reading.
        #
        #: (String sql, dialect: Symbol) -> Array[String]
        def statements(sql, dialect:)
          return DIALECTS.keys.flat_map { |name| statements(sql, dialect: name) }.uniq if dialect == :any

          rules = DIALECTS.fetch(dialect) { raise ArgumentError, "unknown SQL dialect: #{dialect.inspect}" }
          return [sql.strip].reject(&:empty?) unless sql.match?(SPLITTING)

          # Fixed anchor, so lookbehinds see the text before the scan position.
          scan(StringScanner.new(sql, fixed_anchor: true), rules)
        end

        # Whether any statement in `sql` starts with one of the patterns, ignoring case. A string pattern matches
        # literally. With `:any`, true when any dialect's reading matches.
        #
        #: (String sql, Array[Regexp | String] patterns, dialect: Symbol) -> bool
        def matches?(sql, patterns, dialect:)
          return false if patterns.empty?

          anchored = patterns.map { |pattern| anchor(pattern) }
          statements(sql, dialect:).any? { |statement| anchored.any? { |pattern| pattern.match?(statement) } }
        end

      private

        #: (Regexp | String pattern) -> Regexp
        def anchor(pattern)
          @anchored.compute_if_absent(pattern) do
            source, options = pattern.is_a?(Regexp) ? [pattern.source, pattern.options] : [Regexp.escape(pattern), 0]
            options = (options & (Regexp::EXTENDED | Regexp::MULTILINE)) | Regexp::IGNORECASE
            Regexp.new("\\A(?:#{source})", options).freeze
          end
        end

        #: (StringScanner scanner, Dialect rules) -> Array[String]
        def scan(scanner, rules)
          result = [] #: Array[String]
          start = nil #: Integer?
          until scanner.eos?
            position = scanner.pos
            if scanner.skip(/;/)
              add_statement(result, scanner.string, start, position)
              start = nil
            elsif !skip_space_or_comment?(scanner, rules)
              skip_token(scanner, rules)
              start ||= position
            end
          end
          add_statement(result, scanner.string, start, scanner.pos)
        end

        #: (Array[String] result, String sql, Integer? start, Integer finish) -> Array[String]
        def add_statement(result, sql, start, finish)
          result << sql.byteslice(start, finish - start).rstrip if start
          result
        end

        # Whitespace and comments before a statement are not part of it.
        #
        #: (StringScanner scanner, Dialect rules) -> bool
        def skip_space_or_comment?(scanner, rules)
          return true if scanner.skip(/\s+/) || rules.comments.any? { |comment| scanner.skip(comment) }
          return false unless scanner.skip(%r{/\*})

          rules.nested ? skip_nested_comment(scanner) : (scanner.skip_until(%r{\*/}) || scanner.terminate)
          true
        end

        # An unterminated comment runs to the end.
        #
        #: (StringScanner scanner) -> void
        def skip_nested_comment(scanner)
          depth = 1
          depth += scanner.matched == '/*' ? 1 : -1 while depth.positive? && scanner.skip_until(%r{/\*|\*/})
          scanner.terminate if depth.positive?
        end

        # Skips one string, quoted identifier, dollar-quoted string, word or run of other text. An unterminated quote
        # runs to the end.
        #
        #: (StringScanner scanner, Dialect rules) -> void
        def skip_token(scanner, rules)
          return if rules.tokens.any? { |token| scanner.skip(token) }
          return if rules.dollar && skip_dollar_quoted?(scanner)

          scanner.skip(WORD) || scanner.skip(OTHER) || scanner.getch
        end

        #: (StringScanner scanner) -> bool
        def skip_dollar_quoted?(scanner)
          return false unless (tag = scanner.scan(DOLLAR_TAG))

          scanner.skip_until(/#{Regexp.escape(tag)}/) || scanner.terminate
          true
        end
      end
    end
  end
end
