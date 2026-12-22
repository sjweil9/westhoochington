ENV['BUNDLE_GEMFILE'] ||= File.expand_path('../Gemfile', __dir__)

require 'bundler/setup' # Set up gems listed in the Gemfile.
# Rails 6.1's ActiveSupport::LoggerThreadSafeLevel assumes Logger is loaded;
# concurrent-ruby >= 1.3.5 no longer loads it as a side effect.
require 'logger'
require 'bootsnap/setup' # Speed up boot time by caching expensive operations.
