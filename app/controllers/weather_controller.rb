class WeatherController < ApplicationController
  MAX_SAVED_LOCATIONS = 8

  # How far apart (in degrees, up to ~55 km) two same-named places can be and
  # still count as one: search and geolocation put a city at slightly
  # different coordinates, but the many Springfields are much further apart.
  SAME_LOCATION_DEGREES = 0.5
  # The visitor's "today" can be a day off the server's (UTC) in either
  # direction; one more day allows for a forecast that was cached earlier.
  AVERAGES_DATE_SLACK = 2.days

  # One "My Locations" pill. `weather` is nil while the pill is a placeholder
  # (index renders names/coords straight from the cookie) or if its fetch
  # failed. `active` marks the city on screen.
  LocationPill = Struct.new(:name, :country, :lat, :lon, :active, :weather, keyword_init: true)

  # Only the current location's forecast is fetched here. The two slow parts,
  # the climate-average card (10+ archive requests on a cache miss) and the
  # saved locations' readings (2 requests each), load afterwards via lazy
  # turbo-frames from the *_section actions below, so they never hold up
  # the first paint.
  def index
    @units = resolve_units
    remember_units
    load_weather_or_fallback
    @location_saved = location_saved?(@weather)
    @location_pills = location_pills(current: @weather && place_params(@weather))
  end

  def show
    @metric = params[:metric]
    @units = resolve_units
    remember_units
    # No fallback for averages: another city's would cost up to ~90 API calls.
    load_weather_or_fallback(fallback: @metric != "averages")
    return unless @metric == "averages" && @weather

    @climate_average = load_climate_average
    @annual_climate = load_annual_climate if @climate_average # not shown without it
  end

  # GET /weather/sections/averages?lat=&lon=&date=&high=&units=
  # The page passes today's high along, so this needs no forecast fetch. The
  # URL is public and each new place costs 10 API calls, so anything the
  # dashboard wouldn't ask for is turned away (ClimateAverageService also
  # caps the total).
  def averages_section
    @units = resolve_units
    lat = Float(params[:lat], exception: false)
    lon = Float(params[:lon], exception: false)
    @today_high = Float(params[:high], exception: false)
    date = begin
      Date.iso8601(params[:date].to_s)
    rescue Date::Error
      nil
    end
    if lat&.between?(-90, 90) && lon&.between?(-180, 180) && @today_high && averages_date?(date)
      @climate_average = ClimateAverageService.fetch(lat, lon, date, units: @units)
    end
    render layout: false
  end

  # GET /weather/sections/locations?name=&country=&lat=&lon=&units=
  # name/country/lat/lon identify the city on screen, to mark its pill active.
  def locations_section
    @units = resolve_units
    @location_pills = location_pills(current: location_params, with_weather: true)
    render layout: false
  end

  def save_location
    add_saved_location(**location_params)
    redirect_to root_path
  end

  def remove_location
    remove_saved_location(**location_params)
    redirect_to root_path
  end

  private

  def resolve_units
    units = params[:units].presence || cookies[:atmos_units]
    %w[metric imperial].include?(units) ? units : "metric"
  end

  # Kept apart from remember() so the choice sticks even if the weather fails
  # to load. Not for the lazy sections: one left over from before a units
  # change would switch it back.
  def remember_units
    cookies.permanent[:atmos_units] = @units
  end

  # Sets @weather, or on failure @error plus (if wanted) the default city.
  def load_weather_or_fallback(fallback: true)
    @weather = load_weather
    remember(@weather)
  rescue WeatherApiError => e
    # The technical detail (host, status, exception) goes to the log only.
    Rails.logger.warn("[weather] #{e.class}: #{e.message} (status: #{e.status.inspect})")
    # Asking again for a city that was just rate-limited only adds to the limit.
    fallback = false if e.rate_limited? && default_city_requested?
    @weather = fallback ? fallback_weather : nil
    @error = error_message(e) unless @weather && default_city_requested?
  end

  # The place asked for by the URL, else the remembered one; nil means the
  # default city.
  def requested_location
    if params[:lat].present? && params[:lon].present?
      { lat: params[:lat].to_f, lon: params[:lon].to_f,
        name: params[:name].presence, country: params[:country].presence }
    elsif cookies[:atmos_lat].present? && cookies[:atmos_lon].present?
      # A remembered placeholder counts as no name, so the lookup is retried.
      name = cookies[:atmos_name].presence
      { lat: cookies[:atmos_lat].to_f, lon: cookies[:atmos_lon].to_f,
        name: (name unless name == GeocodingService::UNKNOWN_PLACE), country: cookies[:atmos_country].presence }
    end
  end

  # Whether the fallback would be the same forecast (they're cached by
  # coordinates rounded to 2 places) as the one asked for.
  def default_city_requested?
    location = requested_location || WeatherService::DEFAULT_CITY
    location.values_at(:lat, :lon).map { |c| c.round(2) } ==
      WeatherService::DEFAULT_CITY.values_at(:lat, :lon).map { |c| c.round(2) }
  end

  def load_weather
    location = requested_location
    return WeatherService.fetch_default_city(units: @units) unless location

    WeatherService.fetch_by_coords(location[:lat], location[:lon],
                                   name: location[:name], country: location[:country], units: @units)
  end

  def averages_date?(date)
    date&.between?(Date.current - AVERAGES_DATE_SLACK, Date.current + AVERAGES_DATE_SLACK)
  end

  # Only the Averages detail page calls this now; the dashboard card loads
  # it lazily via averages_section.
  def load_climate_average
    date = Date.parse(@weather.current["time"])
    ClimateAverageService.fetch(@weather.latitude, @weather.longitude, date, units: @units)
  rescue ArgumentError, TypeError
    nil
  end

  def load_annual_climate
    ClimateAverageService.fetch_annual(@weather.latitude, @weather.longitude, units: @units)
  end

  def fallback_weather
    WeatherService.fetch_default_city(units: @units)
  rescue WeatherApiError
    nil
  end

  # What users see when their weather can't be loaded.
  def error_message(error)
    reason =
      if error.rate_limited? then "The weather service is busy right now."
      elsif error.status then "The weather service couldn't answer that request."
      else "We couldn't reach the weather service."
      end
    @weather ? "#{reason} Showing #{@weather.name} instead." : "#{reason} Please try again in a minute."
  end

  def remember(weather)
    cookies.permanent[:atmos_lat] = weather.latitude.to_s
    cookies.permanent[:atmos_lon] = weather.longitude.to_s
    cookies.permanent[:atmos_name] = weather.name
    cookies.permanent[:atmos_country] = weather.country.to_s
  end

  # ---------- My Locations (cookie-backed, no DB/auth in this app) ----------
  # The cookie is client-controlled, so treat its contents as untrusted. Drop
  # any non-Hash entries and cap the list length before it's ever used, not
  # just on write, so a hand-crafted cookie can't force location_pills
  # to spawn unbounded threads/API calls or blow up on a non-hash entry.
  def saved_locations
    list = JSON.parse(cookies[:atmos_locations].presence || "[]")
    return [] unless list.is_a?(Array)

    list.select { |l| l.is_a?(Hash) }.first(MAX_SAVED_LOCATIONS)
  rescue JSON::ParserError
    []
  end

  # A saved location is identified by name, country and rough position
  # everywhere (the saved check, add, remove and the active pill). See
  # SAME_LOCATION_DEGREES for why the position is only rough.
  def same_location?(entry, name:, country:, lat:, lon:)
    entry["name"] == name && entry["country"].to_s == country.to_s &&
      (entry["lat"].to_f - lat.to_f).abs <= SAME_LOCATION_DEGREES &&
      (entry["lon"].to_f - lon.to_f).abs <= SAME_LOCATION_DEGREES
  end

  def location_params
    { name: params[:name], country: params[:country], lat: params[:lat], lon: params[:lon] }
  end

  def place_params(weather)
    { name: weather.name, country: weather.country, lat: weather.latitude, lon: weather.longitude }
  end

  def location_saved?(weather)
    return false unless weather

    saved_locations.any? { |l| same_location?(l, **place_params(weather)) }
  end

  def add_saved_location(name:, country:, lat:, lon:)
    return if name.blank? || lat.blank? || lon.blank?

    list = saved_locations.reject { |l| same_location?(l, name: name, country: country, lat: lat, lon: lon) }
    list.unshift({ "name" => name, "country" => country.to_s, "lat" => lat.to_f, "lon" => lon.to_f })
    cookies.permanent[:atmos_locations] = list.first(MAX_SAVED_LOCATIONS).to_json
  end

  def remove_saved_location(**location)
    list = saved_locations.reject { |l| same_location?(l, **location) }
    cookies.permanent[:atmos_locations] = list.to_json
  end

  # One pill per saved location, in cookie order. Without with_weather they
  # are placeholders. With it, each location's weather is fetched in parallel
  # (network-bound, so threads pay off even under the GVL); a location whose
  # fetch fails keeps its pill, just without readings.
  def location_pills(current:, with_weather: false)
    locations = saved_locations
    weathers = with_weather && locations.any? ? fetch_saved_weather(locations) : []
    locations.each_with_index.map do |loc, i|
      LocationPill.new(name: loc["name"].to_s, country: loc["country"].to_s,
                       lat: loc["lat"].to_f, lon: loc["lon"].to_f, weather: weathers[i],
                       active: current.present? && same_location?(loc, **current))
    end
  end

  def fetch_saved_weather(locations)
    ConcurrentFetch.map(locations) do |loc|
      WeatherService.fetch_by_coords(loc["lat"].to_f, loc["lon"].to_f,
                                     name: loc["name"], country: loc["country"], units: @units)
    rescue WeatherApiError
      nil
    end
  end
end
