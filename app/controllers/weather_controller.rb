class WeatherController < ApplicationController
  DEFAULT_CITY = "Cape Town"
  MAX_SAVED_LOCATIONS = 8

  # One "My Locations" pill. `weather` is nil while the pill is a placeholder
  # (index renders names/coords straight from the cookie) or if its fetch failed.
  LocationPill = Struct.new(:name, :country, :lat, :lon, :weather, keyword_init: true)

  # Only the current location's forecast is fetched here. The two slow parts,
  # the climate-average card (10+ archive requests on a cache miss) and the
  # saved locations' readings (2 requests each), load afterwards via lazy
  # turbo-frames from the *_section actions below, so they never hold up
  # the first paint.
  def index
    @units = resolve_units
    @weather = load_weather
    remember(@weather) if @weather
    @location_saved = location_saved?(@weather)
    @location_pills = location_pills
  rescue WeatherApiError => e
    @weather = fallback_weather
    @error = error_message(e, fallback: @weather)
    @location_pills = []
  end

  def show
    @metric = params[:metric]
    @units = resolve_units
    @weather = load_weather
    remember(@weather) if @weather
    if @metric == "averages" && @weather
      @climate_average = load_climate_average
      @annual_climate = load_annual_climate
    end
  rescue WeatherApiError => e
    @weather = fallback_weather
    @error = error_message(e, fallback: @weather)
  end

  # GET /weather/sections/averages?lat=&lon=&date=&high=&units=
  # The page passes today's high along, so this needs no forecast fetch.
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
    if lat && lon && date && @today_high
      @climate_average = ClimateAverageService.fetch(lat, lon, date, units: @units)
    end
    render layout: false
  end

  # GET /weather/sections/locations?name=&country=&units=
  # name/country identify the city on screen, to mark its pill active.
  def locations_section
    @units = resolve_units
    @location_pills = location_pills(with_weather: true)
    render layout: false
  end

  def save_location
    add_saved_location(name: params[:name], country: params[:country], lat: params[:lat], lon: params[:lon])
    redirect_to root_path
  end

  def remove_location
    remove_saved_location(name: params[:name], country: params[:country])
    redirect_to root_path
  end

  private

  def resolve_units
    units = params[:units].presence || cookies[:atmos_units]
    %w[metric imperial].include?(units) ? units : "metric"
  end

  def load_weather
    if params[:lat].present? && params[:lon].present?
      WeatherService.fetch_by_coords(params[:lat].to_f, params[:lon].to_f,
        name: params[:name].presence, country: params[:country].presence, units: @units)
    elsif cookies[:atmos_lat].present? && cookies[:atmos_lon].present?
      WeatherService.fetch_by_coords(cookies[:atmos_lat].to_f, cookies[:atmos_lon].to_f,
        name: cookies[:atmos_name].presence, country: cookies[:atmos_country].presence, units: @units)
    else
      WeatherService.fetch_by_city(DEFAULT_CITY, units: @units)
    end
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
    WeatherService.fetch_by_city(DEFAULT_CITY, units: @units)
  rescue WeatherApiError
    nil
  end

  # What users see when their weather can't be loaded. The technical detail
  # (host, status, exception) goes to the log instead.
  def error_message(error, fallback:)
    Rails.logger.warn("[weather] #{error.class}: #{error.message} (status: #{error.status.inspect})")
    reason = error.rate_limited? ? "The weather service is busy right now." : "We couldn't reach the weather service."
    fallback ? "#{reason} Showing #{fallback.name} instead." : "#{reason} Please try again in a minute."
  end

  def remember(weather)
    cookies.permanent[:atmos_units] = @units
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

  # A saved location is identified by name + country everywhere (the saved
  # check, add, remove and the active pill), not by coordinates, since the
  # same city reached via search vs. geolocation has slightly different ones.
  def same_location?(entry, name, country)
    entry["name"] == name && entry["country"].to_s == country.to_s
  end

  def location_saved?(weather)
    return false unless weather

    saved_locations.any? { |l| same_location?(l, weather.name, weather.country) }
  end

  def add_saved_location(name:, country:, lat:, lon:)
    return if name.blank? || lat.blank? || lon.blank?

    list = saved_locations.reject { |l| same_location?(l, name, country) }
    list.unshift({ "name" => name, "country" => country.to_s, "lat" => lat.to_f, "lon" => lon.to_f })
    cookies.permanent[:atmos_locations] = list.first(MAX_SAVED_LOCATIONS).to_json
  end

  def remove_saved_location(name:, country:)
    list = saved_locations.reject { |l| same_location?(l, name, country) }
    cookies.permanent[:atmos_locations] = list.to_json
  end

  # One pill per saved location, in cookie order. Without with_weather they
  # are placeholders. With it, each location's weather is fetched in parallel
  # (network-bound, so threads pay off even under the GVL); a location whose
  # fetch fails keeps its pill, just without readings.
  def location_pills(with_weather: false)
    locations = saved_locations
    weathers = with_weather && locations.any? ? fetch_saved_weather(locations) : []
    locations.each_with_index.map do |loc, i|
      LocationPill.new(name: loc["name"].to_s, country: loc["country"].to_s,
                       lat: loc["lat"].to_f, lon: loc["lon"].to_f, weather: weathers[i])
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
