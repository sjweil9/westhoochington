# Validates the newsletter LLM's JSON before any of it reaches an email.
#
# The whole response is rejected on any violation (no partial accepts); the
# error list is fed back to the LLM for one repair attempt by
# NewsletterContentService. Checks: exact shape and lengths, plain email-safe
# text (no HTML, markdown, links, emails, control or invisible characters,
# template anchors), only {{user:N}} placeholders for this week's members,
# featured sections mention their subjects, and every decimal number cited
# appears in the digest or a query result.
#
# Usage:
#   validator = NewsletterContentValidator.new(sections: [...], allowed_user_ids: [...],
#                                              required_mentions: { high_score: [3] }, known_numbers: [...])
#   errors = validator.errors_for(parsed_json)
class NewsletterContentValidator
  STRING_FIELDS = {
    "high_score" => 600,
    "narrowest" => 600,
    "biggest" => 600,
    "overperformer" => 600,
    "projections" => 600,
    "mir_header" => 120,
    "standings" => 400,
    "record_books_intro" => 300,
    "intro" => 500,
    "words_of_wisdom" => 500
  }.freeze

  ARRAY_FIELDS = {
    "mir_body" => { min: 1, max: 3, length: 400 },
    "movers_and_shakers" => { min: 1, max: 10, length: 400 },
    "robots_think" => { min: 2, max: 5, length: 1200 },
    # Playoff newsletter: one entry per matchup, in digest order. The exact
    # count is set per week via array_limits.
    "championship_matchups" => { min: 1, max: 2, length: 600 },
    "third_place_matchups" => { min: 1, max: 1, length: 600 },
    "irrelevance_matchups" => { min: 1, max: 4, length: 600 },
    "sacko_matchups" => { min: 1, max: 2, length: 600 }
  }.freeze

  ALWAYS_REQUESTED = %w[high_score narrowest biggest projections mir_header mir_body standings
                        movers_and_shakers robots_think].freeze

  MAX_TOTAL_LENGTH = 9000

  FORBIDDEN_PATTERNS = {
    "HTML or angle brackets" => /[<>]/,
    "a link" => %r{https?:|www\.|mailto:|//}i,
    "a domain name" => /\b[a-z0-9-]+\.(?:com|net|org|io|ly|co|gg|app|me|tv|us|info|biz)\b/i,
    "an email address" => /[\w.+-]+@[\w-]+\.\w+/,
    "markdown" => /`|\*\*|__|^\s*#+\s/,
    "a template anchor" => /%\{/,
    "control characters" => /[\u0000-\u0009\u000B-\u001F\u007F]/,
    "invisible or direction-changing characters" => /[​-‏‪-‮⁠-⁤﻿]/
  }.freeze

  TOKEN_PATTERN = /\{\{user:(\d+)\}\}/.freeze
  DECIMAL_PATTERN = /(?<![\d.])\d+\.\d+(?!\d|\.\d)/.freeze

  # JSON schema for output_config.format. Lengths and array sizes are not
  # expressible there (structured outputs ignore them), so they are enforced
  # in #errors_for instead.
  def self.json_schema(sections)
    properties = sections.each_with_object({}) do |field, memo|
      memo[field] = ARRAY_FIELDS.key?(field) ? { type: "array", items: { type: "string" } } : { type: "string" }
    end
    { type: "object", properties: properties, required: sections, additionalProperties: false }
  end

  # array_limits: per-field overrides of ARRAY_FIELDS (e.g. an exact count).
  # required_item_mentions: { field => [[user ids for entry 0], [entry 1], ...] }.
  def initialize(sections:, allowed_user_ids:, required_mentions: {}, known_numbers: [],
                 array_limits: {}, required_item_mentions: {})
    @sections = sections
    @array_limits = ARRAY_FIELDS.merge(array_limits.transform_keys(&:to_s)) { |_field, base, override| base.merge(override) }
    @required_item_mentions = required_item_mentions.transform_keys(&:to_s)
    @allowed_user_ids = allowed_user_ids.map(&:to_i).to_set
    @required_mentions = required_mentions.transform_keys(&:to_s)
    @known_2dp = Set.new
    @known_1dp = Set.new
    known_numbers.each { |number| add_known_number(number) }
  end

  def add_known_number(number)
    value = numeric_value(number)
    return if value.nil?

    @known_2dp << format("%.2f", value.abs)
    @known_1dp << format("%.1f", value.abs)
  end

  def errors_for(parsed)
    return ["Response must be a JSON object."] unless parsed.is_a?(Hash)

    errors = shape_errors(parsed)
    return errors if errors.any?

    @sections.each { |field| errors.concat(field_errors(field, parsed[field])) }
    total = @sections.sum { |field| Array(parsed[field]).sum(&:length) }
    errors << "Total length #{total} exceeds #{MAX_TOTAL_LENGTH} characters." if total > MAX_TOTAL_LENGTH
    errors.concat(mention_errors(parsed))
    errors.concat(item_mention_errors(parsed))
    errors
  end

  private

  def shape_errors(parsed)
    errors = []
    missing = @sections - parsed.keys
    extra = parsed.keys - @sections
    errors << "Missing field(s): #{missing.join(', ')}." if missing.any?
    errors << "Unexpected field(s): #{extra.join(', ')}." if extra.any?
    @sections.each do |field|
      next unless parsed.key?(field)

      if ARRAY_FIELDS.key?(field)
        valid = parsed[field].is_a?(Array) && parsed[field].all? { |item| item.is_a?(String) }
        errors << "#{field} must be an array of strings." unless valid
      elsif !parsed[field].is_a?(String)
        errors << "#{field} must be a string."
      end
    end
    errors
  end

  def field_errors(field, value)
    if ARRAY_FIELDS.key?(field)
      limits = @array_limits[field]
      errors = []
      unless value.size.between?(limits[:min], limits[:max])
        errors << "#{field} must have #{limits[:min]}-#{limits[:max]} entries (got #{value.size})."
      end
      value.each_with_index { |text, idx| errors.concat(text_errors("#{field}[#{idx}]", text, limits[:length])) }
      errors
    else
      text_errors(field, value, STRING_FIELDS.fetch(field))
    end
  end

  def text_errors(label, text, max_length)
    errors = []
    return ["#{label} is empty."] if text.strip.empty?

    errors << "#{label} is #{text.length} characters (max #{max_length})." if text.length > max_length
    FORBIDDEN_PATTERNS.each do |description, pattern|
      errors << "#{label} contains #{description}." if text.match?(pattern)
    end
    errors.concat(token_errors(label, text))
    errors.concat(number_errors(label, text))
    errors
  end

  def token_errors(label, text)
    errors = []
    ids = text.scan(TOKEN_PATTERN).flatten.map(&:to_i)
    unknown = ids.reject { |id| @allowed_user_ids.include?(id) }.uniq
    errors << "#{label} references unknown member token(s): #{unknown.map { |id| "{{user:#{id}}}" }.join(', ')}." if unknown.any?
    if text.gsub(TOKEN_PATTERN, "").match?(/\{\{|\}\}|\{user|user:\d+\}/)
      errors << "#{label} contains a malformed placeholder; use exactly {{user:N}}."
    end
    errors
  end

  def number_errors(label, text)
    unknown = text.scan(DECIMAL_PATTERN).reject { |literal| known_decimal?(literal) }.uniq
    return [] if unknown.empty?

    ["#{label} cites number(s) not found in the digest or query results: #{unknown.join(', ')}. " \
     "Only cite numbers that appear in the data; describe other comparisons in words."]
  end

  def known_decimal?(literal)
    case literal.split(".").last.length
    when 1 then @known_1dp.include?(format("%.1f", literal.to_f))
    when 2 then @known_2dp.include?(format("%.2f", literal.to_f))
    else false
    end
  end

  def mention_errors(parsed)
    @required_mentions.flat_map do |field, user_ids|
      next [] unless parsed.key?(field)

      text = Array(parsed[field]).join(" ")
      missing = Array(user_ids).reject { |id| text.include?("{{user:#{id}}}") }
      missing.any? ? ["#{field} must mention #{missing.map { |id| "{{user:#{id}}}" }.join(' and ')}."] : []
    end
  end

  def item_mention_errors(parsed)
    @required_item_mentions.flat_map do |field, entries|
      next [] unless parsed[field].is_a?(Array)

      entries.each_with_index.flat_map do |user_ids, idx|
        text = parsed[field][idx].to_s
        missing = Array(user_ids).reject { |id| text.include?("{{user:#{id}}}") }
        missing.any? ? ["#{field}[#{idx}] must mention #{missing.map { |id| "{{user:#{id}}}" }.join(' and ')}."] : []
      end
    end
  end

  def numeric_value(number)
    case number
    when Numeric then number.to_f
    when String then number.match?(/\A-?\d+(\.\d+)?\z/) ? number.to_f : nil
    end
  end
end
