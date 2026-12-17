# Compares today's forecast high/low against the historical average for this
# calendar day over the past 10 years, via Open-Meteo's archive API.
#
# Request cost: Open-Meteo counts a request for up to 2 weeks of data as one
# API call (longer spans count as several, roughly one per 14 days). So
# rather than one single-day request per past year *every day*, each past
# year is fetched as a 14-day block: same 10 requests, same 10 calls, but the
# cached block then answers the next 13 days too, about 14x fewer calls. Asking
# for all 10 years in one request would be worse (~260 calls).
#
# Fetches run in small concurrent batches rather than all 10 at once, because
# firing 10 simultaneous requests reliably trips Open-Meteo's 429, silently
# losing years. A batched pass, plus a single retry for anything that still
# failed, gets all 10 without hammering the API.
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
  # (nil) isn't cached at all.
  BLOCK_TTL = (BLOCK_DAYS + 1).days
  ANNUAL_TTL = 30.days
  PARTIAL_TTL = 1.hour

  Result = Struct.new(:avg_high, :avg_low, :years, keyword_init: true)

  def self.fetch(lat, lon, date, units: "metric")
    block = block_start(date)
    cache_key = "climate_block/#{lat.round(2)}/#{lon.round(2)}/#{block.iso8601}/#{units}"
    by_year = cached(cache_key, BLOCK_TTL) { fetch_block(lat, lon, block, units) }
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
    fetch_year_range = ->(year) { fetch_range(lat, lon, *range_in(year, block, block_end), units) }

    results = fetch_in_batches(years, &fetch_year_range)
    years.each_index.select { |i| results[i].nil? }.each { |i| results[i] = fetch_year_range.call(years[i]) }

    by_year = years.zip(results).select { |_, days| days }.to_h
    return [nil, false] if by_year.empty?

    [by_year, by_year.size == years.size]
  end

  # The block's calendar days in an earlier year. Mapped by month/day at both
  # ends (not by length), so a block spanning Feb 29 still reaches its last
  # day in leap and non-leap years alike.
  def self.range_in(year, block, block_end)
    first = same_day_in(year, block) || Date.new(year, 3, 1)       # block starts Feb 29
    last = same_day_in(year, block_end) || Date.new(year, 2, 28)   # block ends Feb 29
    [first, last]
  end

  # Yields for [value, complete?] on a cache miss, and stores the value for
  # `ttl` if complete, PARTIAL_TTL if not (nil is never stored).
  def self.cached(cache_key, ttl)
    hit = Rails.cache.read(cache_key)
    return hit unless hit.nil?

    value, complete = yield
    Rails.cache.write(cache_key, value, expires_in: complete ? ttl : PARTIAL_TTL) unless value.nil?
    value
  end

  def self.fetch_in_batches(items, &block)
    items.each_slice(BATCH_SIZE).flat_map { |batch| ConcurrentFetch.map(batch, &block) }
  end

  # { "MM-DD" => [high, low] } for each day in the range that has both
  # readings, or nil if the request failed or returned nothing usable.
  def self.fetch_range(lat, lon, first, last, units)
    json = HttpJson.get(ARCHIVE_URL,
      latitude: lat, longitude: lon, start_date: first.iso8601, end_date: last.iso8601,
      daily: "temperature_2m_max,temperature_2m_min", timezone: "auto",
      temperature_unit: units == "imperial" ? "fahrenheit" : "celsius")
    times = json.dig("daily", "time") || []
    highs = json.dig("daily", "temperature_2m_max") || []
    lows = json.dig("daily", "temperature_2m_min") || []

    times.each_with_index.filter_map { |t, i| [t[5, 5], [highs[i], lows[i]]] if highs[i] && lows[i] }.to_h.presence
  rescue WeatherApiError
    nil
  end

  def self.same_day_in(year, date)
    Date.new(year, date.month, date.day)
  rescue ArgumentError
    nil # Feb 29 falling on a non-leap year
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
    cached(cache_key, ANNUAL_TTL) { compute_annual(lat, lon, units) }
  end

  # Returns [monthly, complete?].
  def self.compute_annual(lat, lon, units)
    years = ((Date.current.year - ANNUAL_YEARS_BACK)...Date.current.year).to_a
    by_year = years.filter_map { |y| fetch_year(lat, lon, y, units) }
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
  rescue WeatherApiError
    nil
  end

  private_class_method :block_start, :fetch_block, :range_in, :cached, :fetch_in_batches, :fetch_range,
                       :same_day_in, :average, :compute_annual, :fetch_year
end
