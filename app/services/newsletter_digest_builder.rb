# Builds the validated JSON digest of a regular-season week that the
# newsletter LLM writes from.
#
# Every person appears only as a "{{user:N}}" placeholder token — never a
# nickname. Nicknames (and side bet terms, newsletter templates) are
# member-submitted text, so keeping them out of the digest keeps them out of
# the prompt; NewsletterContentRenderer swaps tokens for nicknames after the
# LLM output is validated.
#
# The "featured" games/users are chosen by UserNotificationsMailer exactly as
# the template newsletter chooses them; the LLM writes about them but never
# picks them.
#
# Usage:
#   NewsletterDigestBuilder.new(week: 7, year: 2026, featured: { ... }).build
class NewsletterDigestBuilder
  def self.token(user_id)
    "{{user:#{user_id}}}"
  end

  def initialize(week:, year:, featured:)
    @week = week.to_i
    @year = year.to_i
    @featured = featured
  end

  def build
    {
      season_year: @year,
      week: @week,
      regular_season_weeks: 13,
      league_context: league_context,
      featured: featured_section,
      matchups: matchups,
      standings: standings,
      faab: faab,
      record_book_entries: record_book_entries,
      head_to_head_milestones: head_to_head_milestones,
      side_bets_resolved: side_bets_resolved,
      member_history: member_history
    }
  end

  # Every user id the LLM may reference this week.
  def user_ids
    @user_ids ||= week_games.map(&:user_id).uniq.sort
  end

  private

  def token(user_id)
    self.class.token(user_id)
  end

  def round(value)
    value.nil? ? nil : value.to_f.round(2)
  end

  def mean(values)
    values.empty? ? 0.0 : values.sum.to_f / values.size
  end

  # Regular season games through this week (the newsletter only covers the
  # regular season, so no two-week playoff rows are involved).
  def season_games
    @season_games ||= Game.where(season_year: @year).where("week <= ?", @week)
                          .includes(player_games: :player).to_a.reject(&:playoff?)
  end

  def week_games
    @week_games ||= season_games.select { |game| game.week == @week }
  end

  def games_by_user
    @games_by_user ||= season_games.group_by(&:user_id)
  end

  def season_average(user_id)
    @season_averages ||= {}
    @season_averages[user_id] ||= mean(games_by_user.fetch(user_id, []).map(&:active_total))
  end

  def league_average
    @league_average ||= mean(season_games.map(&:active_total))
  end

  def league_context
    week_scores = week_games.map(&:active_total)
    {
      league_average_score_this_season: round(league_average),
      week_average_score: round(mean(week_scores)),
      week_median_score: round(week_scores.sort[week_scores.size / 2]),
      week_high_score: round(week_scores.max),
      week_low_score: round(week_scores.min),
      projections_available: @year >= 2018
    }
  end

  def featured_section
    high = @featured[:high_score]
    narrowest = @featured[:narrowest]
    largest = @featured[:largest]
    overperformer = @featured[:overperformer]
    outprojector = @featured[:outprojector]

    section = {
      high_score: high && {
        user: token(high.user_id), score: round(high.active_total),
        opponent: token(high.opponent_id), opponent_score: round(high.opponent_active_total),
        all_time_single_week_rank: all_time_score_rank(high.active_total),
        single_week_scores_on_record: all_time_scores.size
      },
      narrowest_loss: narrowest && margin_feature(narrowest),
      biggest_blowout: largest && margin_feature(largest),
      outprojector: outprojector && outprojector_feature(outprojector)
    }
    section[:overperformer] = overperformer_feature(overperformer) if overperformer
    section.compact
  end

  def margin_feature(game)
    {
      winner: token(game.winner_id), loser: token(game.loser.id),
      winning_score: round(game.winning_score), losing_score: round(game.losing_score),
      margin: round(game.margin.abs),
      all_time_margin_rank_largest: all_time_margin_rank(game.margin.abs, :largest),
      all_time_margin_rank_narrowest: all_time_margin_rank(game.margin.abs, :narrowest),
      matchups_on_record: all_time_margins.size
    }
  end

  def overperformer_feature(user)
    game = week_game_for(user.id)
    return nil unless game

    avg = season_average(user.id)
    { user: token(user.id), points: round(game.active_total), season_average: round(avg),
      points_above_average: round(game.active_total - avg) }
  end

  def outprojector_feature(user)
    game = week_game_for(user.id)
    return nil unless game

    { user: token(user.id), points: round(game.active_total), projected: round(game.projected_total),
      points_above_projection: round(game.active_total - game.projected_total.to_f) }
  end

  def week_game_for(user_id)
    week_games.detect { |game| game.user_id == user_id }
  end

  def matchups
    week_games.select { |game| game.user_id < game.opponent_id }.map do |game|
      winner_game, loser_game = game.won? ? [game, mirror(game)] : [mirror(game), game]
      {
        winner: team_line(winner_game),
        loser: team_line(loser_game),
        tie: !game.won? && !game.lost?,
        margin: round(game.margin.abs),
        lifetime_head_to_head_for_winner: lifetime_record(winner_game.user_id, winner_game.opponent_id)
      }
    end
  end

  def mirror(game)
    week_games.detect { |other| other.user_id == game.opponent_id } || game
  end

  def team_line(game)
    starters = game.player_games.select(&:active).sort_by { |pg| -pg.points.to_f }
    bench = game.player_games.reject(&:active).sort_by { |pg| -pg.points.to_f }
    {
      user: token(game.user_id),
      score: round(game.active_total),
      projected: round(game.projected_total),
      bench_points: round(game.bench_total),
      season_average: round(season_average(game.user_id)),
      points_vs_own_average: round(game.active_total - season_average(game.user_id)),
      points_vs_opponent_average: round(game.active_total - season_average(game.opponent_id)),
      week_score_rank: week_rank(game.active_total),
      top_starters: starters.first(3).map { |pg| player_line(pg) },
      best_bench_player: bench.first && player_line(bench.first),
      starters_scoring_under_3: starters.select { |pg| pg.points.to_f < 3 }.map { |pg| player_line(pg) }
    }
  end

  def player_line(player_game)
    { name: player_game.player&.name, slot: player_game.lineup_slot, points: round(player_game.points),
      projected: round(player_game.projected_points) }
  end

  def week_rank(score)
    week_games.count { |game| game.active_total > score } + 1
  end

  # Lifetime W-L-T for user_id vs opponent_id across every finished game,
  # including this week.
  def lifetime_record(user_id, opponent_id)
    games = Game.where(user_id: user_id, opponent_id: opponent_id).to_a
    "#{games.count(&:won?)}-#{games.count(&:lost?)}-#{games.count { |g| !g.won? && !g.lost? }}"
  end

  def standings
    rows = user_ids.map { |user_id| standing_row(user_id) }
    rows.sort_by! { |row| [-row[:wins], -row[:points_for]] }
    rows.each_with_index { |row, idx| row[:rank] = idx + 1 }
    mir_sorted = rows.sort_by { |row| -row[:matchup_independent_win_pct] }
    mir_sorted.each_with_index { |row, idx| row[:matchup_independent_rank] = idx + 1 }
    rows
  end

  def standing_row(user_id)
    games = games_by_user.fetch(user_id, []).sort_by(&:week)
    wins = games.count(&:won?)
    losses = games.count(&:lost?)
    mir_w, mir_l, mir_t = matchup_independent_record(user_id)
    {
      user: token(user_id),
      wins: wins,
      losses: losses,
      ties: games.size - wins - losses,
      points_for: round(games.sum(&:active_total)),
      average_points_for: round(season_average(user_id)),
      average_points_against: round(mean(games.map(&:opponent_active_total))),
      schedule_difficulty_vs_league_average: round(mean(games.map(&:opponent_active_total)) - league_average),
      mojo_opponent_points_vs_their_average: round(mean(games.map { |g| g.opponent_active_total - season_average(g.opponent_id) })),
      matchup_independent_record: "#{mir_w}-#{mir_l}-#{mir_t}",
      matchup_independent_win_pct: round(100.0 * mir_w / [mir_w + mir_l + mir_t, 1].max),
      lucky_wins: games.count { |g| g.won? && g.active_total < season_average(g.opponent_id) },
      unlucky_losses: games.count { |g| g.lost? && g.active_total > season_average(g.opponent_id) },
      weekly_high_scores: games.count { |g| week_high_score?(g) },
      projected_wins: games.count { |g| g.projected_total.to_f > g.opponent_projected_total.to_f },
      wins_above_projection: wins - games.count { |g| g.projected_total.to_f > g.opponent_projected_total.to_f },
      current_streak: streak(games),
      last_three: games.last(3).map { |g| g.won? ? "W" : (g.lost? ? "L" : "T") }.join
    }
  end

  def matchup_independent_record(user_id)
    games_by_user.fetch(user_id, []).reduce([0, 0, 0]) do |memo, game|
      season_games.each do |other|
        next if other.week != game.week || other.user_id == user_id

        if game.active_total > other.active_total then memo[0] += 1
        elsif game.active_total < other.active_total then memo[1] += 1
        else memo[2] += 1
        end
      end
      memo
    end
  end

  def week_high_score?(game)
    season_games.none? { |other| other.week == game.week && other.active_total > game.active_total }
  end

  def streak(games)
    results = games.map { |g| g.won? ? "W" : (g.lost? ? "L" : "T") }
    return "" if results.empty?

    "#{results.last}#{results.reverse.take_while { |r| r == results.last }.size}"
  end

  # Single-week scores (no two-week playoff rounds) across league history.
  def all_time_scores
    @all_time_scores ||= Game.without_two_week_playoffs.pluck(:active_total).map(&:to_f)
  end

  def all_time_score_rank(score)
    all_time_scores.count { |s| s > score.to_f } + 1
  end

  # One margin per matchup (winner's row), single-week games only.
  def all_time_margins
    @all_time_margins ||= Game.without_two_week_playoffs.where("active_total > opponent_active_total")
                              .pluck(Arel.sql("active_total - opponent_active_total")).map(&:to_f)
  end

  def all_time_margin_rank(margin, direction)
    if direction == :largest
      all_time_margins.count { |m| m > margin.to_f } + 1
    else
      all_time_margins.count { |m| m < margin.to_f } + 1
    end
  end

  def faab
    pickups = PlayerFaabTransaction.where(season_year: @year, week: @week).includes(:player).to_a
    season_wins = PlayerFaabTransaction.where(season_year: @year, success: true).where("week <= ?", @week)
                                       .order(bid_amount: :desc).includes(:player).first(8)
    {
      note: "A pickup recorded for week N was claimed before week N's games.",
      this_weeks_winning_bids: pickups.select(&:success).sort_by { |t| -t.bid_amount.to_i }.map { |t| faab_line(t) },
      this_weeks_losing_bids: pickups.reject(&:success).map do |t|
        { user: token(t.user_id), player: t.player&.name, bid: t.bid_amount, winning_bid: t.winning_bid }
      end,
      biggest_winning_bids_this_season: season_wins.map { |t| faab_line(t).merge(claimed_week: t.week) }
    }
  end

  def faab_line(transaction)
    this_week = week_player_game(transaction.user_id, transaction.player_id)
    since_pickup = season_games.select { |g| g.user_id == transaction.user_id && g.week >= transaction.week }
                               .flat_map(&:player_games)
                               .select { |pg| pg.player_id == transaction.player_id && pg.active }
    {
      user: token(transaction.user_id),
      player: transaction.player&.name,
      bid: transaction.bid_amount,
      points_this_week: round(this_week&.points),
      started_this_week: this_week&.active || false,
      starter_points_since_pickup: round(since_pickup.sum { |pg| pg.points.to_f }),
      starts_since_pickup: since_pickup.size
    }
  end

  def week_player_game(user_id, player_id)
    week_game_for(user_id)&.player_games&.detect { |pg| pg.player_id == player_id }
  end

  def record_book_entries
    setters = @featured[:record_setters] || {}
    {
      top_10_high_scores: Array(setters[:high_scores]).map { |e| record_line(e, :score) },
      top_10_low_scores: Array(setters[:low_scores]).map { |e| record_line(e, :score) },
      top_10_largest_margins: Array(setters[:large_margins]).map { |e| record_line(e, :margin) },
      top_10_narrowest_losses: Array(setters[:narrow_margins]).map { |e| record_line(e, :margin) }
    }
  end

  def record_line(entry, value_key)
    entry = entry.with_indifferent_access
    { user: token(entry[:player_id]), opponent: token(entry[:opponent_id]), all_time_rank: entry[:rank],
      value_key => round(entry[value_key].to_f.abs) }
  end

  def head_to_head_milestones
    breakers = @featured[:trend_breakers] || {}
    {
      evened_the_lifetime_series: Array(breakers[:tie]).map { |g| h2h_line(g) },
      took_the_lifetime_lead: Array(breakers[:lead]).map { |g| h2h_line(g) },
      rare_win_in_a_lopsided_series: Array(breakers[:trend]).map { |g| h2h_line(g) }
    }
  end

  def h2h_line(game)
    { winner: token(game.user_id), loser: token(game.opponent_id),
      winner_lifetime_record_now: lifetime_record(game.user_id, game.opponent_id) }
  end

  # Structured fields only; free-text bet terms are member-written and stay
  # out of the prompt.
  def side_bets_resolved
    GameSideBet.where(game_id: week_games.map(&:id)).where.not(actual_winner_id: nil)
               .includes(:side_bet_acceptances).map do |bet|
      {
        proposer: token(bet.user_id),
        proposer_backed: token(bet.predicted_winner_id),
        line: round(bet.line),
        amount: round(bet.amount),
        odds: bet.odds.to_s.match?(/\A\d+:\d+\z/) ? bet.odds : nil,
        takers: bet.side_bet_acceptances.map { |sba| token(sba.user_id) },
        proposer_won: bet.predictor_won?
      }
    end
  end

  # Career context for each manager playing this week (completed seasons).
  def member_history
    seasons = Season.where(user_id: user_ids).where("season_year < ?", @year).to_a
    sacko_rank_by_year = Season.where("season_year < ?", @year).group(:season_year).maximum(:playoff_rank)
    user_ids.map do |user_id|
      own = seasons.select { |s| s.user_id == user_id && s.playoff_rank.present? }
      {
        user: token(user_id),
        completed_seasons: own.size,
        championships: own.count { |s| s.playoff_rank.to_i == 1 },
        runner_ups: own.count { |s| s.playoff_rank.to_i == 2 },
        sackos: own.count { |s| s.playoff_rank == sacko_rank_by_year[s.season_year] },
        playoff_appearances: own.count { |s| s.regular_rank.present? && s.regular_rank.to_i <= 4 },
        last_championship: own.select { |s| s.playoff_rank.to_i == 1 }.map(&:season_year).max
      }
    end
  end
end
