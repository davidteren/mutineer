# frozen_string_literal: true

require_relative "../../config/environment"
load File.expand_path("../../db/schema.rb", __dir__)

# The RSpec twin of test/models/order_test.rb, for --framework rspec --daemon.
# Each example rolls back the rows it writes.
RSpec.describe Order do
  around do |example|
    ActiveRecord::Base.transaction do
      # Record the database actually queried by the spec, including on a warm cache.
      if (log = ENV["MUTINEER_ROUTE_LOG"])
        connection = Order.connection
        database = if connection.adapter_name == "SQLite"
                     File.basename(connection.select_value("SELECT file FROM pragma_database_list WHERE name = 'main'"))
                   else
                     connection.current_database
                   end
        File.open(log, "a") { |file| file.puts(database) }
      end
      example.run
      raise ActiveRecord::Rollback
    end
  end

  def order(quantity, unit_price_cents, rush: false)
    Order.create!(quantity: quantity, unit_price_cents: unit_price_cents, rush: rush)
  end

  it "has a subtotal of quantity times unit price" do
    expect(order(2, 1000).subtotal_cents).to eq(2000)
  end

  it "leaves a total below the threshold unchanged" do
    expect(order(2, 1000).total_cents).to eq(2000)
  end

  it "gives no discount at the threshold" do
    expect(order(10, 1000).total_cents).to eq(10_000)
  end

  it "gives a bulk discount above the threshold" do
    expect(order(50, 1000).total_cents).to eq(45_000)
  end

  it "adds a surcharge to a rush order" do
    expect(order(2, 1000, rush: true).total_cents).to eq(2500)
  end

  it "composes bulk and rush" do
    expect(order(50, 1000, rush: true).total_cents).to eq(45_500)
  end

  it "ships free only at the threshold and without rush" do
    expect(order(50, 1000).free_shipping?).to be(true)
    expect(order(10, 1000).free_shipping?).to be(true)
    expect(order(2, 1000).free_shipping?).to be(false)
    expect(order(2, 1000, rush: true).free_shipping?).to be(false)
    expect(order(50, 1000, rush: true).free_shipping?).to be(false)
  end
end
