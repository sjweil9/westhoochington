require 'test_helper'
require 'minitest/mock'

class PlayoffNewsletterTest < ActiveSupport::TestCase
  YEAR = 2031

  class StubAdapter < LlmAdapters::BaseAdapter
    attr_reader :calls

    def initialize(responses)
      @responses = Array(responses)
      @calls = []
    end

    def create_message(body, timeout: nil, betas: [])
      @calls << body.merge(messages: body[:messages].dup)
      raise LlmAdapters::ApiError, "stub adapter exhausted" if @responses.empty?

      @responses.shift
    end
  end

  # 12 teams; seed N (1-based) has 12 - N wins over 11 regular season weeks.
  # Seed 6 scores badly in its losses, so it has the lowest points for among
  # seeds 5-9 and is dragged into the Sacko bracket (2026+ rule). Round 1
  # pairs the way ESPN's ladder does then: championship 1v4 2v3,
  # consolation 5v9 7v8, sacko 6v12 10v11.
  setup do
    @previous_url_options = ActionMailer::Base.default_url_options
    ActionMailer::Base.default_url_options = { host: "example.com" }
    @users = 12.times.map do |i|
      User.new(email: "playoff-#{i}@example.com", password: "password123", newsletter: true).tap { |u| u.save!(validate: false) }
    end
    @users.each_with_index do |user, idx|
      wins = 11 - idx
      (1..11).each do |week|
        won = week <= wins
        losing_score = idx == 5 ? 40.0 : 90.0
        create_game(user, @users[(idx + 1) % 12], week, won ? 100.0 : losing_score, won ? 90.0 : 100.0, finished: true)
      end
    end
    @round_one = [[1, 4, 120.0, 100.0], [2, 3, 101.0, 110.0], [5, 9, 95.0, 80.0], [7, 8, 88.0, 99.0],
                  [6, 12, 70.0, 75.0], [10, 11, 105.0, 85.0]]
  end

  teardown do
    ActionMailer::Base.default_url_options = @previous_url_options
  end

  def seed_user(seed)
    @users[seed - 1]
  end

  def tok(user)
    "{{user:#{user.id}}}"
  end

  def create_game(user, opponent, week, score, opponent_score, finished:)
    Game.create!(week: week, season_year: YEAR, finished: finished, started: true, user: user, opponent_id: opponent.id,
                 active_total: score, opponent_active_total: opponent_score, projected_total: 0,
                 opponent_projected_total: 0, bench_total: 0, opponent_bench_total: 0)
  end

  def add_round(week, pairs, finished:)
    pairs.each do |a, b, a_score, b_score|
      create_game(seed_user(a), seed_user(b), week, a_score, b_score, finished: finished)
      create_game(seed_user(b), seed_user(a), week, b_score, a_score, finished: finished)
    end
  end

  def seeds_of(games)
    games.map { |g| [seed_user_index(g.user_id), seed_user_index(g.opponent_id)] }
  end

  def seed_user_index(user_id)
    @users.index { |u| u.id == user_id } + 1
  end

  test "season calendar continues the week count into January" do
    assert_equal 15, SeasonCalendar.last_completed_week(Time.utc(2026, 12, 22, 10, 30))
    assert_equal 16, SeasonCalendar.last_completed_week(Time.utc(2026, 12, 29, 10, 30))
    assert_equal 17, SeasonCalendar.last_completed_week(Time.utc(2027, 1, 5, 10, 30))
    assert_equal 2026, SeasonCalendar.season_year(Time.utc(2027, 1, 5, 10, 30))
    assert_equal 2026, SeasonCalendar.season_year(Time.utc(2026, 12, 22))
  end

  test "current week is the week in play on Sunday/Monday (Central time) and the next week from Tuesday" do
    central = ActiveSupport::TimeZone["America/Chicago"]
    {
      central.local(2026, 9, 10, 19) => 1,   # Thursday opener
      central.local(2026, 9, 13, 12) => 1,   # Sunday of week 1
      central.local(2026, 9, 15, 9) => 2,    # Tuesday after week 1
      central.local(2026, 12, 20, 18) => 15, # Sunday of week 15
      central.local(2026, 12, 21, 21) => 15, # Monday night game (already Tuesday in UTC)
      central.local(2026, 12, 22, 4) => 16,  # Tuesday 4am load
      central.local(2026, 12, 26, 12) => 16,
      central.local(2027, 1, 3, 12) => 17,   # Sunday of week 17, across New Year
      central.local(2027, 1, 5, 4) => 18     # season over
    }.each do |time, week|
      assert_equal week, SeasonCalendar.current_week(time.utc), time.to_s
    end
    assert_equal 15, SeasonCalendar.current_week(Time.utc(2026, 12, 22, 3, 20)), "Monday night in Central"
  end

  test "the hourly live loader never touches a round's second week or the offseason" do
    central = ActiveSupport::TimeZone["America/Chicago"]
    assert_equal 14, SeasonCalendar.live_load_week(central.local(2026, 12, 13, 12).utc)
    assert_nil SeasonCalendar.live_load_week(central.local(2026, 12, 20, 12).utc), "week 15 = round 1, week 2"
    assert_equal 16, SeasonCalendar.live_load_week(central.local(2026, 12, 23, 12).utc)
    assert_nil SeasonCalendar.live_load_week(central.local(2026, 12, 30, 12).utc), "week 17 = round 2, week 2"
    assert_nil SeasonCalendar.live_load_week(central.local(2027, 1, 6, 12).utc), "season over"
    assert_nil SeasonCalendar.live_load_week(central.local(2026, 8, 20, 12).utc), "preseason"
  end

  test "round 1 brackets follow the lowest points-for sacko rule, not seeds 9-12" do
    add_round(14, @round_one, finished: false)
    bracket = PlayoffBracket.new(year: YEAR, week: 14)

    assert_equal [6, 10, 11, 12].map { |s| seed_user(s).id }.to_set, bracket.sacko_ids
    groups = bracket.games_by_group
    assert_equal [[1, 4], [2, 3]], seeds_of(groups[:championship])
    assert_equal [[5, 9], [7, 8]], seeds_of(groups[:irrelevance])
    assert_equal [[6, 12], [10, 11]], seeds_of(groups[:sacko])
    assert_equal 1, bracket.round
    refute bracket.round_complete?
  end

  test "round 1 ignores stale duplicate rows from the hourly loader" do
    add_round(14, @round_one, finished: false)
    stale = create_game(seed_user(7), seed_user(9), 14, 1.0, 2.0, finished: false)
    stale.update_columns(updated_at: 2.days.ago)

    assert_equal [[7, 8]], seeds_of(PlayoffBracket.new(year: YEAR, week: 15).games_by_group[:irrelevance]).select { |s| s.include?(7) }
  end

  test "round 2 is classified from round 1 results" do
    add_round(14, @round_one, finished: true)
    # winners: 1, 3 (championship); 5, 8 (consolation); 12, 10 (escape sacko); losers 6 and 11 play the Sacko
    add_round(16, [[1, 3, 130.0, 120.0], [2, 4, 90.0, 95.0], [5, 8, 1.0, 2.0], [7, 9, 3.0, 4.0],
                   [10, 12, 5.0, 6.0], [6, 11, 7.0, 8.0]], finished: false)
    groups = PlayoffBracket.new(year: YEAR, week: 16).games_by_group

    assert_equal [[1, 3]], seeds_of(groups[:championship])
    assert_equal [[2, 4]], seeds_of(groups[:third_place])
    assert_equal [[6, 11]], seeds_of(groups[:sacko])
    assert_equal [[5, 8], [7, 9], [10, 12]], seeds_of(groups[:irrelevance])
  end

  test "post-round digest has the week-by-week split and flags a blown first-week lead" do
    add_round(14, @round_one, finished: true)
    # seed 1 won the round 120-100 but trailed 50-60 after week one; seed 2 led 70-40 and lost 101-110
    game_1 = Game.unscoped.find_by(season_year: YEAR, week: 14, user_id: seed_user(1).id)
    game_1.update!(first_week_active_total: 50.0, first_week_opponent_active_total: 60.0, loaded_second_week_data: true)
    game_2 = Game.unscoped.find_by(season_year: YEAR, week: 14, user_id: seed_user(2).id)
    game_2.update!(first_week_active_total: 70.0, first_week_opponent_active_total: 40.0, loaded_second_week_data: true)

    assert_equal 70.0, game_1.second_week_active_total
    digest = PlayoffNewsletterDigestBuilder.new(bracket: PlayoffBracket.new(year: YEAR, week: 15)).build
    first, second = digest[:matchups][:championship][:games]

    assert_equal tok(seed_user(4)), first[:by_week][:first_week][:leader]
    assert first[:by_week][:first_week_leader_lost]
    assert_equal 10.0, first[:by_week][:first_week][:margin]
    assert_equal({ higher_seed: 31.0, lower_seed: 70.0, margin: 39.0 }, second[:by_week][:second_week])
    assert second[:by_week][:first_week_leader_lost]
    assert_nil digest[:matchups][:sacko][:games].first[:by_week], "no snapshot means no split"
    assert_nil PlayoffNewsletterDigestBuilder.new(bracket: PlayoffBracket.new(year: YEAR, week: 14))
                                             .build[:matchups][:championship][:games].first[:by_week]
  end

  test "before 2026 the sacko bracket is seeds 9-12" do
    bracket = PlayoffBracket.new(year: YEAR, week: 14)
    bracket.seeds # memoize this season's seeds, then apply the old rule to them
    bracket.instance_variable_set(:@year, 2025)

    assert_equal [9, 10, 11, 12].map { |s| seed_user(s).id }.to_set, bracket.sacko_ids
  end

  test "playoff LLM content: one blurb per matchup naming both teams, then rendered by the mailer" do
    add_round(14, @round_one, finished: false)
    content = {
      "intro" => "Semifinal week one is in the books.",
      "championship_matchups" => ["#{tok(seed_user(1))} leads #{tok(seed_user(4))}.", "#{tok(seed_user(3))} leads #{tok(seed_user(2))}."],
      "irrelevance_matchups" => ["#{tok(seed_user(5))} over #{tok(seed_user(9))}.", "#{tok(seed_user(8))} over #{tok(seed_user(7))}."],
      "sacko_matchups" => ["#{tok(seed_user(12))} over #{tok(seed_user(6))}.", "#{tok(seed_user(10))} over #{tok(seed_user(11))}."],
      "words_of_wisdom" => "Start your studs.",
      "robots_think" => ["One.", "Two."]
    }
    adapter = StubAdapter.new([{ "stop_reason" => "end_turn", "usage" => {},
                                 "content" => [{ "type" => "text", "text" => content.to_json }] }])
    LlmAdapters.stub(:default, adapter) do
      mail = UserNotificationsMailer.send_playoff_newsletter(["a@example.com"], 14, YEAR, true)
      body = mail.body.to_s

      assert_equal "[PREVIEW] Weekly Westhoochington - #{YEAR} Playoffs - Round 1, Week 1", mail.subject
      assert_includes body, "The Sacko Bowl"
      assert_includes body, "Start your studs."
      assert_includes body, "What the robots think"
      refute_includes body, "Preview note"
      refute_includes body, "Movers and Shakers"
    end
    schema = adapter.calls.first.dig(:output_config, :format, :schema)
    assert_equal %w[intro championship_matchups irrelevance_matchups sacko_matchups words_of_wisdom robots_think],
                 schema[:required]
    assert_match(/PLAYOFF edition/, adapter.calls.first[:system].first[:text])
  end

  test "playoff validator rejects a matchup blurb that skips one of its teams" do
    validator = NewsletterContentValidator.new(
      sections: %w[sacko_matchups], allowed_user_ids: [1, 2, 3, 4],
      array_limits: { "sacko_matchups" => { min: 2, max: 2 } },
      required_item_mentions: { "sacko_matchups" => [[1, 2], [3, 4]] }
    )
    errors = validator.errors_for("sacko_matchups" => ["{{user:1}} and {{user:2}}", "{{user:3}} alone"])

    assert_equal ["sacko_matchups[1] must mention {{user:4}}."], errors
    assert_includes validator.errors_for("sacko_matchups" => ["{{user:1}} {{user:2}}"]).first, "must have 2-2 entries"
  end

  test "falls back to templates when the LLM fails, including the post-round week" do
    add_round(14, @round_one, finished: true)
    LlmAdapters.stub(:default, StubAdapter.new([])) do
      mail = UserNotificationsMailer.send_playoff_newsletter(["a@example.com"], 15, YEAR, true)
      body = mail.body.to_s

      assert_equal "[PREVIEW] Weekly Westhoochington - #{YEAR} Playoffs - Round 1, Week 2", mail.subject
      assert_includes body, "Championship Rounds"
      assert_includes body, "Movers and Shakers"
      assert_includes body, "Preview note: LLM content fell back to templates"
    end
  end
end
