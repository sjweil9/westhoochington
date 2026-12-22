# The Tuesday-run scheduler tasks (stats:load_weekly_data, newsletter:send)
# work out "the week that just finished" from the Sunday-based week of the
# year (%U) minus a per-season offset. Week 17 lands in January, where %U
# restarts at 0, so this continues the count from the previous year and
# reports the season year the week belongs to.
#
# Usage:
#   SeasonCalendar.last_completed_week # => 15 (on Tue Dec 22 2026)
#   SeasonCalendar.season_year         # => 2026 (also on Tue Jan 5 2027)
module SeasonCalendar
  # %U of the Tuesday after week 1, minus 1. Re-check this every August.
  WEEK_OFFSET = 36
  JANUARY_SEASON_MONTHS = [1, 2].freeze

  module_function

  def last_completed_week(time = Time.now)
    continuous_week_of_year(time) - WEEK_OFFSET
  end

  def season_year(time = Time.now)
    JANUARY_SEASON_MONTHS.include?(time.month) ? time.year - 1 : time.year
  end

  # %U counted from the start of the season's calendar year. For Jan 1 the
  # partial week 0 is the same week as Dec 31's, so adding Dec 31's %U keeps
  # the count continuous.
  def continuous_week_of_year(time)
    week = time.strftime('%U').to_i
    return week unless JANUARY_SEASON_MONTHS.include?(time.month)

    week + Date.new(time.year - 1, 12, 31).strftime('%U').to_i
  end
end
