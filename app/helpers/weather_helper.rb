module WeatherHelper
  # ---------- unit helpers (values already arrive pre-converted from Open-Meteo) ----------
  def wx_round(value)
    value.nil? ? "—" : value.round
  end

  def wind_unit(units)
    units == "imperial" ? "mph" : "km/h"
  end

  def visibility_unit(units)
    units == "imperial" ? "mi" : "km"
  end

  def visibility_value(meters, units)
    return "—" if meters.nil?

    km = meters / 1000.0
    units == "imperial" ? (km * 0.621371).round(1) : km.round(1)
  end

  # Visibility values compare against unit-appropriate thresholds (km vs mi).
  def visibility_summary(value, units)
    return "Visibility data isn't available right now." unless value.is_a?(Numeric)

    clear, hazy = units == "imperial" ? [6, 3] : [10, 5]
    return "Perfectly clear view." if value > clear
    return "Slight haze in the distance." if value > hazy

    "Reduced by fog or precipitation."
  end

  # Apparent minus actual temperature, rounded, or nil if either is missing.
  def feels_like_diff(current)
    feels = current["apparent_temperature"]
    temp = current["temperature_2m"]
    (feels - temp).round if feels && temp
  end

  FEELS_LIKE_WINDY = { "metric" => 15, "imperial" => 9 }.freeze # km/h or mph
  FEELS_LIKE_HUMID = 60 # % relative humidity

  # Apparent temperature folds in wind, humidity and sunshine, so only name a
  # cause when the current reading plausibly explains the difference, rather
  # than always blaming wind for "cooler" and humidity for "warmer".
  # Returns :wind, :humidity, or nil.
  def feels_like_cause(current, units)
    diff = feels_like_diff(current)
    return nil if diff.nil? || diff.zero?

    wind = current["wind_speed_10m"]
    humidity = current["relative_humidity_2m"]
    return :wind if diff.negative? && wind && wind >= FEELS_LIKE_WINDY.fetch(units, 15)
    return :humidity if diff.positive? && humidity && humidity >= FEELS_LIKE_HUMID

    nil
  end

  # One-line summary for the Feels Like card/page, or nil if a reading is missing.
  def feels_like_sentence(current, units)
    diff = feels_like_diff(current)
    return nil if diff.nil?
    return "Similar to the actual temperature." if diff.zero?

    case feels_like_cause(current, units)
    when :wind then "Wind is making it feel #{diff.abs}° cooler."
    when :humidity then "Humidity is making it feel #{diff}° warmer."
    else "Feels #{diff.abs}° #{diff.negative? ? "cooler" : "warmer"} than the actual temperature."
    end
  end

  # Inches need two decimals: 0.04 in would otherwise read as "0.0".
  def precipitation_amount(value, units)
    format(units == "imperial" ? "%.2f" : "%.1f", value || 0)
  end

  def pressure_category(hpa)
    return "—" unless hpa.is_a?(Numeric)
    return "Low" if hpa < 1000
    return "High" if hpa > 1020

    "Normal"
  end

  def humidity_comfort(humidity)
    return "—" if humidity.nil?
    return "Dry" if humidity < 40
    return "Comfortable" if humidity < 60
    return "Humid" if humidity < 75

    "Very Humid"
  end

  def uv_label(uv)
    return "Low" if uv < 3
    return "Moderate" if uv < 6
    return "High" if uv < 8
    return "Very High" if uv < 11

    "Extreme"
  end

  def aqi_label(aqi)
    return "Good" if aqi < 50
    return "Moderate" if aqi < 100
    return "Unhealthy (SG)" if aqi < 150
    return "Unhealthy" if aqi < 200

    "Hazardous"
  end

  def wind_compass_label(deg)
    return "—" if deg.nil?

    %w[N NE E SE S SW W NW][(((deg % 360) + 22.5) / 45).to_i % 8]
  end

  BEAUFORT_SCALE = [
    [1, "0 Calm"],
    [6, "1 Light Air"],
    [12, "2 Light Breeze"],
    [20, "3 Gentle Breeze"],
    [29, "4 Moderate Breeze"],
    [39, "5 Fresh Breeze"],
    [50, "6 Strong Breeze"],
    [62, "7 Near Gale"],
    [75, "8 Gale"],
    [89, "9 Strong Gale"],
    [103, "10 Storm"],
    [118, "11 Violent Storm"]
  ].freeze

  def beaufort_label(speed, units)
    return "—" if speed.nil?

    kmh = units == "imperial" ? speed * 1.60934 : speed
    _, label = BEAUFORT_SCALE.find { |threshold, _| kmh < threshold }
    label || "12 Hurricane"
  end

  def pressure_trend_label(values)
    values = values.compact
    return "Steady" if values.size < 2

    diff = values.last - values.first
    return "Rising" if diff > 1
    return "Falling" if diff < -1

    "Steady"
  end

  # Ordered low to high; the pollen meters light one segment per level up to
  # the current one (colours: .level-0 … .level-3 in weather.css).
  POLLEN_LEVELS = ["Low", "Moderate", "High", "Very High"].freeze

  def pollen_level(value)
    return POLLEN_LEVELS[0] if value.nil? || value < 20
    return POLLEN_LEVELS[1] if value < 50
    return POLLEN_LEVELS[2] if value < 100

    POLLEN_LEVELS[3]
  end

  METRIC_TITLES = {
    "uv" => "UV Index", "sunset" => "Sunset", "wind" => "Wind", "feels-like" => "Feels Like",
    "humidity" => "Humidity", "visibility" => "Visibility", "pressure" => "Pressure",
    "air-quality" => "Air Quality", "precipitation" => "Precipitation",
    "moon" => "Moon", "pollen" => "Pollen", "averages" => "Averages"
  }.freeze

  def metric_title(metric)
    METRIC_TITLES[metric] || metric.to_s.titleize
  end

  # Index of the hourly slot holding "now". The hourly series is on the hour
  # while current.time usually falls mid-hour, so this is the last slot at or
  # before it (the hourly card's "Now" column).
  def current_hour_index(weather)
    weather.hourly["time"].rindex { |t| t <= weather.current["time"] } || 0
  end

  # Today's hourly series for `field`, starting at the current hour.
  def hourly_window(weather, field, count: 24)
    Array(weather.hourly[field])[current_hour_index(weather), count] || []
  end

  HOURLY_ALERT_KIND_RANK = { "drizzle" => 0, "rain" => 1, "sleet" => 2, "snow" => 3, "hail" => 4, "thunder" => 5 }.freeze
  ALERT_MIN_CHANCE = 40 # %; hours with no probability reading still count

  # [index, decoded code] for each hour in the next `window` hours (starting
  # with the current one) that's forecast to precipitate with a high enough
  # chance. Shared by both alert headlines below.
  def precipitation_hours(weather, window)
    codes = weather.hourly["weather_code"]
    pops = weather.hourly["precipitation_probability"]
    first = current_hour_index(weather)
    last = [first + window, weather.hourly["time"].length].min - 1

    (first..last).filter_map do |idx|
      decoded = WeatherCode.decode(codes[idx])
      next unless HOURLY_ALERT_KIND_RANK.key?(decoded.kind)

      pop = pops&.[](idx)
      [idx, decoded] unless pop && pop < ALERT_MIN_CHANCE
    end
  end

  # Sort key for "how bad": precipitation type first, then intensity.
  def precipitation_rank(decoded)
    severity =
      if decoded.label.start_with?("Heavy", "Violent") then 2
      elsif decoded.label.start_with?("Light") then 0
      else 1
      end
    [HOURLY_ALERT_KIND_RANK[decoded.kind], severity]
  end

  def alert_hour_label(weather, idx)
    "#{format("%02d", weather.hourly["time"][idx][11, 2].to_i)}:00"
  end

  # Headline for the worst precipitation expected within the visible hourly
  # window (same 12-hour span shown in the hourly forecast card), e.g.
  # "Heavy rain expected around 15:00." Equally bad hours keep the earliest
  # (max_by returns the first maximum). Returns nil if nothing notable.
  def hourly_alert_text(weather, window: 12)
    idx, decoded = precipitation_hours(weather, window).max_by { |_, d| precipitation_rank(d) }
    return nil unless idx

    text = decoded.label[0] + decoded.label[1..].downcase
    return "#{text} right now." if idx == current_hour_index(weather)

    "#{text} expected around #{alert_hour_label(weather, idx)}."
  end

  HERO_ALERT_KIND_NOUN = {
    "drizzle" => "Drizzle", "rain" => "Rain", "sleet" => "Sleet",
    "snow" => "Snow", "hail" => "Hail", "thunder" => "Thunderstorms"
  }.freeze

  # Short heads-up for the hero pill, e.g. "Rain expected for the next hour"
  # or "Snow expected around 17:00." Favors the soonest upcoming precipitation
  # (urgency) rather than the worst severity used by hourly_alert_text.
  def hero_alert_text(weather, window: 6)
    idx, decoded = precipitation_hours(weather, window).first
    return nil unless idx

    noun = HERO_ALERT_KIND_NOUN.fetch(decoded.kind, "Rain")
    return "#{noun} expected for the next hour" if idx <= current_hour_index(weather) + 1

    "#{noun} expected around #{alert_hour_label(weather, idx)}"
  end
end
