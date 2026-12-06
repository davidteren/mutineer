# frozen_string_literal: true

class ApplicationRecord < ActiveRecord::Base
  primary_abstract_class

  # MUTINEER_CONNECTS_TO gives the primary class a `connects_to`, as an
  # app with a replica has (#621). A replica role is #694.
  connects_to database: { writing: :primary } if ENV["MUTINEER_CONNECTS_TO"] == "writing"

  # Four methods to mutate, so that a mutant reloads this file in a fork.
  def self.page_size = 20 + 5
  def self.max_pages = 10 * 4
  def self.min_pages = 3 - 1
  def self.half = 8 / 2
end
