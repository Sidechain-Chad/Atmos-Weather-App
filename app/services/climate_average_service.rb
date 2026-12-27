# Compares today's forecast high/low against the historical average for this
# calendar day over the past 10 years, via Open-Meteo's archive API.
#
# Request cost: Open-Meteo counts a request for up to 2 weeks of data as one
# API call (longer spans count as several, roughly one per 14 days). So
# rather than one single-day request per past year *every day*, each past
# year is fetched as a 14-day block: same 10 requests, about the same 10 calls,
# but the cached block then answers the next 13 days too, about 14x fewer calls.
# Asking for all 10 years in one request would be worse (~260 calls).
#
# Fetches run in small concurrent batches rather than all 10 at once, because
# firing 10 simultaneous requests reliably trips Open-Meteo's 429, silently
# losing years. Anything that failed gets a single retry, except that a 429
# stops the whole lookup: more requests would only prolong the rate limit.
module ClimateAverageService
  ARCHIVE_URL = "https://archive-api.open-meteo.com/v1/archive"
  YEARS_BACK = 10
  BATCH_SIZE = 3
  BLOCK_DAYS = 14 # the most data Open-Meteo bills as a single API call
  # Annual chart uses whole-year archive pulls (one request covers all 12
  # months), so a handful of years is enough without the request count
  # ballooning the way a per-month/per-year matrix would.
  ANNUAL_YEARS_BACK = 3
  # Complete results are kept as long as they're useful: a block for its 14
  # days (+1 for timezones), the annual chart for 30 days (it only covers past
  # years, which don't change). A partial one (some years lost to 429s) is
  # kept only briefly so the next visit can fill it in, and a total failure
  # only for a minute, so reloads during an outage don't add to it.
  BLOCK_TTL = (BLOCK_DAYS + 1).days
  ANNUAL_TTL = 30.days
  PARTIAL_TTL = 1.hour
  FAILURE_TTL = 1.minute
  # Most API calls (by Open-Meteo's count) uncached lookups may spend per
  # hour, across all visitors. The free tier allows 10,000 calls a day, and
  # anyone can request averages for any coordinates, so without a cap one
  # script could use up the forecasts' quota too. At 300 an hour the averages
  # never take more than about 7,200 of it. Cached averages cost nothing.
  HOURLY_BUDGET = 300
  BLOCK_COST = YEARS_BACK
  ANNUAL_COST = ANNUAL_YEARS_BACK * 26 # 52 weeks, one call per 2

  Result = Struct.new(:avg_high, :avg_low, :years, keyword_init: true)

  def self.fetch(lat, lon, date, units: "metric")
    block = block_start(date)
    cache_key = "climate_block/#{lat.round(2)}/#{lon.round(2)}/#{block.iso8601}/#{units}"
    by_year = cached(cache_key, BLOCK_TTL, cost: BLOCK_COST) { fetch_block(lat, lon, block, units) }
    return nil unless by_year

    pairs = by_year.values.filter_map { |days| days[date.strftime("%m-%d")] }
    return nil if pairs.empty?

    Result.new(avg_high: average(pairs.map(&:first)), avg_low: average(pairs.map(&:last)), years: pairs.size)
  end

  # Blocks are fixed 14-day slices of the year, counted from Jan 1, so every
  # date maps to exactly one cached block. The last block of a year is
  # shorter (it never runs into the next year).
  def self.block_start(date)
    date - ((date.yday - 1) % BLOCK_DAYS)
  end

  # Returns [{ year => { "MM-DD" => [high, low] } }, complete?].
  def self.fetch_block(lat, lon, block, units)
    years = ((block.year - YEARS_BACK)...block.year).to_a
    block_end = [block + (BLOCK_DAYS - 1), block.end_of_year].min

    by_year = {}
    # Fetches a batch of years; false if it was rate-limited (which ends all?).
    fetch_batch = lambda do |batch|
      results = ConcurrentFetch.map(batch) { |year| fetch_range(lat, lon, *range_in(year, block, block_end), units) }
      batch.zip(results) { |year, days| by_year[year] = days if days.is_a?(Hash) }
      results.exclude?(:rate_limited)
    end
    years.each_slice(BATCH_SIZE).all?(&fetch_batch) &&
      (years - by_year.keys).each_slice(1).all?(&fetch_batch)
    return [nil, false] if by_year.empty?

    [by_year, by_year.size == years.size]
  end

  # The block's calendar days in an earlier year. Mapped by month/day at both
  # ends (not by length), so a block spanning Feb 29 still reaches its last
  # day in leap and non-leap years alike. (For a leap year that can make the
  # range 15 days, billed as slightly over one call.) No block starts or ends
  # on Feb 29 itself, so both dates always exist.
  def self.range_in(year, block, block_end)
    [block, block_end].map { |date| Date.new(year, date.month, date.day) }
  end

  # Yields for [value, complete?] on a cache miss if the hourly budget covers
  # `cost`, and stores the value for `ttl` if complete, PARTIAL_TTL if not,
  # FAILURE_TTL if nil.
  def self.cached(cache_key, ttl, cost:)
    hit = Rails.cache.read(cache_key)
    return (hit unless hit == :failed) if hit
    return nil unless spend(cost)

    value, complete = yield
    expires_in = complete ? ttl : PARTIAL_TTL
    expires_in = FAILURE_TTL if value.nil?
    Rails.cache.write(cache_key, value.nil? ? :failed : value, expires_in: expires_in)
    value
  end

  # Takes `cost` from this hour's budget, or returns false if too little is
  # left. (increment returns nil without a working cache, which counts as 0.)
  def self.spend(cost)
    key = "climate_budget/#{Time.now.utc.strftime("%Y-%m-%dT%H")}"
    return true if Rails.cache.increment(key, cost, expires_in: 1.hour).to_i <= HOURLY_BUDGET

    Rails.cache.decrement(key, cost, expires_in: 1.hour)
    Rails.logger.warn("[climate] hourly API budget reached, skipping an uncached lookup")
    false
  end

  # { "MM-DD" => [high, low] } for each day in the range that has both
  # readings, nil if the request failed or returned nothing usable, or
  # :rate_limited.
  def self.fetch_range(lat, lon, first, last, units)
    json = HttpJson.get(ARCHIVE_URL,
      latitude: lat, longitude: lon, start_date: first.iso8601, end_date: last.iso8601,
      daily: "temperature_2m_max,temperature_2m_min", timezone: "auto",
      temperature_unit: units == "imperial" ? "fahrenheit" : "celsius")
    times = json.dig("daily", "time") || []
    highs = json.dig("daily", "temperature_2m_max") || []
    lows = json.dig("daily", "temperature_2m_min") || []

    times.each_with_index.filter_map { |t, i| [t[5, 5], [highs[i], lows[i]]] if highs[i] && lows[i] }.to_h.presence
  rescue WeatherApiError => e
    :rate_limited if e.rate_limited?
  end

  def self.average(values)
    (values.sum / values.size.to_f).round(1)
  end

  # Monthly normals for the "Annual Temperature" chart use one archive request
  # per year (each covering all 12 months) rather than fetching per-day
  # averages 12 times over, which would multiply the request count for no
  # real accuracy gain at this chart's scale.
  def self.fetch_annual(lat, lon, units: "metric")
    # The year is in the key because the set of years averaged shifts on Jan 1.
    cache_key = "climate_average_annual/#{lat.round(2)}/#{lon.round(2)}/#{Date.current.year}/#{units}"
    cached(cache_key, ANNUAL_TTL, cost: ANNUAL_COST) { compute_annual(lat, lon, units) }
  end

  # Returns [monthly, complete?].
  def self.compute_annual(lat, lon, units)
    years = ((Date.current.year - ANNUAL_YEARS_BACK)...Date.current.year).to_a
    by_year = []
    years.each do |year|
      data = fetch_year(lat, lon, year, units)
      break if data == :rate_limited

      by_year << data if data
    end
    return [nil, false] if by_year.empty?

    monthly = (1..12).filter_map do |month|
      highs = by_year.flat_map { |data| data[month]&.map(&:first) || [] }
      lows  = by_year.flat_map { |data| data[month]&.map(&:last) || [] }
      next nil if highs.empty?

      { month: month, avg_high: average(highs), avg_low: average(lows) }
    end
    [monthly.presence, by_year.size == years.size]
  end

  def self.fetch_year(lat, lon, year, units)
    json = HttpJson.get(ARCHIVE_URL,
      latitude: lat, longitude: lon,
      start_date: Date.new(year, 1, 1).iso8601, end_date: Date.new(year, 12, 31).iso8601,
      daily: "temperature_2m_max,temperature_2m_min", timezone: "auto",
      temperature_unit: units == "imperial" ? "fahrenheit" : "celsius")
    times = json.dig("daily", "time") || []
    highs = json.dig("daily", "temperature_2m_max") || []
    lows = json.dig("daily", "temperature_2m_min") || []

    by_month = Hash.new { |h, k| h[k] = [] }
    times.each_with_index do |t, i|
      next unless highs[i] && lows[i]

      by_month[Date.parse(t).month] << [highs[i], lows[i]]
    end
    by_month
  rescue WeatherApiError => e
    :rate_limited if e.rate_limited?
  end

  private_class_method :block_start, :fetch_block, :range_in, :cached, :spend, :fetch_range,
                       :average, :compute_annual, :fetch_year
end
