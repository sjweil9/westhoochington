# Writes the weekly newsletter's prose with the LLM.
#
# Backend only: called from UserNotificationsMailer#send_newsletter, which
# only the `newsletter:send` / `newsletter:preview` rake tasks invoke. There
# is no route, controller, or Discord command for it — keep it that way.
#
# Flow: NewsletterDigestBuilder → NewsletterPromptBuilder → Sonnet with a
# capped read-only `run_query` tool (QuerySqlValidator + ReadonlySqlRunner)
# and a JSON-schema response format → NewsletterContentValidator. A failed
# validation gets ONE repair round-trip with the errors fed back. Any other
# failure returns a failed Result; the mailer then falls back to the
# template messages, so the newsletter always sends.
#
# The message history is append-only: assistant turns (thinking blocks
# included) are passed back exactly as returned, which Sonnet 5.5 requires.
#
# Playoff weeks (14-17) pass a PlayoffBracket: the digest, requested sections
# and prompt switch to the playoff newsletter (one blurb per matchup, grouped
# by bracket).
#
# Usage:
#   result = NewsletterContentService.new(week: 7, year: 2026, featured: { ... }).call
#   result = NewsletterContentService.new(week: 15, year: 2026, featured: { trend_breakers: ... },
#                                         playoff_bracket: PlayoffBracket.new(year: 2026, week: 15)).call
#   result.success? # => true
#   result.sections # => { "high_score" => "...", "robots_think" => [...], ... }
class NewsletterContentService
  MODEL = "claude-sonnet-5-5".freeze
  EFFORT = "high".freeze
  MAX_TOKENS = 16_000
  REQUEST_TIMEOUT = 240
  BETAS = ["server-side-fallback-2026-07-01"].freeze

  MAX_QUERIES = 5
  MAX_TURNS = 10
  MAX_REPAIR_ATTEMPTS = 1
  MAX_API_RETRIES = 1
  MAX_RESULT_ROWS = 25
  MAX_RESULT_CHARS = 8000
  STATEMENT_TIMEOUT_MS = 5000

  RUN_QUERY_TOOL = {
    name: "run_query",
    description: "Run one read-only PostgreSQL SELECT against the league database and return up to " \
                 "#{MAX_RESULT_ROWS} rows as JSON. Use for historical context the digest lacks.",
    strict: true,
    input_schema: {
      type: "object",
      properties: {
        sql: { type: "string", description: "A single SELECT/WITH statement with a LIMIT of 25 or less." },
        purpose: { type: "string", description: "One short sentence: what you are looking for." }
      },
      required: %w[sql purpose],
      additionalProperties: false
    }
  }.freeze

  class Failure < StandardError; end

  Result = Struct.new(:sections, :failure_reason, keyword_init: true) do
    def success?
      failure_reason.nil?
    end
  end

  PLAYOFF_MATCHUP_FIELDS = PlayoffBracket::GROUPS.index_with { |group| "#{group}_matchups" }.freeze
  FINAL_PLAYOFF_WEEK = 17

  def initialize(week:, year:, featured:, llm_adapter: nil, playoff_bracket: nil)
    @playoff_bracket = playoff_bracket
    @week = week.to_i
    @year = year.to_i
    @featured = featured
    @llm_adapter = llm_adapter || LlmAdapters.default
    @queries_run = 0
  end

  def call
    digest = digest_builder.build
    @validator = NewsletterContentValidator.new(
      sections: sections,
      allowed_user_ids: User.pluck(:id),
      required_mentions: required_mentions,
      known_numbers: numbers_in(digest),
      array_limits: playoff_array_limits,
      required_item_mentions: playoff_item_mentions
    )
    system_prompt = NewsletterPromptBuilder.new(year: @year, max_queries: MAX_QUERIES,
                                                playoffs: playoff?).system_prompt
    messages = [{ role: "user", content: user_message(digest) }]

    Result.new(sections: run_loop(system_prompt, messages))
  rescue Failure, LlmAdapters::ApiError => e
    Rails.logger.warn("[Newsletter] LLM content failed, falling back to templates: #{e.message.truncate(500)}")
    Result.new(failure_reason: e.message.truncate(500))
  rescue StandardError => e
    Rails.logger.error("[Newsletter] Unexpected error, falling back to templates: #{e.class}: #{e.message}\n" \
                       "#{e.backtrace&.first(10)&.join("\n")}")
    Result.new(failure_reason: "#{e.class}: #{e.message}".truncate(500))
  end

  # Fields requested from the LLM this week; mirrors what the template shows.
  def sections
    return playoff_sections if playoff?

    @sections ||= begin
      fields = NewsletterContentValidator::ALWAYS_REQUESTED.dup
      fields << "overperformer" if @featured[:overperformer]
      fields << "record_books_intro" if Array(@featured[:record_setters]&.values).flatten.any?
      fields
    end
  end

  private

  def playoff?
    @playoff_bracket.present?
  end

  def digest_builder
    @digest_builder ||= if playoff?
                          PlayoffNewsletterDigestBuilder.new(bracket: @playoff_bracket, featured: @featured)
                        else
                          NewsletterDigestBuilder.new(week: @week, year: @year, featured: @featured)
                        end
  end

  # intro, one blurb per matchup in each non-empty bracket group, movers and
  # shakers once a round is over, words of wisdom while games remain, robots.
  def playoff_sections
    @sections ||= begin
      fields = ["intro"]
      digest_builder.matchup_pairs_by_group.each do |group, pairs|
        fields << PLAYOFF_MATCHUP_FIELDS.fetch(group) if pairs.any?
      end
      fields << "movers_and_shakers" if @playoff_bracket.round_complete?
      fields << "words_of_wisdom" unless @week == FINAL_PLAYOFF_WEEK
      fields << "robots_think"
    end
  end

  def playoff_array_limits
    return {} unless playoff?

    digest_builder.matchup_pairs_by_group.each_with_object({}) do |(group, pairs), memo|
      memo[PLAYOFF_MATCHUP_FIELDS.fetch(group)] = { min: pairs.size, max: pairs.size } if pairs.any?
    end
  end

  def playoff_item_mentions
    return {} unless playoff?

    digest_builder.matchup_pairs_by_group.each_with_object({}) do |(group, pairs), memo|
      memo[PLAYOFF_MATCHUP_FIELDS.fetch(group)] = pairs if pairs.any?
    end
  end

  def run_loop(system_prompt, messages)
    repairs = 0

    MAX_TURNS.times do
      response = call_llm(system_prompt, messages)
      content = Array(response["content"])
      messages << { role: "assistant", content: content }

      case response["stop_reason"]
      when "tool_use"
        messages << { role: "user", content: tool_results(content) }
      when "end_turn"
        parsed = parse_json(content)
        errors = parsed ? @validator.errors_for(parsed) : ["Response was not a single valid JSON object."]
        return parsed if errors.empty?

        repairs += 1
        raise Failure, "Validation failed: #{errors.join(' ')}" if repairs > MAX_REPAIR_ATTEMPTS

        Rails.logger.info("[Newsletter] Requesting repair: #{errors.join(' ').truncate(500)}")
        messages << { role: "user", content: repair_message(errors) }
      when "refusal"
        raise Failure, "Model declined (#{response.dig('stop_details', 'category') || 'no category'})"
      when "max_tokens"
        raise Failure, "Response hit max_tokens"
      else
        raise Failure, "Unexpected stop_reason: #{response['stop_reason'].inspect}"
      end
    end

    raise Failure, "No newsletter after #{MAX_TURNS} turns"
  end

  def call_llm(system_prompt, messages)
    attempts = 0
    begin
      attempts += 1
      response = @llm_adapter.create_message(request_body(system_prompt, messages),
                                             timeout: REQUEST_TIMEOUT, betas: BETAS)
      log_usage(response)
      response
    rescue LlmAdapters::ApiError => e
      raise if attempts > MAX_API_RETRIES

      Rails.logger.warn("[Newsletter] LLM call failed, retrying: #{e.message.truncate(300)}")
      retry
    end
  end

  def request_body(system_prompt, messages)
    {
      model: MODEL,
      max_tokens: MAX_TOKENS,
      thinking: { type: "adaptive" },
      output_config: {
        effort: EFFORT,
        format: { type: "json_schema", schema: NewsletterContentValidator.json_schema(sections) }
      },
      fallbacks: "default",
      cache_control: { type: "ephemeral" },
      system: [{ type: "text", text: system_prompt }],
      tools: [RUN_QUERY_TOOL],
      messages: messages
    }
  end

  def user_message(digest)
    <<~MESSAGE.strip
      Here is the digest for #{playoff? ? "playoff " : ""}week #{@week} of the #{@year} season.

      <week_digest>
      #{digest.to_json}
      </week_digest>

      Research anything you need with run_query (at most #{MAX_QUERIES} queries),
      then respond with the newsletter JSON containing exactly these fields:
      #{sections.join(', ')}.
    MESSAGE
  end

  def repair_message(errors)
    <<~MESSAGE.strip
      Your newsletter JSON failed validation:
      #{errors.map { |error| "- #{error}" }.join("\n")}

      Fix every problem and respond again with the complete newsletter JSON.
      Do not run more queries.
    MESSAGE
  end

  def parse_json(content)
    text = content.select { |block| block["type"] == "text" }.map { |block| block["text"] }.join
    parsed = JSON.parse(text)
    parsed.is_a?(Hash) ? parsed : nil
  rescue JSON::ParserError
    nil
  end

  # Every tool_use block gets a tool_result in one user message, failed
  # queries included (is_error), so the model can correct course.
  def tool_results(content)
    content.select { |block| block["type"] == "tool_use" }.map do |block|
      output, error = run_tool(block)
      { type: "tool_result", tool_use_id: block["id"], content: output, is_error: error }
    end
  end

  def run_tool(block)
    return ["Unknown tool #{block['name'].to_s.truncate(40)}. The only tool is run_query.", true] unless block["name"] == "run_query"
    if @queries_run >= MAX_QUERIES
      return ["Query limit reached (#{MAX_QUERIES}). Write the newsletter now with what you have.", true]
    end

    @queries_run += 1
    sql = block.dig("input", "sql").to_s
    QuerySqlValidator.validate!(sql)
    started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
    rows = ReadonlySqlRunner.run(sql, timeout_ms: STATEMENT_TIMEOUT_MS).first(MAX_RESULT_ROWS)
    duration_ms = ((Process.clock_gettime(Process::CLOCK_MONOTONIC) - started) * 1000).round
    Rails.logger.info("[Newsletter] query purpose=#{block.dig('input', 'purpose').to_s.truncate(100)} " \
                      "sql=#{sql.truncate(300)} rows=#{rows.size} duration_ms=#{duration_ms}")
    numbers_in(rows).each { |number| @validator.add_known_number(number) }
    [rows.to_json.truncate(MAX_RESULT_CHARS), false]
  rescue QuerySqlValidator::InvalidQueryError => e
    ["Query rejected: #{e.message}", true]
  rescue ActiveRecord::StatementInvalid, PG::Error => e
    Rails.logger.info("[Newsletter] query failed: #{e.message.lines.first.to_s.strip.truncate(200)}")
    ["Query failed: #{e.message.lines.first(3).join(' ').strip.truncate(500)}", true]
  end

  def required_mentions
    mentions = {
      "high_score" => [@featured[:high_score]&.user_id],
      "narrowest" => [@featured[:narrowest]&.user_id, @featured[:narrowest]&.opponent_id],
      "biggest" => [@featured[:largest]&.user_id, @featured[:largest]&.opponent_id],
      "projections" => [@featured[:outprojector]&.id],
      "overperformer" => [@featured[:overperformer]&.id],
      "movers_and_shakers" => (@featured[:trend_breakers] || {}).values.flatten.map(&:user_id)
    }
    mentions.transform_values { |ids| ids.compact.uniq }.select { |field, ids| sections.include?(field) && ids.any? }
  end

  def numbers_in(value)
    case value
    when Hash then value.values.flat_map { |v| numbers_in(v) }
    when Array then value.flat_map { |v| numbers_in(v) }
    when Numeric then [value]
    when String then value.match?(/\A-?\d+(\.\d+)?\z/) ? [value] : []
    else []
    end
  end

  def log_usage(response)
    usage = response["usage"] || {}
    Rails.logger.info(
      "[Newsletter] llm model=#{response['model']} stop=#{response['stop_reason']} " \
      "input=#{usage['input_tokens']} cache_read=#{usage['cache_read_input_tokens']} " \
      "cache_write=#{usage['cache_creation_input_tokens']} output=#{usage['output_tokens']}"
    )
  end
end
