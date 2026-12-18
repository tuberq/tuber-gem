# frozen_string_literal: true

require 'time'

class Tuber
  # Reads the body of an OK reply. Every one the server sends is flat YAML:
  # `key: value` lines (stats, stats-job, stats-tube, stats-group, stats-con,
  # stats-rate, stats-idp) or `- item` lines (list-tubes, list-tubes-watched,
  # list-cons, list-rates, list-groups, list-jobs, list-reserved), after a
  # `---` line. A few of stats-tube's values, from tuber 0.25.0, are maps of
  # numbers, such as `{0.5: 9, 30: 38}`, and stats-group's buried-jobs, from
  # tuber 0.34.1, is a list of them, such as `[42, 57]`. Also reads the
  # `key=value` words tuber puts on a RESERVED line (see .reserve_fields) and
  # a con-set or rate-set reply (see .words).
  #
  # A YAML loader guesses each bare value's type, so a key `12345` came back
  # an Integer, `yes` came back true and `2026-12-09` raised. This reads each
  # value by how the server writes it instead, and returns text as it was
  # sent.
  #
  # @api private
  module ReplyBody
    # Fields that are text whatever they look like, by command. Servers up to
    # tuber 0.17 send some of these without quotes, so a digits-only key would
    # otherwise read as a number. Only the command says which they are: `id`
    # is the job's number in stats-job, and the server's hex instance id in
    # stats.
    TEXT_FIELDS = {
      'stats' => %w[id name hostname os platform version].freeze,
      'stats-job' => %w[tube state idempotency-key group after-group concurrency-key rate-key
                       bury-reason].freeze,
      'stats-tube' => %w[name].freeze,
      'stats-group' => %w[name].freeze,
      'stats-con' => %w[key].freeze,
      'stats-rate' => %w[key].freeze,
      'stats-idp' => %w[tube key state].freeze,
    }.freeze

    # Fields that are times, whichever reply they're in.
    TIME_FIELDS = %w[buried-at].freeze

    # Fields that are lists of keys, with commas between them, which no key
    # can have in it.
    LIST_FIELDS = %w[groups].freeze

    INTEGER = /\A-?\d+\z/
    FLOAT = /\A-?\d+\.\d+\z/
    NUMBER = /-?\d+(?:\.\d+)?/
    # A map of numbers, as `{}` or `{0.5: 9, 30: 38}`.
    MAP = /\A\{(?:#{NUMBER}: #{NUMBER}(?:, #{NUMBER}: #{NUMBER})*)?\}\z/
    # A list of numbers, as `[]` or `[42, 57]`.
    LIST = /\A\[(?:#{NUMBER}(?:, #{NUMBER})*)?\]\z/

    # @param [String] command The command the body answers, e.g. "stats-job 5"
    # @param [String] body The reply body
    # @return [Hash{String => String, Integer, Float, Boolean, Hash, Array, nil}, Array<String>]
    #   A Hash for `key: value` lines, an Array of Strings for `- item` lines
    # @example
    #   ReplyBody.parse("stats-job 5", "---\nid: 5\nidempotency-key: 2026-12-09\n")
    #     # => { "id" => 5, "idempotency-key" => "2026-12-09" }
    def self.parse(command, body)
      verb = command.to_s[/\A\S*/]
      text_fields = TEXT_FIELDS.fetch(verb, [])
      items = nil
      fields = nil

      body.each_line do |line|
        line = line.chomp
        next if line.empty? || line == '---'

        if line.start_with?('- ')
          (items ||= []) << (text(line[2..-1].strip) || '')
        elsif line.include?(':')
          key, raw = line.split(':', 2)
          raw = raw.strip
          (fields ||= {})[key] = field(key, raw, text_fields)
        end
      end

      items || fields || (verb.start_with?('list-') ? [] : {})
    end

    # Reads the fields after the byte count of a RESERVED line, which tuber
    # sends once the connection has asked with `reserve-meta on`: the job's
    # stats-job keys and values, as `key=value` words. Each is split at its
    # first `=`, and typed as stats-job's body would be, so a key that looks
    # like a number or a date stays text.
    #
    # The server may add keys, and doesn't keep them in any order. Every one
    # is kept, under the name it was sent with.
    #
    # @param [Array<String>] words The line's words after the byte count
    # @return [Hash{String => String, Integer}, nil] nil when there are none
    # @example
    #   ReplyBody.reserve_fields(%w[tube=fetch pri=100 group=2026-12-09])
    #     # => { "tube" => "fetch", "pri" => 100, "group" => "2026-12-09" }
    def self.reserve_fields(words)
      self.words(words, TEXT_FIELDS['stats-job'])
    end

    # Reads `key=value` words, each split at its first `=` and typed as a
    # `key: value` value would be, except that a key in +text_fields+ stays
    # text. A word without an `=` is skipped.
    #
    # @param [Array<String>] words The words
    # @param [Array<String>] text_fields Keys whose values are text
    # @return [Hash{String => String, Integer}, nil] nil when there are none
    # @example
    #   ReplyBody.words(%w[limit=4 interval=500]) # => { "limit" => 4, "interval" => 500 }
    def self.words(words, text_fields = [])
      fields = nil
      words.each do |word|
        key, raw = word.split('=', 2)
        next if raw.nil? || key.empty?

        (fields ||= {})[key] = field(key, raw, text_fields)
      end
      fields
    end

    # Reads list-jobs' and list-reserved's lines: a job's id, then its stats
    # as reserve-meta's `key=value` words.
    #
    # @param [Array<String>] items The lines, as .parse returns them
    # @return [Array<Tuber::StatStruct>]
    # @example
    #   ReplyBody.jobs(["42 tube=fetch pri=100"]).first.pri # => 100
    def self.jobs(items)
      items.map do |item|
        id, *words = item.split(' ')
        StatStruct.from_hash({ 'id' => value(id) }.merge(reserve_fields(words) || {}))
      end
    end

    # A field's value, by its key where that says what it is.
    def self.field(key, raw, text_fields)
      if text_fields.include?(key) then text(raw)
      elsif TIME_FIELDS.include?(key) then time(raw)
      elsif LIST_FIELDS.include?(key) then text(raw).to_s.split(',')
      else value(raw)
      end
    end

    # One `key: value` value, by how the server writes it. A map of numbers
    # is a Hash in the order sent, its keys and values each an Integer or a
    # Float as they're written: `{0.5: 9, 30: 38}` is { 0.5 => 9, 30 => 38 }.
    # A list of numbers is an Array, in the order sent: `[42, 57]` is
    # [42, 57], and `[]` is [].
    #
    # @param [String] value The value as sent, without surrounding spaces
    # @return [String, Integer, Float, Boolean, Hash{Numeric => Numeric}, Array<Numeric>, nil]
    def self.value(value)
      case value
      when INTEGER then value.to_i
      when FLOAT then value.to_f
      when 'true' then true
      when 'false' then false
      when MAP then value[1..-2].split(', ').to_h { |pair| pair.split(': ').map { |n| self.value(n) } }
      when LIST then value[1..-2].split(', ').map { |n| self.value(n) }
      else text(value)
      end
    end

    # A value that is text: the quotes taken off a quoted one, and any \" and
    # \\ in it turned back. tuber doesn't send those escapes (tuberq/tuber#9
    # sends a ? for a character that would need one), but reading them back
    # costs nothing. Empty, quoted or not, is nil.
    #
    # @param [String] value The value as sent, without surrounding spaces
    # @return [String, nil]
    def self.text(value)
      if value.length >= 2 && value.start_with?('"') && value.end_with?('"')
        value = value[1..-2].gsub(/\\(["\\])/) { $1 }
      end
      value.empty? ? nil : value
    end

    # A time in RFC 3339, quoted or not, to the nanosecond if it was sent so.
    # It's left as text if it isn't one: better raw than an error.
    #
    # @param [String] value The value as sent, without surrounding spaces
    # @return [Time, String, nil] nil for an empty one
    def self.time(value)
      value = text(value)
      value && Time.iso8601(value)
    rescue ArgumentError
      value
    end
  end
end
