# Runs a block for each item on its own thread and returns the results in
# order. For network-bound work (API calls), where threads pay off even under
# the GVL.
#
# Each thread runs inside the Rails executor, and the calling (request) thread
# waits inside permit_concurrent_loads. Without those, a worker thread that
# autoloads a constant while the request thread holds the code-reloading lock
# deadlocks in development. Both are effectively no-ops in production.
module ConcurrentFetch
  def self.map(items, &block)
    threads = items.map do |item|
      Thread.new { Rails.application.executor.wrap { block.call(item) } }
    end
    ActiveSupport::Dependencies.interlock.permit_concurrent_loads { threads.map(&:value) }
  end
end
