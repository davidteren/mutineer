# frozen_string_literal: true

source "https://rubygems.org"

gemspec

# The suite runs on Prism 1 here, the major Ruby 3.4 and 4.0 ship;
# gemfiles/prism2.gemfile runs it on Prism 2. Ruby 4.1 gets no line
# here: its CI job then proves that the gemspec alone brings prism (#777).
gem "prism", "~> 1.2" if RUBY_VERSION < "4.1"

# rspec is NOT a runtime/gemspec dependency — Mutineer requires it lazily only
# when --framework rspec is selected (it belongs to the TARGET project's bundle).
# It lives here purely so the test suite can exercise the RSpec test runner.
group :test do
  # Minitest 5 here; gemfiles/minitest6.gemfile runs the suite on Minitest 6.
  # The stop at the first failure has separate hooks for each major version.
  gem "minitest", "~> 5.0"
  gem "rspec", "~> 3.0"
end
