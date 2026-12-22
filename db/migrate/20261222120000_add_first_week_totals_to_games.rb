# Two-week playoff rounds are stored as one games row whose totals are the
# sum of both weeks. Snapshot the first week's totals when the second week
# is merged in, so the week-by-week story (leads blown, comebacks) survives.
class AddFirstWeekTotalsToGames < ActiveRecord::Migration[6.1]
  def change
    add_column :games, :first_week_active_total, :float
    add_column :games, :first_week_opponent_active_total, :float
  end
end
