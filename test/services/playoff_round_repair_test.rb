require 'test_helper'

class PlayoffRoundRepairTest < ActiveSupport::TestCase
  YEAR = 2032

  setup do
    @a, @b, @c, @d = 4.times.map do |i|
      User.new(email: "repair-#{i}@example.com", password: "password123").tap { |u| u.save!(validate: false) }
    end
    @teams = { 1 => @a.id, 2 => @b.id, 3 => @c.id, 4 => @d.id }
  end

  def row(user, opponent, week, score, opponent_score, finished: false, merged: nil)
    Game.create!(season_year: YEAR, week: week, user: user, opponent_id: opponent.id, active_total: score,
                 opponent_active_total: opponent_score, finished: finished, loaded_second_week_data: merged,
                 projected_total: 100, opponent_projected_total: 100, bench_total: 10, opponent_bench_total: 10)
  end

  def matchup(period, home, away, winner:, home_weeks:, away_weeks:)
    first = period == 14 ? 14 : 16
    { "matchupPeriodId" => period, "winner" => winner,
      "home" => { "teamId" => home, "totalPoints" => home_weeks.sum.round(2),
                  "pointsByScoringPeriod" => { first.to_s => home_weeks[0], (first + 1).to_s => home_weeks[1] } },
      "away" => { "teamId" => away, "totalPoints" => away_weeks.sum.round(2),
                  "pointsByScoringPeriod" => { first.to_s => away_weeks[0], (first + 1).to_s => away_weeks[1] } } }
  end

  def repair(schedule, dry_run: false)
    PlayoffRoundRepair.new(year: YEAR, dry_run: dry_run, schedule: schedule, team_user_ids: @teams).call
  end

  test "rebuilds first-week-only rows into finished two-week totals with the week split" do
    # stored like 2023-2025: first-week scores only, unfinished, plus a stale pre-bracket row
    row(@a, @b, 14, 101.7, 104.78, merged: true)
    row(@b, @a, 14, 104.78, 101.7, merged: true)
    stale = row(@a, @c, 14, 0, 0)
    stale.update_columns(updated_at: 2.days.ago)
    schedule = [matchup(14, 1, 2, winner: "HOME", home_weeks: [101.7, 155.1], away_weeks: [104.78, 125.58])]

    report = repair(schedule)
    game = Game.unscoped.find_by(season_year: YEAR, week: 14, user_id: @a.id)

    assert_equal 256.8, game.active_total
    assert_equal 230.36, game.opponent_active_total
    assert game.finished && game.loaded_second_week_data
    assert game.week_split?
    assert_equal 155.1, game.second_week_active_total
    assert game.won?
    assert_equal 1, report[:deleted_stale]
    assert_equal 2, report[:updated]
    assert_equal 1, Game.unscoped.where(season_year: YEAR, week: 14, user_id: @a.id).count
  end

  test "skips undecided matchups and deletes unfinished second-week phantom rows" do
    row(@c, @d, 16, 90, 80)
    row(@d, @c, 16, 80, 90)
    5.times { row(@c, @d, 15, 0, 0) }
    schedule = [matchup(15, 3, 4, winner: "UNDECIDED", home_weeks: [90, 0], away_weeks: [80, 0])]

    report = repair(schedule)

    assert_equal 1, report[:skipped_undecided]
    assert_equal 5, report[:deleted_second_week]
    assert_equal 0, Game.unscoped.where(season_year: YEAR, week: 15).count
    refute Game.unscoped.find_by(season_year: YEAR, week: 16, user_id: @c.id).finished
  end

  test "never deletes a row that has player lines, and dry run writes nothing" do
    referenced = row(@c, @d, 15, 0, 0)
    player = Player.create!(name: "Repair Test Player")
    referenced.player_games.create!(user_id: @c.id, player: player, points: 1)
    row(@c, @d, 15, 0, 0)

    dry = repair([], dry_run: true)
    assert_equal 1, dry[:deleted_second_week]
    assert_equal 2, Game.unscoped.where(season_year: YEAR, week: 15).count

    report = repair([])
    assert_equal [referenced.id], report[:kept_referenced]
    assert_equal [referenced.id], Game.unscoped.where(season_year: YEAR, week: 15).pluck(:id)
  end

  test "creates a missing round row and leaves the split empty when ESPN has no per-week points" do
    schedule = [matchup(14, 1, 2, winner: "AWAY", home_weeks: [90, 90], away_weeks: [100, 100])]
    schedule.first["home"].delete("pointsByScoringPeriod")

    report = repair(schedule)
    game = Game.unscoped.find_by(season_year: YEAR, week: 14, user_id: @a.id)

    assert_equal 2, report[:created], "one row per side"
    assert_equal 180.0, game.active_total
    refute game.week_split?, "missing first-week data must not produce a split"
    assert_nil game.second_week_active_total
  end

  test "record lists treat the current season's two-week rounds as playoffs without Season rows" do
    job = CalculateStatsJob.new
    assert job.send(:two_game_playoff_years)[YEAR.to_s]
    refute job.send(:two_game_playoff_years)["2014"]
  end
end
