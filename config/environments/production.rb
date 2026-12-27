require "active_support/core_ext/integer/time"

Rails.application.configure do
  # Settings specified here will take precedence over those in config/application.rb.

  # Code is not reloaded between requests.
  config.enable_reloading = false

  # Eager load code on boot. This eager loads most of Rails and
  # your application in memory, allowing both threaded web servers
  # and those relying on copy on write to perform better.
  # Rake tasks automatically ignore this option for performance.
  config.eager_load = true

  # Full error reports are disabled and caching is turned on.
  config.consider_all_requests_local = false
  config.action_controller.perform_caching = true

  # Ensures that a master key has been made available in ENV["RAILS_MASTER_KEY"], config/master.key, or an environment
  # key such as config/credentials/production.key. This key is used to decrypt credentials (and other encrypted files).
  # config.require_master_key = true

  # Disable serving static files from `public/`, relying on NGINX/Apache to do so instead.
  # config.public_file_server.enabled = false

  # Compress CSS using a preprocessor.
  # config.assets.css_compressor = :sass

  # Do not fall back to assets pipeline if a precompiled asset is missed.
  config.assets.compile = false

  # Enable serving of images, stylesheets, and JavaScripts from an asset server.
  # config.asset_host = "http://assets.example.com"

  # Specifies the header that your server uses for sending files.
  # config.action_dispatch.x_sendfile_header = "X-Sendfile" # for Apache
  # config.action_dispatch.x_sendfile_header = "X-Accel-Redirect" # for NGINX

  # Assume all access to the app is happening through a SSL-terminating reverse proxy.
  # Can be used together with config.force_ssl for Strict-Transport-Security and secure cookies.
  # config.assume_ssl = true

  # Force all access to the app over SSL, use Strict-Transport-Security, and use secure cookies.
  # FORCE_SSL=false turns this off for running the production image locally over plain HTTP.
  config.force_ssl = ENV["FORCE_SSL"] != "false"

  # Log to STDOUT by default
  config.logger = ActiveSupport::Logger.new(STDOUT)
    .tap  { |logger| logger.formatter = ::Logger::Formatter.new }
    .then { |logger| ActiveSupport::TaggedLogging.new(logger) }

  # Prepend all log lines with the following tags.
  config.log_tags = [ :request_id ]

  # "info" includes generic and useful information about system operation, but avoids logging too much
  # information to avoid inadvertent exposure of personally identifiable information (PII). If you
  # want to log everything, set the level to "debug".
  config.log_level = ENV.fetch("RAILS_LOG_LEVEL", "info")

  # Rails.cache backs the 10-minute weather API cache, its 3-day last
  # good forecast (see WeatherService) and the climate averages (see
  # ClimateAverageService), which keep the app under Open-Meteo's rate limits.
  #
  # With REDIS_URL set (e.g. a Render Key Value instance), the cache lives in
  # Redis, so it survives restarts, deploys and free-tier spin-downs. A file
  # store wouldn't: Render's disk is wiped on each of those. If Redis can't be
  # reached, the store logs it and behaves like a cache miss instead of
  # raising, so the app keeps working, just uncached. The short timeouts stop
  # a slow Redis from holding up page loads, and after 3 errors the circuit
  # breaker skips Redis altogether for 30 seconds, so a hung one delays the
  # app by about 1.5s in total rather than on every cache call. It takes 3
  # because every skipped lookup is an extra Open-Meteo request, which one
  # dropped connection shouldn't cause. `pool: false` uses one shared
  # (thread-safe) Redis client instead of a connection pool: Rails 7.1's pool
  # setup is incompatible with connection_pool 3.x, and this app's light cache
  # traffic doesn't need one.
  #
  # Without REDIS_URL: an in-process memory store. Fine for one instance, but
  # emptied on every restart/deploy.
  config.cache_store =
    if ENV["REDIS_URL"].present?
      [:redis_cache_store, { url: ENV["REDIS_URL"], namespace: "atmos",
                             connect_timeout: 0.5, read_timeout: 0.5, write_timeout: 0.5, reconnect_attempts: 1,
                             circuit_breaker: { error_threshold: 3, error_timeout: 30 },
                             pool: false }]
    else
      :memory_store
    end

  # Enable locale fallbacks for I18n (makes lookups for any locale fall back to
  # the I18n.default_locale when a translation cannot be found).
  config.i18n.fallbacks = true

  # Don't log any deprecations.
  config.active_support.report_deprecations = false

  # Enable DNS rebinding protection and other `Host` header attacks.
  # config.hosts = [
  #   "example.com",     # Allow requests from example.com
  #   /.*\.example\.com/ # Allow requests from subdomains like `www.example.com`
  # ]
  # Skip DNS rebinding protection for the default health check endpoint.
  # config.host_authorization = { exclude: ->(request) { request.path == "/up" } }
end
