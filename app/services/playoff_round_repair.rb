# Rebuilds a season's two-week playoff round rows (2021+ format: one games
# row per team per round, at weeks 14 and 16) from ESPN's schedule, which
# keeps each matchup's final totalPoints and pointsByScoringPeriod.
#
# For every DECIDED round matchup it keeps (or creates) one row per team,
# sets the two-week totals, the first-week snapshot, finished and
# loaded_second_week_data, and deletes that team's stale rows for the round
# (pairings the hourly loader saved before the bracket was set). It also
# deletes unfinished rows stored at a round's second week (15, 17), which
# should never exist. Rows with player lines or side bets are never deleted;
# they are reported instead. Projected and bench totals are left alone.
#
# Why: from 2023-2025 the hourly loader re-loaded a round's first week after
# the second week had been merged, overwriting the totals with first-week
# scores and finished with false.
#
# Usage (see rake stats:repair_playoff_rounds):
#   PlayoffRoundRepair.new(year: 2024).call                 # => report hash
#   PlayoffRoundRepair.new(year: 2024, dry_run: true).call  # same report, rolled back
class PlayoffRoundRepair
  FIRST_SEASON = 2021
  # ESPN matchupPeriodId => [week of the round's games row, the round's two scoring weeks]
  ROUNDS = { 14 => [14, [14, 15]], 15 => [16, [16, 17]] }.freeze
  SECOND_WEEKS = [15, 17].freeze

  def initialize(year:, dry_run: false, schedule: nil, team_user_ids: nil)
    @year = year.to_i
    raise ArgumentError, "Two-week rounds stored as one row start in #{FIRST_SEASON}" if @year < FIRST_SEASON

    @dry_run = dry_run
    @schedule = schedule
    @team_user_ids = team_user_ids
    @report = { year: @year, updated: 0, created: 0, deleted_stale: 0, deleted_second_week: 0,
                skipped_undecided: 0, kept_referenced: [], changes: [] }
  end

  def call
    ActiveRecord::Base.transaction do
      round_matchups.each { |matchup| repair(matchup) }
      delete_second_week_rows
      raise ActiveRecord::Rollback if @dry_run
    end
    @report
  end

  private

  def round_matchups
    schedule.select { |m| ROUNDS.key?(m["matchupPeriodId"].to_i) && m["home"] && m["away"] }.select do |m|
      decided = m["winner"].present? && m["winner"] != "UNDECIDED"
      @report[:skipped_undecided] += 1 unless decided
      decided
    end
  end

  def repair(matchup)
    row_week, scoring_weeks = ROUNDS.fetch(matchup["matchupPeriodId"].to_i)
    [[matchup["home"], matchup["away"]], [matchup["away"], matchup["home"]]].each do |team, other|
      user_id = user_id_for(team["teamId"])
      opponent_id = user_id_for(other["teamId"])
      raise "No user for ESPN team #{team['teamId']} in #{@year}" unless user_id && opponent_id

      rows = Game.unscoped.where(season_year: @year, week: row_week, user_id: user_id).order(updated_at: :desc).to_a
      game = rows.detect { |row| row.opponent_id == opponent_id }
      (rows - [game]).each { |stale| delete_unreferenced(stale, :deleted_stale) }

      attrs = {
        active_total: team["totalPoints"].to_f,
        opponent_active_total: other["totalPoints"].to_f,
        first_week_active_total: first_week_points(team, scoring_weeks.first),
        first_week_opponent_active_total: first_week_points(other, scoring_weeks.first),
        started: true,
        finished: true,
        loaded_second_week_data: true
      }
      if game
        before = [game.active_total, game.opponent_active_total, game.finished]
        game.update!(attrs)
        @report[:updated] += 1
        after = [game.active_total, game.opponent_active_total, game.finished]
        @report[:changes] << "week #{row_week} u#{user_id} v u#{opponent_id}: #{before.inspect} -> #{after.inspect}" if before != after
      else
        Game.create!(attrs.merge(season_year: @year, week: row_week, user_id: user_id, opponent_id: opponent_id,
                                 bench_total: 0, projected_total: 0, opponent_bench_total: 0, opponent_projected_total: 0))
        @report[:created] += 1
      end
    end
  end

  def first_week_points(team, week)
    points = team.dig("pointsByScoringPeriod", week.to_s)
    points.nil? ? nil : points.to_f
  end

  def delete_second_week_rows
    Game.unscoped.where(season_year: @year, week: SECOND_WEEKS, finished: [false, nil]).find_each do |row|
      delete_unreferenced(row, :deleted_second_week)
    end
  end

  def delete_unreferenced(game, counter)
    if game.player_games.exists? || game.game_side_bets.exists?
      @report[:kept_referenced] << game.id
    else
      game.delete
      @report[counter] += 1
    end
  end

  def schedule
    @schedule ||= begin
      job = espn_job
      response = JSON.parse(RestClient.get(job.send(:base_url), cookies: job.send(:espn_cookies)).body)
      response = response.first if response.is_a?(Array)
      response.fetch("schedule")
    end
  end

  def user_id_for(team_id)
    return @team_user_ids[team_id.to_i] if @team_user_ids

    espn_job.send(:user_id_for, team_id)
  end

  def espn_job
    @espn_job ||= LoadWeeklyDataJob.new.tap { |job| job.instance_variable_set(:@year, @year.to_s) }
  end
end
