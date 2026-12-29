# frozen_string_literal: true

# Calls the lambda of LazyLevel while it loads, so LazyLevelValue exists
# before a reload.
class LazyLevelUser
  LazyLevel::BUILD.call
end
