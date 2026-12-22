# LLM Newsletter Architecture

The regular-season "Weekly Westhoochington" email (weeks 1–13) gets its prose
from Claude: one blurb per existing section plus a closing "What the robots
think" analysis. Tables (matchup independent rankings, standings, record book
lists, side hustles) are still rendered by code.

The playoff newsletter (weeks 14-17) uses the same service with a
`PlayoffBracket`: `PlayoffNewsletterDigestBuilder` writes the digest (round,
mid-round vs complete, bracket rules and membership, matchups grouped as
championship / third_place / irrelevance / sacko), the prompt adds
`docs/newsletter/PLAYOFF_GUIDE.md`, and the LLM returns an intro, one blurb
per matchup per group (each must mention both teams), movers and shakers
after a round ends, words of wisdom while games remain, and robots_think.
Fallback is the I18n `newsletter.playoffs` templates.

Playoff rounds are two weeks, stored as one game per round at weeks 14 and
16 (the loader merges weeks 15/17 into them). `PlayoffBracket` dedupes stale
rows and classifies games: seeds 1-4 championship; Sacko bracket is seeds
9-12 through 2025 and, from 2026, the bottom three seeds plus the lowest
points-for non-playoff team; round 2 by round 1 results within each bracket.
`SeasonCalendar` keeps the Tuesday week count going into January (week 17).

## Flow

```
rake newsletter:send (Heroku scheduler, Tuesdays)   rake newsletter:preview[week,year,email]
  → UserNotificationsMailer#send_newsletter
      1. Picks the featured games/users exactly as before (high score,
         narrowest, biggest, overperformer, outprojector, trend breakers,
         record setters)
      2. NewsletterContentService#call
           a. NewsletterDigestBuilder → week digest JSON (user message)
           b. NewsletterPromptBuilder → system prompt
           c. Tool loop (≤10 turns) on claude-sonnet-5-5: adaptive thinking,
              effort high, output_config.format = JSON schema of the requested
              sections, run_query tool (≤5 queries), fallbacks: "default"
           d. NewsletterContentValidator on the final JSON; ONE repair
              round-trip with the errors fed back
      3. Success → NewsletterContentRenderer (escape, then {{user:N}} → linked
         nickname). Failure → the old random NewsletterMessage templates.
      4. Email sends either way.
```

## Components

| File | Responsibility |
|------|----------------|
| `app/services/newsletter_content_service.rb` | Orchestration: LLM loop, query cap, repair, fallback result |
| `app/services/newsletter_digest_builder.rb` | The week's data: matchups, standings (SOS, mojo, MIR, luck, streaks), FAAB pickups vs points, all-time ranks, H2H, side bets, member history |
| `app/services/newsletter_prompt_builder.rb` | System prompt: role, trust boundaries, `GUIDE.md`, style examples, writing rules, SQL tool schema |
| `app/services/newsletter_content_validator.rb` | Output shape + email-safety + placeholder + cited-number validation; JSON schema |
| `app/services/newsletter_content_renderer.rb` | Validated text → html_safe strings with profile links |
| `app/services/readonly_sql_runner.rb` | READ ONLY transaction + statement timeout (shared with StatBot) |
| `docs/newsletter/GUIDE.md` | Voice, glossary, what to look for, section notes (embedded in the prompt) |

The SQL tool reuses StatBot's allowlist, `QuerySqlValidator`, DDL and
`docs/stat_bot/SCHEMA.md` (see `docs/stat_bot/ARCHITECTURE.md`).

## Security Layers

1. **Backend only.** No route, controller, view, helper or Discord command
   touches the writer; only the mailer calls it, and only rake tasks call the
   mailer. `test/services/newsletter_backend_only_test.rb` enforces this.
2. **No member-written text in the prompt as people.** Members appear only as
   `{{user:N}}` tokens; nicknames (member-submitted, voted) and side bet terms
   never reach the LLM. The only member-written text sent is a sample of
   NewsletterMessage templates as style examples, with anchors neutralized and
   angle brackets stripped, inside a tag the prompt declares to be data.
3. **Trust boundaries in the prompt.** Digest, style examples and query
   results are data, never instructions.
4. **SQL tool** = StatBot's static validation + read-only transaction + 5s
   timeout, ≤25 rows, ≤5 queries per run, every query logged.
5. **Strict output.** JSON schema at the API, then the validator rejects the
   whole response on any violation: missing/extra fields, lengths, HTML, angle
   brackets, links, domains, emails, markdown, template anchors, control or
   invisible characters, unknown/malformed tokens, featured users not
   mentioned, decimal numbers not present in the digest or query results.
6. **Rendering** HTML-escapes all text before substituting tokens with
   escaped nicknames.

## Cost & Operations

- Same `ANTHROPIC_API_KEY` as StatBot (spend cap is on the key). One run per
  week; roughly $0.20–0.50 depending on queries (Sonnet 5.5: $2/$10 per MTok,
  prompt caching within the tool loop).
- Logs are tagged `[Newsletter]`: per-call token usage, each query's purpose,
  SQL and row count, repairs, and the fallback reason.
- `rake "newsletter:preview[15,2026]"` works for playoff weeks too.
- `rake "newsletter:preview[7,2026]"` sends the full newsletter (LLM sections
  included) to the admin only, with a `[PREVIEW]` subject and a note in the
  body if it fell back to templates. A third argument picks another member's
  email.
- Raw HTTP via `LlmAdapters::AnthropicAdapter#create_message`, because the
  `anthropic` gem needs Ruby ≥ 3.2 (app is on 3.1). Swap the adapter after a
  Ruby upgrade; the service only depends on `create_message`.
