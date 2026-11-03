require 'test_helper'

class NewsletterContentValidatorTest < ActiveSupport::TestCase
  SECTIONS = NewsletterContentValidator::ALWAYS_REQUESTED

  def validator(required_mentions: {}, known_numbers: [142.36, 98.1, 7])
    NewsletterContentValidator.new(
      sections: SECTIONS,
      allowed_user_ids: [1, 2, 3],
      required_mentions: required_mentions,
      known_numbers: known_numbers
    )
  end

  def valid_content(overrides = {})
    {
      "high_score" => "{{user:1}} dropped 142.36 on {{user:2}} and did not even say sorry.",
      "narrowest" => "{{user:2}} lost a heartbreaker to {{user:3}}.",
      "biggest" => "{{user:1}} buried {{user:2}}.",
      "projections" => "{{user:3}} laughed at the projections.",
      "mir_header" => "Matchup Independent Rankings",
      "mir_body" => ["The MIR table does not care about your schedule."],
      "standings" => "Here is where everybody stands.",
      "movers_and_shakers" => ["Nobody changed history this week."],
      "robots_think" => ["The robots noticed {{user:1}} is 5-2.", "We remain unimpressed by {{user:2}}."]
    }.merge(overrides)
  end

  test "accepts well-formed content" do
    assert_empty validator.errors_for(valid_content)
  end

  test "builds a strict json schema for the requested sections" do
    schema = NewsletterContentValidator.json_schema(%w[high_score robots_think])

    assert_equal false, schema[:additionalProperties]
    assert_equal %w[high_score robots_think], schema[:required]
    assert_equal "string", schema[:properties]["high_score"][:type]
    assert_equal "array", schema[:properties]["robots_think"][:type]
  end

  test "rejects missing and unexpected fields" do
    content = valid_content.except("standings").merge("bonus" => "hi")
    errors = validator.errors_for(content)

    assert(errors.any? { |e| e.include?("Missing field(s): standings") })
    assert(errors.any? { |e| e.include?("Unexpected field(s): bonus") })
  end

  test "rejects wrong types" do
    errors = validator.errors_for(valid_content("robots_think" => "one big string"))

    assert(errors.any? { |e| e.include?("robots_think must be an array of strings") })
  end

  test "rejects non-object responses" do
    assert_equal ["Response must be a JSON object."], validator.errors_for(["nope"])
  end

  test "rejects html, links, emails, markdown, anchors and invisible characters" do
    {
      "<script>alert(1)</script>" => "HTML",
      "visit https://evil.example" => "a link",
      "go to evil.com now" => "a domain name",
      "email me at a@b.co" => "an email address",
      "this is **bold**" => "markdown",
      "hello %{player}" => "a template anchor",
      "sneaky‮text" => "invisible",
      "tab\there" => "control characters"
    }.each do |text, expected|
      errors = validator.errors_for(valid_content("standings" => text))
      assert(errors.any? { |e| e.start_with?("standings") && e.include?(expected) }, "expected #{expected} error for #{text.inspect}: #{errors}")
    end
  end

  test "rejects tokens for users outside the allowed set and malformed tokens" do
    errors = validator.errors_for(valid_content("standings" => "{{user:99}} and {{ user:1 }}"))

    assert(errors.any? { |e| e.include?("unknown member token(s): {{user:99}}") })
    assert(errors.any? { |e| e.include?("malformed placeholder") })
  end

  test "rejects decimal numbers that are not in the data, including at sentence end" do
    errors = validator.errors_for(valid_content("standings" => "They scored 131.07."))

    assert(errors.any? { |e| e.include?("not found in the digest or query results: 131.07") })
  end

  test "accepts known numbers at the data's rounding or one decimal place" do
    assert_empty validator.errors_for(valid_content("standings" => "142.36 beat 98.1, or call it 142.4."))
  end

  test "numbers added later, e.g. from query results, become citable" do
    v = validator
    v.add_known_number("131.07")

    assert_empty v.errors_for(valid_content("standings" => "They scored 131.07."))
  end

  test "requires featured sections to mention their subjects" do
    v = validator(required_mentions: { high_score: [1], narrowest: [2, 3], movers_and_shakers: [3] })
    errors = v.errors_for(valid_content("high_score" => "Someone scored a lot."))

    assert(errors.any? { |e| e == "high_score must mention {{user:1}}." })
    assert(errors.any? { |e| e == "movers_and_shakers must mention {{user:3}}." })
    assert(errors.none? { |e| e.start_with?("narrowest") })
  end

  test "enforces lengths and array sizes" do
    errors = validator.errors_for(valid_content("high_score" => "{{user:1}} " + ("a" * 700), "robots_think" => ["just one"]))

    assert(errors.any? { |e| e.include?("high_score is") && e.include?("max 600") })
    assert(errors.any? { |e| e.include?("robots_think must have 2-5 entries") })
  end
end
