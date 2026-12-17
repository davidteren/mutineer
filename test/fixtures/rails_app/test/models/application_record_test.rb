# frozen_string_literal: true

require "test_helper"

# #621: a mutant of ApplicationRecord reloads its class body, and with it the
# `connects_to` (MUTINEER_CONNECTS_TO), in a daemon fork. The query makes the
# fork use its primary pool, so a pool that left the worker database is seen.
class ApplicationRecordTest < ActiveSupport::TestCase
  test "page size, with a query on the primary" do
    # #673: log the database the live connection uses, not the name in the
    # config object (the worker route writes that name itself).
    if (log = ENV["MUTINEER_ROUTE_LOG"])
      conn = ApplicationRecord.connection
      name = conn.adapter_name.match?(/sqlite/i) ? File.basename(conn.select_value("SELECT file FROM pragma_database_list WHERE name = 'main'")) : conn.current_database
      File.write(log, "#{name}\n", mode: "a")
    end
    assert_equal 5, Order.count
    assert_equal 25, ApplicationRecord.page_size
    assert_equal 40, ApplicationRecord.max_pages
    assert_equal 2, ApplicationRecord.min_pages
    assert_equal 4, ApplicationRecord.half
  end
end
