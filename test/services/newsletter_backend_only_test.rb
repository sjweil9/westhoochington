require 'test_helper'

# The newsletter writer spends LLM budget and must only run from the
# scheduled rake tasks via UserNotificationsMailer — never from a request.
class NewsletterBackendOnlyTest < ActiveSupport::TestCase
  PUBLIC_ENTRY_POINTS = %w[app/controllers app/lib/discord app/views app/helpers config/routes.rb].freeze
  LLM_CLASSES = /NewsletterContentService|NewsletterPromptBuilder|NewsletterDigestBuilder/.freeze

  test "no route, controller, view, helper, or discord command references the newsletter writer" do
    offenders = PUBLIC_ENTRY_POINTS.flat_map { |path| Dir[Rails.root.join(path, "**/*.{rb,erb}")] + [Rails.root.join(path).to_s] }
                                   .select { |file| File.file?(file) && File.read(file).match?(LLM_CLASSES) }

    assert_empty offenders
  end

  test "the mailer is the only app code that invokes the service" do
    callers = Dir[Rails.root.join("app/**/*.rb")]
              .reject { |file| file.end_with?("newsletter_content_service.rb") }
              .select { |file| File.read(file).include?("NewsletterContentService.new") }
              .map { |file| Pathname(file).relative_path_from(Rails.root).to_s }

    assert_equal ["app/mailers/user_notifications_mailer.rb"], callers
  end
end
