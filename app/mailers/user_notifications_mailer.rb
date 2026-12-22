class UserNotificationsMailer < ApplicationMailer
  default :from => 'lynchpin@westhoochington.com'

  def send_signup_email(user)
    @user = user
    mail( :to => @user.email,
    :subject => 'Welcome to Westhoochington.com, you cuck bastard.' )
  end

  def send_keep_alive
    mail(to: "stephen.weil@gmail.com", subject: "WestHoochIngton Keep Alive")
  end

  # preview: send to the given emails only, with a [PREVIEW] subject and a
  # note when the LLM content fell back to templates (newsletter:preview).
  def send_newsletter(emails, week, year, preview = false)
    set_basic_variables(week, year)
    @preview = preview
    @overperformer = @users.sort_by { |a| -a.send("points_above_average_for_week_#{@year}", @week) }.first
    @outprojector = @users.sort_by { |a| -a.send("points_above_projection_for_week_#{@year}", @week) }.first
    @narrowest = @games.sort_by { |a| a.margin.abs }.first
    @largest = @games.sort_by { |a| -a.margin.abs }.first
    @high_score = @games.detect { |game| game.weekly_high_score?(@games) }
    @show_overperformer = @week > 1 && @games.none?(&:playoff?)
    set_llm_messages! || set_random_messages!
    subject = "Weekly Westhoochington - #{year} ##{week}"
    mail(to: emails, subject: preview ? "[PREVIEW] #{subject}" : subject)
  end

  # Weeks 14-17: two two-week rounds (see PlayoffBracket). Mid-round weeks
  # (14, 16) show leads; post-round weeks (15, 17) show final results.
  # preview: as in send_newsletter.
  def send_playoff_newsletter(emails, week, year, preview = false)
    @year = year.to_i
    @week = week.to_i
    @preview = preview
    @bracket = PlayoffBracket.new(year: @year, week: @week)
    @games = @bracket.games
    @games_by_group = @bracket.games_by_group
    @trend_breakers = @bracket.round_complete? ? calculate_trend_breakers : { tie: [], lead: [], trend: [] }
    @title = "#{@year} Playoffs - Round #{@bracket.round}, Week #{@bracket.round_complete? ? 2 : 1}"
    set_llm_playoff_messages! || set_random_playoff_messages!
    subject = "Weekly Westhoochington - #{@title}"
    mail(to: emails, subject: preview ? "[PREVIEW] #{subject}" : subject)
  end

  def send_podcast_blast(subject, body, podcast_link)
    users = User.where(podcast_flag: true).all
    @body = body
    @url = podcast_link
    mail(to: users.map(&:email), subject: subject)
  end

  private

  def set_basic_variables(week, year)
    @year = year
    @week = week
    @games = Game.includes(game_joins).references(game_joins).where(week: @week, season_year: @year).all
    @season_games = Game.includes(game_joins).references(game_joins).where(season_year: @year).all
    @users = User.includes(user_joins).references(user_joins).where(id: @games.map(&:user_id)).all
    @trend_breakers = calculate_trend_breakers
    @record_setters = calculate_record_setters
    @resolved_side_hustles = GameSideBet.where(game_id: @games.map(&:id)).all.map(&:side_bet_acceptances).flatten
  end

  def last_week
    (Time.now - 7.days)..Time.now
  end

  def game_joins
    %i[user opponent]
  end

  def user_joins
    [:"games_#{@year}", :"opponent_games_#{@year}", nicknames: :votes]
  end

  def calculate_trend_breakers
    @games.reduce(tie: [], lead: [], trend: []) do |memo, game|
      record = game.user.calculated_stats&.lifetime_record&.dig(game.opponent_id.to_s, 'record_string')
      next memo if record.blank?

      if established_tie?(record, game)
        memo[:tie] << game
      elsif took_lead?(record, game)
        memo[:lead] << game
      elsif broke_trend?(record, game)
        memo[:trend] << game
      end
      memo
    end
  end

  def calculate_record_setters
    {
      high_scores: calculate_new_high_scores,
      low_scores: calculate_new_low_scores,
      large_margins: calculate_new_large_margin,
      narrow_margins: calculate_new_narrow_margin,
    }
  end

  def calculate_new_high_scores
    @games.reduce([]) do |memo, game|
      index = gls.highest_score_espn.index do |sc|
        sc['week'].to_i == game.week.to_i &&
          sc['year'].to_i == game.season_year.to_i &&
          sc['player_id'].to_i == game.user_id.to_i
      end
      if index
        memo + [{ rank: index + 1, player_id: game.user_id, opponent_id: game.opponent_id, score: game.active_total }]
      else
        memo
      end
    end
  end

  def calculate_new_low_scores
    @games.reduce([]) do |memo, game|
      index = gls.lowest_score.index do |sc|
        sc['week'].to_i == game.week.to_i &&
          sc['year'].to_i == game.season_year.to_i &&
          sc['player_id'].to_i == game.user_id.to_i
      end
      if index
        memo + [{ rank: index + 1, player_id: game.user_id, opponent_id: game.opponent_id, score: game.active_total }]
      else
        memo
      end
    end
  end

  def calculate_new_large_margin
    @games.reduce([]) do |memo, game|
      game_data = gls.largest_margin.detect do |sc|
        sc['week'].to_i == game.week.to_i &&
          sc['year'].to_i == game.season_year.to_i &&
          sc['player_id'].to_i == game.user_id.to_i
      end
      if game_data
        index = gls.largest_margin.index(game_data) + 1
        memo + [game_data.with_indifferent_access.merge(rank: index)]
      else
        memo
      end
    end
  end

  def calculate_new_narrow_margin
    @games.reduce([]) do |memo, game|
      game_data = gls.narrowest_margin.detect do |sc|
        sc['week'].to_i == game.week.to_i &&
          sc['year'].to_i == game.season_year.to_i &&
          sc['player_id'].to_i == game.user_id.to_i
      end
      if game_data
        index = gls.narrowest_margin.index(game_data) + 1
        memo + [game_data.with_indifferent_access.merge(rank: index)]
      else
        memo
      end
    end
  end

  def gls
    @gls ||= GameLevelStat.first
  end

  def established_tie?(record, game)
    # only count ties from behind so you get only one of the two applicable games
    win, loss, _draw = record.split(' - ').map(&:to_i)
    game.won? && (loss == win)
  end

  def took_lead?(record, game)
    win, loss, _draw = record.split(' - ').map(&:to_i)
    game.won? && ((win - loss) == 1)
  end

  def broke_trend?(record, game)
    win, loss, _draw = record.split(' - ').map(&:to_i)
    game.won? && ((loss - win) > 2)
  end

  def set_random_messages!
    @high_score_message = random_high_score_message
    @narrowest_cucking_message = random_narrow_cucking_message
    @biggest_bagging_message = random_biggest_bagging_message
    @overperformer_message = random_overperformer_message
    @projections_message = random_projections_message
    @standings_message = random_standings_message
    @mis_header, @mis_body_lines = random_mis_message
  end

  # LLM-written sections (NewsletterContentService). Returns false when the
  # caller should fall back to the template messages.
  def set_llm_messages!
    result = NewsletterContentService.new(week: @week, year: @year, featured: newsletter_featured).call
    @llm_failure_reason = result.failure_reason
    return false unless result.success?

    rendered = NewsletterContentRenderer.new(link_builder: ->(user_id) { user_profile_url(user_id) })
                                        .render(result.sections)
    @high_score_message = rendered["high_score"]
    @narrowest_cucking_message = rendered["narrowest"]
    @biggest_bagging_message = rendered["biggest"]
    @overperformer_message = rendered["overperformer"]
    @projections_message = rendered["projections"]
    @standings_message = rendered["standings"]
    @mis_header = rendered["mir_header"]
    @mis_body_lines = rendered["mir_body"]
    @movers_lines = rendered["movers_and_shakers"]
    @record_books_intro = rendered["record_books_intro"]
    @robots_think = rendered["robots_think"]
    true
  end

  def newsletter_featured
    {
      high_score: @high_score,
      narrowest: @narrowest,
      largest: @largest,
      overperformer: @show_overperformer ? @overperformer : nil,
      outprojector: @outprojector,
      trend_breakers: @trend_breakers,
      record_setters: @record_setters
    }
  end

  # LLM-written playoff sections. Returns false to fall back to templates.
  def set_llm_playoff_messages!
    result = NewsletterContentService.new(week: @week, year: @year, featured: { trend_breakers: @trend_breakers },
                                          playoff_bracket: @bracket).call
    @llm_failure_reason = result.failure_reason
    return false unless result.success?

    rendered = NewsletterContentRenderer.new(link_builder: ->(user_id) { user_profile_url(user_id) })
                                        .render(result.sections)
    @playoff_intro = rendered["intro"]
    @matchup_messages = PlayoffBracket::GROUPS.index_with do |group|
      Array(rendered[NewsletterContentService::PLAYOFF_MATCHUP_FIELDS.fetch(group)])
    end
    @movers_lines = rendered["movers_and_shakers"]
    @words_of_wisdom = rendered["words_of_wisdom"]
    @robots_think = rendered["robots_think"]
    true
  end

  def set_random_playoff_messages!
    @matchup_messages = @games_by_group.transform_values do |games|
      games.map { |game| ERB::Util.html_escape(random_playoff_game_message(game)) }
    end
    @words_of_wisdom = @week == 17 ? nil : random_playoff_wisdom.html_safe
  end

  def random_playoff_game_message(game)
    win_key = @bracket.round_complete? ? 'won' : 'winning'
    size = if game.margin.abs > 30 then 'big'
           elsif game.margin.abs > 10 then 'medium'
           else 'narrow'
           end
    base_key = "newsletter.playoffs.#{win_key}.#{size}"
    I18n.t("#{base_key}.#{I18n.t(base_key).keys.sample}",
           winner: game.winner.random_nickname, loser: game.loser.random_nickname,
           winning_score: game.winning_score, losing_score: game.losing_score)
  end

  def random_playoff_wisdom
    base_key = 'newsletter.playoffs.wisdom'
    possible_messages = I18n.t(base_key).keys
    I18n.t([base_key, possible_messages.sample].join('.'))
  end

  def random_high_score_message
    level = if @high_score.active_total > 180
                 'crushed'
               elsif @high_score.active_total > 150
                 'very_high'
               elsif @high_score.active_total > 130
                 'high'
               elsif @high_score.active_total < 125
                 'low'
               else
                 'medium'
               end
    possible_messages = NewsletterMessage.where(category: 'high_score', level: level, used: 0)
    message = if possible_messages.size.zero?
                NewsletterMessage.where(category: 'high_score', level: level).weighted_random.first
              else
                possible_messages.sample
              end
    replace_anchors(message, player: @high_score.winner.random_nickname, score: @high_score.active_total)
  end

  def replace_anchors(message, values)
    message.use_message.gsub(/%\{\w+\}/) { |val| values[val.gsub(/[%{}]/, '').to_sym] || val }
  end

  def random_narrow_cucking_message
    level = if @narrowest.margin.abs < 5
                 'very_narrow'
               elsif @narrowest.margin.abs < 10
                 'medium'
               else
                 'not_narrow'
            end
    possible_messages = NewsletterMessage.where(category: 'narrowest', level: level, used: 0)
    message = if possible_messages.size.zero?
                NewsletterMessage.where(category: 'narrowest', level: level).weighted_random.first
              else
                possible_messages.sample
              end
    replace_anchors(message, winner: @narrowest.winner.random_nickname, loser: @narrowest.loser.random_nickname, margin: @narrowest.margin.abs)
  end

  def random_biggest_bagging_message
    level = if @largest.margin.abs > 50
                 'very_large'
               elsif @largest.margin.abs > 30
                 'large'
               elsif @largest.margin.abs > 10
                 'medium'
               else
                 'small'
               end
    possible_messages = NewsletterMessage.where(category: 'biggest', level: level, used: 0)
    message = if possible_messages.size.zero?
                NewsletterMessage.where(category: 'biggest', level: level).weighted_random.first
              else
                possible_messages.sample
              end
    replace_anchors(message, winner: @largest.winner.random_nickname, loser: @largest.loser.random_nickname, margin: @largest.margin.abs)
  end

  def random_overperformer_message
    level = if @overperformer.send("points_above_average_for_week_#{@year}", @week) > 30
                 'large'
               elsif @overperformer.send("points_above_average_for_week_#{@year}", @week) > 10
                 'medium'
               else
                 'low'
               end
    possible_messages = NewsletterMessage.where(category: 'overperformer', level: level, used: 0)
    message = if possible_messages.size.zero?
                NewsletterMessage.where(category: 'overperformer', level: level).weighted_random.first
              else
                possible_messages.sample
              end
    replace_anchors(message, player: @overperformer.random_nickname, points: @overperformer.send("game_for_week_#{@year}", @week)&.active_total, average: @overperformer.send("average_active_total_#{@year}"))
  end

  def random_projections_message
    level = if @outprojector.send("points_above_projection_for_week_#{@year}", @week) > 30
                 'large'
               elsif @outprojector.send("points_above_projection_for_week_#{@year}", @week) > 10
                 'medium'
               else
                 'low'
               end
    possible_messages = NewsletterMessage.where(category: 'outprojector', level: level, used: 0)
    message = if possible_messages.size.zero?
                NewsletterMessage.where(category: 'outprojector', level: level).weighted_random.first
              else
                possible_messages.sample
              end
    replace_anchors(message, player: @outprojector.random_nickname, points: @outprojector.send("game_for_week_#{@year}", @week)&.active_total, projected: @outprojector.send("game_for_week_#{@year}", @week)&.projected_total&.round(2))
  end

  def random_standings_message
    base_key = 'newsletter.standings'
    possible_messages = I18n.t(base_key).keys
    I18n.t([base_key, possible_messages.sample].join('.'))
  end

  def random_mis_message
    base_key = 'newsletter.matchup_independent'
    possible_messages = I18n.t(base_key).keys
    selected_key = [base_key, possible_messages.sample].join('.')
    body_keys = I18n.t("#{selected_key}.body").keys
    body_lines = body_keys.map { |key| I18n.t("#{selected_key}.body.#{key}") }
    [I18n.t("#{selected_key}.header"), body_lines]
  end
end
