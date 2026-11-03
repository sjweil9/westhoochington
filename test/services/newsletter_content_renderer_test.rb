require 'test_helper'

class NewsletterContentRendererTest < ActiveSupport::TestCase
  setup do
    @user = User.new(email: "renderer-test@example.com", password: "password123")
    @user.save!(validate: false)
    @user.nicknames.destroy_all
    @user.nicknames.create!(name: %(<img src=x onerror="alert(1)">))
    Rails.cache.delete("nickname_#{@user.id}")
    @renderer = NewsletterContentRenderer.new(link_builder: ->(id) { "https://westhoochington.test/users/#{id}" })
  end

  test "escapes text and swaps tokens for escaped, linked nicknames" do
    rendered = @renderer.render("standings" => "{{user:#{@user.id}}} & co. are 5-2",
                                "robots_think" => ["{{user:#{@user.id}}} again", "nobody"])

    standings = rendered["standings"]
    assert standings.html_safe?
    assert_includes standings, %(<a href="https://westhoochington.test/users/#{@user.id}">)
    assert_includes standings, "&amp; co."
    assert_includes standings, "&lt;img src=x onerror=&quot;alert(1)&quot;&gt;"
    refute_includes standings, "<img"
    assert_equal 2, rendered["robots_think"].size
    assert(rendered["robots_think"].all?(&:html_safe?))
  end

  test "unknown users render as plain text without a link" do
    rendered = @renderer.render("standings" => "{{user:0}} who?")

    assert_equal "some guy who?", rendered["standings"]
  end
end
