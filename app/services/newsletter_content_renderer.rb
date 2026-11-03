# Turns validated newsletter sections into email-safe HTML.
#
# Text is HTML-escaped first; only then are {{user:N}} placeholders replaced
# with an escaped nickname wrapped in a profile link built by the caller.
# Returns html_safe strings (arrays stay arrays).
#
# Usage:
#   NewsletterContentRenderer.new(link_builder: ->(user_id) { user_profile_url(user_id) })
#                            .render(result.sections)
class NewsletterContentRenderer
  def initialize(link_builder:)
    @link_builder = link_builder
  end

  def render(sections)
    user_ids = sections.values.flatten.join(" ").scan(NewsletterContentValidator::TOKEN_PATTERN).flatten.map(&:to_i)
    @users = User.includes(nicknames: :votes).where(id: user_ids.uniq).index_by(&:id)

    sections.transform_values do |value|
      value.is_a?(Array) ? value.map { |text| render_text(text) } : render_text(value)
    end
  end

  private

  def render_text(text)
    escaped = ERB::Util.html_escape(text).to_str
    escaped.gsub(NewsletterContentValidator::TOKEN_PATTERN) { user_link(Regexp.last_match(1).to_i) }.html_safe
  end

  def user_link(user_id)
    user = @users[user_id]
    name = ERB::Util.html_escape(user&.random_nickname.presence || "some guy")
    return name unless user

    %(<a href="#{ERB::Util.html_escape(@link_builder.call(user_id))}">#{name}</a>)
  end
end
