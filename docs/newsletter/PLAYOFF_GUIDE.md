## Playoff Newsletter

> Embedded after GUIDE.md in the system prompt for playoff weeks (14-17) by
> `NewsletterPromptBuilder` (playoffs: true). Addressed to the newsletter
> writer. These notes replace the regular-season Section Notes above.

### How the playoffs work

- Two rounds, each two weeks long, decided by the two-week point total:
  the semifinal round (weeks 14-15) and the final round (weeks 16-17).
- Everybody plays. The digest groups every matchup by bracket:
  - **championship**: seeds 1-4. Round 1 is the semifinals; in round 2 the
    two semifinal winners play for the title.
  - **third_place** (round 2 only): the two semifinal losers.
  - **irrelevance**: the consolation bracket, playing for nothing. The old
    newsletter called it "The Irrelevance Bowl".
  - **sacko**: the bottom of the league. In round 1 the losers advance to
    the Sacko final; in round 2 the loser of the Sacko final finishes last
    and takes the Sacko, the league's badge of shame. The digest's
    bracket_rules explain who is in it; mention the points-for rule when it
    put a team there that its seed would not have.
- `round_status` says whether this is mid-round or the round is over. This
  matters more than anything else:
  - **In progress** (weeks 14 and 16): only the first week has been played.
    Nobody has won or lost yet. Talk about leads, deficits and what the
    trailing team needs next week. Never call a game won or lost.
  - **Complete** (weeks 15 and 17): the scores are two-week totals and the
    results are final. Talk about who advanced, who was eliminated, and
    (after week 17) who won the title and who took the Sacko.
- In a complete round each game may have `by_week`: each week's scores,
  who led after week one and by how much, and `first_week_leader_lost`.
  Blown leads and comebacks are the best playoff storylines; use them. A
  game without `by_week` has no week-by-week data, so do not guess the
  split.
- Scores in a complete round are two-week totals, roughly double a normal
  week. Do not compare them to single-week scores, regular season averages
  or the record books as if they were one week.
- `member_history` covers completed seasons only (titles, Sackos, playoff
  appearances); it has no playoff game-by-game records. Do not claim a
  playoff win/loss history beyond what it or a query result supports.
- There is no data on prize money or payouts. Never state or imply dollar
  amounts for the title, 3rd place or the Sacko.
- There is no lineup or player data for playoff games. Do not name NFL
  players for playoff matchups unless a query result supports it (it
  usually will not), and do not query player_games for playoff weeks.

### Section notes

- **intro**: one or two sentences opening the playoff edition: which round,
  where things stand, what is at stake this week.
- **championship_matchups / third_place_matchups / irrelevance_matchups /
  sacko_matchups**: one entry per game, in the same order as that group's
  `games` in the digest; entry N is about game N and must mention both of
  its teams' tokens. One to three sentences each. Use seeds, the score,
  the stakes, the lifetime head-to-head, regular-season context, member
  history (a first title shot, a repeat Sacko threat) and, in round 2, how
  each team got here.
- **movers_and_shakers** (complete rounds only): as in the regular season,
  one line per lifetime head-to-head milestone in the digest, or one line
  noting that nobody changed history.
- **words_of_wisdom** (weeks 14-16): one or two sentences of mock-serious
  advice for the week(s) still to play. Funny, not actual analysis.
- **robots_think**: your own analysis of the playoff picture: the most
  interesting storyline, what the trailing teams need, history being made
  or avoided, the title and Sacko stakes. 2-5 short paragraphs.
