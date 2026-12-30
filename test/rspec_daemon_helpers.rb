# frozen_string_literal: true

require "tmpdir"

module RspecDaemonHelpers
  def assert_rspec_workers(databases, shared_databases: [])
    app = self.class::APP
    Dir.mktmpdir do |dir|
      serial, parallel = [1, 4].map do |jobs|
        log = File.join(dir, jobs.to_s)
        config = Mutineer::Config.new(
          sources: [File.join(app, "app/models/order.rb")],
          tests: [File.join(app, "spec/models/order_spec.rb")],
          project_root: app, boot: "config/environment", rails: true, daemon: true,
          strategy: "reload", framework: "rspec", jobs: jobs, shared_databases: shared_databases
        )
        aggregate = nil
        _, err = capture_subprocess_io do
          with_env("MUTINEER_ROUTE_LOG" => log) { aggregate, = Mutineer::Runner.execute(config) }
        end
        assert_operator aggregate.killed_count, :>, 0, err
        assert_equal 0, aggregate.errored_count, err
        assert_equal 0, aggregate.timeout_count, err
        assert_equal 100.0, aggregate.mutation_score, err
        assert_equal databases.take(jobs).sort, File.readlines(log, chomp: true).uniq.sort, err
        [aggregate.results.map { |result| [result.id, result.status] }.sort, err]
      end
      assert_equal serial.first, parallel.first
      parallel.last
    end
  end
end
