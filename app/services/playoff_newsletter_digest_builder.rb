# Builds the JSON digest of a playoff week (weeks 14-17) that the newsletter
# LLM writes from. Same rules as NewsletterDigestBuilder (people only as
# {{user:N}} tokens, no member-written text); reuses its standings, lifetime
# head-to-head and member history helpers.
#
# Playoff rounds are two weeks long and stored as one game per round, so a
# mid-round digest (weeks 14 and 16) has first-week scores only and a
# post-round digest (weeks 15 and 17) has two-week totals. Player lineups
# are not loaded for playoff games, so there is no starter/bench detail.
#
# Usage:
#   bracket = PlayoffBracket.new(year: 2026, week: 15)
#   PlayoffNewsletterDigestBuilder.new(bracket: bracket, featured: { trend_breakers: ... }).build
class PlayoffNewsletterDigestBuilder < NewsletterDigestBuilder
  GROUP_STAKES = {
    1 => {
      championship: "Semifinal. The winner plays for the championship; the loser drops to the 3rd place game.",
      irrelevance: "Consolation bracket. Nothing at stake but pride and historical stats.",
      sacko: "Sacko bracket. The loser plays in the Sacko final for last place; the winner escapes."
    },
    2 => {
      championship: "The championship final.",
      third_place: "The 3rd place game between the semifinal losers.",
      irrelevance: "Consolation game. Nothing at stake but pride and historical stats.",
      sacko: "The Sacko final. The loser finishes last in the league and takes the Sacko."
    }
  }.freeze

  def initialize(bracket:, featured: {})
    @bracket = bracket
    super(week: bracket.week, year: bracket.year, featured: featured)
  end

  def build
    {
      season_year: @year,
      week: @week,
      playoff_round: @bracket.round,
      round_name: @bracket.round == 1 ? "semifinal round" : "final round",
      round_status: round_status,
      bracket_rules: bracket_rules,
      matchups: playoff_matchups,
      regular_season_standings: standings.map { |row| row.merge(seed: @bracket.seed(user_id_of(row))) },
      regular_season_league_average_score: round(league_average),
      head_to_head_milestones: head_to_head_milestones,
      member_history: member_history
    }
  end

  def user_ids
    @user_ids ||= @bracket.user_ids.sort
  end

  # Expected matchup blurbs, in digest order, as [user_id, opponent_id].
  def matchup_pairs_by_group
    @bracket.games_by_group.transform_values do |games|
      games.map { |game| [game.user_id, game.opponent_id] }
    end
  end

  private

  def round_status
    if @bracket.round_complete?
      "Complete. Scores are two-week totals for the whole round and the winners are final."
    else
      "In progress. Only the first week of this two-week round has been played: scores are " \
        "first-week totals, the 'leader' is only leading, and another full week remains."
    end
  end

  def bracket_rules
    sacko_rule = if @year >= PlayoffBracket::LOWEST_PF_SACKO_RULE_YEAR
                   "the three lowest seeds plus the non-playoff team with the lowest regular season " \
                     "points for (a rule new in #{PlayoffBracket::LOWEST_PF_SACKO_RULE_YEAR}, so a team can be " \
                     "dragged into the Sacko bracket by its points even with a better seed)"
                 else
                   "seeds 9-12"
                 end
    [
      "Playoff rounds are two weeks long and decided by the two-week total.",
      "Seeds 1-4 make the championship bracket.",
      "The Sacko bracket is #{sacko_rule}.",
      "Everyone else plays in the consolation (Irrelevance Bowl) bracket.",
      "Bracket membership: championship #{tokens(@bracket.championship_ids)}; sacko #{tokens(@bracket.sacko_ids)}."
    ]
  end

  def tokens(ids)
    ids.sort.map { |id| token(id) }.join(", ")
  end

  def playoff_matchups
    @bracket.games_by_group.each_with_object({}) do |(group, games), memo|
      next if games.empty?

      memo[group] = {
        stakes: GROUP_STAKES.dig(@bracket.round, group),
        games: games.map { |game| playoff_game_line(game) }
      }
    end
  end

  def playoff_game_line(game)
    leader, trailer = game.won? ? [game.user_id, game.opponent_id] : [game.opponent_id, game.user_id]
    tied = !game.won? && !game.lost?
    {
      higher_seed: team_entry(game.user_id, game.active_total, game.projected_total),
      lower_seed: team_entry(game.opponent_id, game.opponent_active_total, game.opponent_projected_total),
      (@bracket.round_complete? ? :winner : :leader) => tied ? nil : token(leader),
      (@bracket.round_complete? ? :loser : :trailer) => tied ? nil : token(trailer),
      tied: tied,
      margin: round(game.margin.abs),
      by_week: week_split(game),
      lifetime_head_to_head_for_higher_seed: lifetime_record(game.user_id, game.opponent_id),
      previous_playoff_round: @bracket.round == 2 ? previous_round_line(game) : nil
    }.compact
  end

  # Week-by-week scores once a round is complete (needs the first-week
  # snapshot the loader takes when it merges the second week).
  def week_split(game)
    return nil unless @bracket.round_complete? && game.week_split?

    first_margin = game.first_week_active_total - game.first_week_opponent_active_total
    first_leader = if first_margin.positive? then game.user_id
                   elsif first_margin.negative? then game.opponent_id
                   end
    {
      first_week: { higher_seed: round(game.first_week_active_total), lower_seed: round(game.first_week_opponent_active_total),
                    leader: first_leader && token(first_leader), margin: round(first_margin.abs) },
      second_week: { higher_seed: round(game.second_week_active_total), lower_seed: round(game.second_week_opponent_active_total),
                     margin: round((game.second_week_active_total - game.second_week_opponent_active_total).abs) },
      first_week_leader_lost: !first_leader.nil? && first_leader != game.winner_id && (game.won? || game.lost?)
    }
  end

  def team_entry(user_id, score, projected)
    {
      user: token(user_id),
      seed: @bracket.seed(user_id),
      score: round(score),
      projected: projected.to_f.positive? ? round(projected) : nil,
      regular_season_average: round(season_average(user_id))
    }.compact
  end

  def previous_round_line(game)
    [game.user_id, game.opponent_id].to_h do |user_id|
      prior = @bracket.round_one_games.detect { |g| g.user_id == user_id }
      line = prior && { result: prior.won? ? "won" : "lost", score: round(prior.active_total),
                        opponent: token(prior.opponent_id), opponent_score: round(prior.opponent_active_total) }
      [token(user_id), line]
    end
  end

  def user_id_of(row)
    row[:user][/\d+/].to_i
  end
end
