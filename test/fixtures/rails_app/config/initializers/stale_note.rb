# frozen_string_literal: true

# Two ways an app can be unsafe to reload (#389).
if ENV["MUTINEER_STALE_REGISTRY"] == "1"
  Rails.application.config.after_initialize do
    # References to classes from before any reload. The second has no name (#668).
    STALE_REGISTRY = [StaleNote].freeze
    HELD_SHAPES = [HeldShape.shapes.first].freeze
  end
end
if ENV["MUTINEER_RELOAD_UNSAFE"] == "1"
  # State that a reload drops, because it is set outside `to_prepare`.
  Rails.application.config.after_initialize { StaleNote.limit = 2 }
end
