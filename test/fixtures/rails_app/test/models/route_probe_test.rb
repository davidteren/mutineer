# frozen_string_literal: true

require "test_helper"

class RouteProbeTest < ActiveSupport::TestCase
  # The calls past subtotal cover more of Order. A two-worker run then logs
  # both worker databases, not only the slot that ran the one covered mutant.
  def test_route
    # #673: log the database the live connection uses, not the name in the
    # config object (the worker route writes that name itself).
    if (log = ENV["MUTINEER_ROUTE_LOG"])
      conn = ApplicationRecord.connection
      name = conn.adapter_name.match?(/sqlite/i) ? File.basename(conn.select_value("SELECT file FROM pragma_database_list WHERE name = 'main'")) : conn.current_database
      File.write(log, "#{name}\n", mode: "a")
      # #616: the daemon that forked this test, its worker number and its database.
      if (worker_log = ENV["MUTINEER_WORKER_LOG"])
        File.write(worker_log, "test #{Process.ppid} #{ENV['MUTINEER_WORKER']} #{name}\n", mode: "a")
      end
    end
    order = Order.new(quantity: 2, unit_price_cents: 3)
    assert_equal 6, order.subtotal_cents
    assert_equal 6, order.total_cents
    refute order.free_shipping?
  end
end
