# Who is playing for what in a season's playoffs (2021+ format: two
# two-week rounds stored as single games at weeks 14 and 16).
#
# Seeds come from the Season row when ESPN's final standings have been
# loaded, otherwise from regular-season wins then points for (this matches
# ESPN's playoffSeed for 2026).
#
# Brackets are fixed in round 1:
# - championship: seeds 1-4
# - sacko: through 2025 seeds 9-12; from 2026 the bottom three seeds plus
#   the lowest points-for team among the remaining non-playoff teams
# - irrelevance: everyone else
# Round 2 games are classified from round 1 results within each bracket:
# championship winners play the final and losers the 3rd place game, sacko
# losers play the Sacko final; every other game is irrelevant.
#
# Usage:
#   bracket = PlayoffBracket.new(year: 2026, week: 15)
#   bracket.games_by_group # => { championship: [...], third_place: [...], irrelevance: [...], sacko: [...] }
class PlayoffBracket
  ROUND_ONE_WEEK = 14
  ROUND_TWO_WEEK = 16
  WEEKS = (14..17).freeze
  CHAMPIONSHIP_SEEDS = 4
  SACKO_SIZE = 4
  LOWEST_PF_SACKO_RULE_YEAR = 2026

  GROUPS = %i[championship third_place irrelevance sacko].freeze

  attr_reader :year, :week

  def self.playoff_week?(week)
    WEEKS.cover?(week.to_i)
  end

  def initialize(year:, week:)
    @year = year.to_i
    @week = week.to_i
    raise ArgumentError, "Playoff weeks are #{WEEKS.min}-#{WEEKS.max} (got #{@week})" unless self.class.playoff_week?(@week)
  end

  # 1 = semifinal round (weeks 14-15), 2 = final round (weeks 16-17).
  def round
    @week <= 15 ? 1 : 2
  end

  # Second week of a round: the round is over once that week's data is loaded.
  def round_complete?
    @week.odd?
  end

  def game_week
    round == 1 ? ROUND_ONE_WEEK : ROUND_TWO_WEEK
  end

  # One row per team (each matchup appears twice, once from each side).
  def games
    @games ||= dedupe(Game.unscoped.includes(:user, :opponent).where(season_year: @year, week: game_week).to_a)
  end

  # One row per matchup, written from the higher seed's side.
  def matchups
    @matchups ||= games.select { |game| seed(game.user_id) < seed(game.opponent_id) }
                       .sort_by { |game| seed(game.user_id) }
  end

  def games_by_group
    @games_by_group ||= GROUPS.index_with { |group| matchups.select { |game| group_for(game) == group } }
  end

  def group_for(game)
    ids = [game.user_id, game.opponent_id]
    if round == 1
      return :championship if ids.all? { |id| championship_ids.include?(id) }
      return :sacko if ids.any? { |id| sacko_ids.include?(id) }

      return :irrelevance
    end

    return :championship if ids.all? { |id| round_one_winner?(id) && championship_ids.include?(id) }
    return :third_place if ids.all? { |id| !round_one_winner?(id) && championship_ids.include?(id) }
    return :sacko if ids.all? { |id| !round_one_winner?(id) && sacko_ids.include?(id) }

    :irrelevance
  end

  def user_ids
    games.map(&:user_id).uniq
  end

  def seed(user_id)
    seeds[user_id] || 99
  end

  def seeds
    @seeds ||= begin
      from_seasons = Season.where(season_year: @year).where.not(regular_rank: nil)
                           .pluck(:user_id, :regular_rank).to_h.transform_values(&:to_i)
      from_seasons.values.all?(&:positive?) && from_seasons.size >= standings.size ? from_seasons : computed_seeds
    end
  end

  # Regular season rows: { user_id:, wins:, losses:, points_for: }, best first.
  def standings
    @standings ||= regular_season_games.group_by(&:user_id).map do |user_id, games|
      { user_id: user_id, wins: games.count(&:won?), losses: games.count(&:lost?),
        points_for: games.sum(&:active_total).round(2) }
    end.sort_by { |row| [-row[:wins], -row[:points_for]] }
  end

  def championship_ids
    @championship_ids ||= seeds.select { |_id, s| s <= CHAMPIONSHIP_SEEDS }.keys.to_set
  end

  def sacko_ids
    @sacko_ids ||= begin
      by_seed = seeds.sort_by { |_id, s| s }.map(&:first)
      if @year >= LOWEST_PF_SACKO_RULE_YEAR
        bottom = by_seed.last(SACKO_SIZE - 1)
        rest = by_seed[CHAMPIONSHIP_SEEDS...-(SACKO_SIZE - 1)] || []
        lowest_pf = rest.min_by { |id| points_for(id) }
        (bottom + [lowest_pf]).compact.to_set
      else
        by_seed.last(SACKO_SIZE).to_set
      end
    end
  end

  def points_for(user_id)
    standings.detect { |row| row[:user_id] == user_id }&.dig(:points_for).to_f
  end

  # Round 1 result for a user, from the full two-week totals.
  def round_one_winner?(user_id)
    game = round_one_games.detect { |g| g.user_id == user_id }
    game.present? && game.won?
  end

  def round_one_games
    @round_one_games ||= if game_week == ROUND_ONE_WEEK
                           games
                         else
                           dedupe(Game.unscoped.where(season_year: @year, week: ROUND_ONE_WEEK).to_a)
                         end
  end

  private

  def regular_season_games
    @regular_season_games ||= Game.where(season_year: @year).where("week < ?", ROUND_ONE_WEEK).to_a
  end

  def computed_seeds
    standings.each_with_index.to_h { |row, idx| [row[:user_id], idx + 1] }
  end

  # The hourly next-week loader can leave stale rows for a team (pairings
  # from before the bracket was set). Keep each team's most recently updated
  # row, and only rows whose opponent's row points back at them.
  def dedupe(rows)
    latest = rows.group_by(&:user_id).transform_values { |list| list.max_by(&:updated_at) }
    latest.values.select { |game| latest[game.opponent_id]&.opponent_id == game.user_id }
  end
end
