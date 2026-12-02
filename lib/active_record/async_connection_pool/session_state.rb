# typed: true
# frozen_string_literal: true

require 'strscan'

module ActiveRecord
  module AsyncConnectionPool
    # Splits SQL into statements so handlers can tell whether any of them leaves state in the database session.
    # Quoted text and comments are skipped, so a `;` or a keyword inside them is not mistaken for a statement.
    module SessionState
      # A `$tag$` delimiter. A `$` that follows an identifier character is part of the identifier, and `$1` is a
      # positional parameter, so neither opens a dollar-quoted string.
      DOLLAR_TAG = /(?<![\p{Alnum}_$])\$(?:[\p{Alpha}_][\p{Alnum}_]*)?\$/
      # Everything up to the next character that can start a token the scanner cares about.
      PLAIN = %r{[^;'"$/-]+}
      # Without these there is one statement and no comment to strip.
      SPLITTING = %r{;|--|/\*}

      @anchored = Concurrent::Map.new

      class << self
        # The statements in `sql`, split on `;` outside quotes and comments, each stripped of leading comments and
        # whitespace. Empty statements are dropped.
        #
        #: (String sql) -> Array[String]
        def statements(sql)
          return [sql.strip].reject(&:empty?) unless sql.match?(SPLITTING)

          scan(StringScanner.new(sql))
        end

        # Whether any statement in `sql` starts with one of the patterns, ignoring case. A string pattern matches
        # literally.
        #
        #: (String sql, Array[Regexp | String] patterns) -> bool
        def matches?(sql, patterns)
          anchored = patterns.map { |pattern| anchor(pattern) }
          statements(sql).any? { |statement| anchored.any? { |pattern| pattern.match?(statement) } }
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

        #: (StringScanner scanner) -> Array[String]
        def scan(scanner)
          result = [] #: Array[String]
          start = nil #: Integer?
          until scanner.eos?
            position = scanner.pos
            if scanner.skip(/;/)
              add_statement(result, scanner.string, start, position)
              start = nil
            elsif !skip_space_or_comment?(scanner)
              skip_token(scanner)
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
        #: (StringScanner scanner) -> bool
        def skip_space_or_comment?(scanner)
          if scanner.skip(/\s+/)
            true
          elsif scanner.skip(/--/)
            scanner.skip(/[^\n]*/)
            true
          elsif scanner.skip(%r{/\*})
            skip_block_comment(scanner)
            true
          else
            false
          end
        end

        # PostgreSQL block comments nest. An unterminated one runs to the end.
        #
        #: (StringScanner scanner) -> void
        def skip_block_comment(scanner)
          depth = 1
          depth += scanner.matched == '/*' ? 1 : -1 while depth.positive? && scanner.skip_until(%r{/\*|\*/})
          scanner.terminate if depth.positive?
        end

        # Skips one quoted string, quoted identifier, dollar-quoted string, or run of plain text. An unterminated
        # quote runs to the end.
        #
        #: (StringScanner scanner) -> void
        def skip_token(scanner)
          if scanner.skip(/'(?:[^']|'')*'?/) || scanner.skip(/"(?:[^"]|"")*"?/) || scanner.skip(PLAIN)
            nil
          elsif (tag = scanner.scan(DOLLAR_TAG))
            scanner.skip_until(/#{Regexp.escape(tag)}/) || scanner.terminate
          else
            scanner.getch
          end
        end
      end
    end
  end
end
