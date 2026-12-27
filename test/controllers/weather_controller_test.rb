require "test_helper"
require "minitest/mock"

class WeatherControllerTest < ActionDispatch::IntegrationTest
  test "should get index" do
    WeatherService.stub :fetch_default_city, fake_weather do
      ClimateAverageService.stub :fetch, fake_climate_average do
        get root_url
        assert_response :success
      end
    end
  end

  test "index markup is zoomable, labelled and keyboard reachable" do
    WeatherService.stub :fetch_default_city, fake_weather do
      WeatherService.stub :fetch_by_coords, fake_weather do
        ClimateAverageService.stub :fetch, fake_climate_average do
          post weather_locations_url, params: { name: "Cape Town", country: "ZA", lat: -33.9, lon: 18.4 }
          get root_url
        end
      end
    end

    assert_select "html[lang=en]"
    assert_select "meta[name=viewport]" do |(meta)|
      assert_no_match(/user-scalable|maximum-scale/, meta["content"])
    end
    assert_select "input.search-input[role=combobox][aria-controls=search-results][aria-expanded=false][aria-label]"
    assert_select "#search-results[role=listbox]"
    assert_select "button.city-pill[type=button][aria-current=true]", 1
    assert_equal 1, css_select(".hero").first.text.scan("Clear").size, "condition label should appear once in the hero"
  end

  test "should get each metric detail page" do
    WeatherService.stub :fetch_default_city, fake_weather do
      ClimateAverageService.stub :fetch, fake_climate_average do
        get root_url # establishes the atmos_lat/lon cookies show relies on
      end
      %w[uv sunset wind feels-like humidity visibility pressure air-quality precipitation moon pollen averages].each do |metric|
        WeatherService.stub :fetch_by_coords, fake_weather do
          ClimateAverageService.stub :fetch, fake_climate_average do
            ClimateAverageService.stub :fetch_annual, fake_annual_climate do
              get weather_metric_url(metric)
              assert_response :success, "expected #{metric} to render"
            end
          end
        end
      end
    end
  end

  # Open-Meteo returns null for individual readings it doesn't have (e.g. no
  # visibility at some stations, a missing hourly slot), so every page must
  # render with gaps rather than 500.
  test "renders the dashboard and every detail page when readings are missing" do
    failures = []
    WeatherService.stub :fetch_default_city, sparse_weather do
      WeatherService.stub :fetch_by_coords, sparse_weather do
        ClimateAverageService.stub :fetch, fake_climate_average do
          ClimateAverageService.stub :fetch_annual, fake_annual_climate do
            ([nil] + %w[uv sunset wind feels-like humidity visibility pressure air-quality precipitation moon pollen averages]).each do |metric|
              get(metric ? weather_metric_url(metric) : root_url)
              failures << "#{metric || 'index'}: #{response.status}" unless response.successful?
            rescue StandardError => e
              failures << "#{metric || 'index'}: #{e.class}: #{e.message.lines.first&.strip}"
            end
          end
        end
      end
    end

    assert_empty failures
  end

  test "can save and remove a location" do
    WeatherService.stub :fetch_default_city, fake_weather do
      WeatherService.stub :fetch_by_coords, fake_weather do
        ClimateAverageService.stub :fetch, fake_climate_average do
          get root_url
          assert_no_match(/Saved/, @response.body)

          post weather_locations_url, params: { name: "Cape Town", country: "ZA", lat: -33.9, lon: 18.4 }
          assert_redirected_to root_url
          follow_redirect!
          assert_match(/Saved/, @response.body)
          assert_match(/MY LOCATIONS/, @response.body)

          delete "/weather/locations", params: { name: "Cape Town", country: "ZA", lat: -33.9, lon: 18.4 }
          assert_redirected_to root_url
          follow_redirect!
          assert_no_match(/MY LOCATIONS/, @response.body)
        end
      end
    end
  end

  test "removes a saved location even when viewed at different coordinates" do
    WeatherService.stub :fetch_default_city, fake_weather do
      WeatherService.stub :fetch_by_coords, fake_weather do
        ClimateAverageService.stub :fetch, fake_climate_average do
          # Saved from search at the city's centre...
          post weather_locations_url, params: { name: "Cape Town", country: "ZA", lat: -33.92, lon: 18.42 }
          get root_url
          assert_match(/★ Saved/, @response.body)

          # ...then un-saved while viewing it via geolocation, at other coords.
          delete "/weather/locations", params: { name: "Cape Town", country: "ZA", lat: -33.95, lon: 18.47 }
          follow_redirect!
          assert_no_match(/★ Saved/, @response.body)
          assert_no_match(/MY LOCATIONS/, @response.body)
        end
      end
    end
  end

  test "renders with a malformed/oversized saved-locations cookie" do
    valid_entries = (1..12).map { |i| { "name" => "City#{i}", "country" => "ZA", "lat" => i.to_f, "lon" => i.to_f } }
    oversized = [1, "not a hash", nil, true] + valid_entries
    fetched = []

    WeatherService.stub :fetch_default_city, fake_weather do
      WeatherService.stub :fetch_by_coords, ->(lat, lon, **) { fetched << [lat, lon]; fake_weather } do
        ClimateAverageService.stub :fetch, fake_climate_average do
          cookies[:atmos_locations] = oversized.to_json
          get root_url
          assert_response :success
          get weather_locations_section_url
          assert_response :success
        end
      end
    end

    assert_operator fetched.size, :<=, WeatherController::MAX_SAVED_LOCATIONS
  end

  # ---------- error messages ----------

  test "a rate-limited fetch shows a plain message and the fallback city, not the raw error" do
    cookies[:atmos_lat] = "51.5"
    cookies[:atmos_lon] = "-0.1"
    cookies[:atmos_name] = "London"
    WeatherService.stub :fetch_by_coords, ->(*, **) { raise WeatherApiError.new("api.open-meteo.com responded with 429", status: 429) } do
      WeatherService.stub :fetch_default_city, fake_weather do
        get root_url
      end
    end

    assert_response :success
    assert_select ".atmos-alert", text: "The weather service is busy right now. Showing Cape Town instead."
    assert_no_match(/responded with|429/, response.body)
  end

  test "an unreachable service with no fallback asks to try again" do
    WeatherService.stub :fetch_default_city, ->(*, **) { raise WeatherApiError, "Failed to open TCP connection" } do
      get root_url
      assert_select ".atmos-alert", text: "We couldn't reach the weather service. Please try again in a minute."

      get weather_metric_url("uv")
      assert_select ".atmos-alert", text: "We couldn't reach the weather service. Please try again in a minute."
    end
    assert_no_match(/TCP/, response.body)
  end

  test "an error response from the service isn't reported as unreachable" do
    WeatherService.stub :fetch_by_coords, ->(*, **) { raise WeatherApiError.new("responded with 400", status: 400) } do
      WeatherService.stub :fetch_default_city, fake_weather do
        get root_url(lat: 999, lon: 0, name: "X")
      end
    end
    assert_select ".atmos-alert", text: "The weather service couldn't answer that request. Showing Cape Town instead."
  end

  test "no alert when the retry loads the very city that was asked for" do
    attempts = 0
    WeatherService.stub :fetch_default_city, ->(*, **) { (attempts += 1) == 1 ? raise(WeatherApiError, "timeout") : fake_weather } do
      get root_url
    end
    assert_select ".hero-loc", text: "Cape Town, ZA"
    assert_select ".atmos-alert", 0
  end

  test "a rate-limited default city isn't requested a second time" do
    attempts = 0
    WeatherService.stub :fetch_default_city, ->(*, **) { attempts += 1; raise WeatherApiError.new("429", status: 429) } do
      get root_url
    end
    assert_equal 1, attempts
    assert_select ".atmos-alert", text: "The weather service is busy right now. Please try again in a minute."
  end

  test "saved locations stay available, and the save button correct, when a city fails" do
    cookies[:atmos_locations] = [{ name: "Cape Town", country: "ZA", lat: -33.9, lon: 18.4 },
                                 { name: "Lima", country: "PE", lat: -12.0, lon: -77.0 }].to_json
    WeatherService.stub :fetch_by_coords, ->(*, **) { raise WeatherApiError, "down" } do
      WeatherService.stub :fetch_default_city, fake_weather do
        get root_url(lat: 59.9, lon: 10.7, name: "Oslo", country: "NO")
      end
    end
    assert_select "button.city-pill", 2
    assert_match(/★ Saved/, response.body)
  end

  test "the chosen units stick even if the weather fails to load" do
    WeatherService.stub :fetch_by_coords, ->(*, **) { raise WeatherApiError, "down" } do
      WeatherService.stub :fetch_default_city, fake_weather do
        get root_url(lat: 59.9, lon: 10.7, name: "Oslo", units: "imperial")
      end
    end

    requested_units = nil
    WeatherService.stub :fetch_by_coords, ->(*, units:, **) { requested_units = units; fake_weather } do
      get root_url(lat: -12.0, lon: -77.0, name: "Lima")
    end
    assert_equal "imperial", requested_units
  end

  test "a failed name lookup is tried again on the next visit" do
    names = []
    unnamed = fake_weather.tap { |w| w.name = GeocodingService::UNKNOWN_PLACE }
    WeatherService.stub :fetch_by_coords, ->(*, name:, **) { names << name; unnamed } do
      get root_url(lat: -33.9, lon: 18.4)
      assert_select ".hero-loc", text: /Current Location/
      get root_url
    end
    assert_equal [nil, nil], names, "a blank name is what triggers the lookup"
  end

  test "says when the weather was last updated if it isn't live, and only then" do
    travel_to Time.utc(2026, 7, 4, 12)
    { nil => 0, 26.hours.ago => 1 }.each do |last_updated, notes|
      weather = fake_weather.tap { |w| w.last_updated = last_updated }
      WeatherService.stub :fetch_default_city, weather do
        WeatherService.stub :fetch_by_coords, weather do
          [root_url, weather_metric_url("uv")].each do |url|
            get url
            assert_select ".last-updated", notes
            assert_select ".last-updated", text: /Last updated 1 day ago/ if last_updated
            assert_select ".atmos-alert", 0
          end
        end
      end
    end
  end

  test "the daily heading counts the days actually shown" do
    WeatherService.stub :fetch_default_city, fake_weather do
      get root_url
    end
    assert_select ".daily-hd", text: "1-DAY FORECAST"
  end

  # ---------- saved locations with the same name ----------

  test "same-named cities in different places are saved and removed separately" do
    illinois = { name: "Springfield", country: "US", lat: 39.8, lon: -89.6 }
    massachusetts = { name: "Springfield", country: "US", lat: 42.1, lon: -72.5 }
    viewing_massachusetts = fake_weather.tap { |w| w.name = "Springfield"; w.country = "US"; w.latitude = 42.1; w.longitude = -72.5 }

    WeatherService.stub :fetch_by_coords, viewing_massachusetts do
      post weather_locations_url, params: illinois
      get root_url(massachusetts)
      assert_match(/☆ Save/, response.body)

      post weather_locations_url, params: massachusetts
      get root_url(massachusetts)
      assert_select "button.city-pill", 2
      assert_select "button.city-pill[aria-current=true]", 1
      assert_select "button.city-pill[aria-current=true][data-lat='42.1']", 1

      # Press the page's own "★ Saved" button.
      fields = css_select(".save-toggle-form input[type=hidden]").to_h { |i| [i["name"], i["value"]] }
      delete weather_locations_url, params: fields.except("_method", "authenticity_token")
      get root_url(massachusetts)
      assert_select "button.city-pill", 1
      assert_select "button.city-pill[data-lat='39.8']", 1
    end
  end

  # ---------- Averages page ----------

  test "the averages page skips the costly annual fetch when it can't draw the chart" do
    WeatherService.stub :fetch_default_city, fake_weather do
      ClimateAverageService.stub :fetch, nil do
        ClimateAverageService.stub :fetch_annual, ->(*, **) { flunk "annual data would never be shown" } do
          get weather_metric_url("averages")
        end
      end
    end
    assert_select ".detail-hero-sub", text: /isn't available/
  end

  test "the averages page doesn't promise a fallback city it has no averages for" do
    WeatherService.stub :fetch_by_coords, ->(*, **) { raise WeatherApiError.new("429", status: 429) } do
      WeatherService.stub :fetch_default_city, fake_weather do
        get weather_metric_url("averages", lat: 59.9, lon: 10.7, name: "Oslo")
      end
    end
    assert_response :success
    assert_select ".atmos-alert", text: "The weather service is busy right now. Please try again in a minute."
    assert_no_match(/Cape Town|Historical data/, response.body)
  end

  # ---------- lazy sections ----------

  test "index renders without waiting on climate averages or saved-location weather" do
    coords_fetches = 0
    WeatherService.stub :fetch_default_city, fake_weather do
      WeatherService.stub :fetch_by_coords, ->(*, **) { coords_fetches += 1; fake_weather } do
        ClimateAverageService.stub :fetch, ->(*, **) { flunk "index must not compute climate averages" } do
          cookies[:atmos_locations] = saved_cookie("Lima" => "PE", "Oslo" => "NO")
          get root_url
        end
      end
    end

    assert_response :success
    assert_equal 0, coords_fetches, "saved locations must load lazily, not during the index request"
    assert_select "turbo-frame#averages_card[loading=lazy][src*='/weather/sections/averages']" do
      assert_select "a.card", text: /10-yr/
    end
    assert_select "turbo-frame#my_locations[loading=lazy][src*='/weather/sections/locations']" do
      # Placeholder pills are real, clickable buttons; only the readings are pending.
      assert_select "button.city-pill[data-name=Lima][data-lat]", 1
      assert_select "button.city-pill[data-name=Oslo] .temp", text: "—"
    end
  end

  test "averages section compares today's high with the climate average" do
    travel_to Time.utc(2026, 7, 4, 12)
    ClimateAverageService.stub :fetch, ->(lat, lon, date, units:) {
      assert_equal [-33.9, 18.4, Date.new(2026, 7, 4), "metric"], [lat, lon, date, units]
      fake_climate_average
    } do
      get weather_averages_section_url(lat: -33.9, lon: 18.4, date: "2026-07-04", high: 24.5, units: "metric")
    end

    assert_response :success
    assert_select "turbo-frame#averages_card a.card[href='/weather/averages']" do
      assert_select ".mini-big", text: "+2.5°"
      assert_select ".card-sub", text: /warmer than the 10-year average of 22°/
    end
  end

  # Each lookup costs 10+ API calls, so only ones the dashboard could have
  # asked for go through: real coordinates, and today's date there.
  test "averages section falls back to the placeholder card on bad params" do
    travel_to Time.utc(2026, 7, 4, 12)
    good = { lat: -33.9, lon: 18.4, date: "2026-07-04", high: 24.5 }
    [{ lat: "x" }, { lat: 90.1 }, { lon: -180.1 }, { lat: "NaN" }, { high: "" }, { date: "not-a-date" },
     { date: "2020-06-15" }, { date: "2026-07-07" }, { date: "9999-12-31" }].each do |bad|
      ClimateAverageService.stub :fetch, ->(*, **) { flunk "should not fetch with #{bad}" } do
        get weather_averages_section_url(good.merge(bad))
      end

      assert_response :success
      assert_select "turbo-frame#averages_card a.card", text: /10-yr/
    end
  end

  test "locations section fills in readings, marks the current city, keeps failed cities" do
    lima = fake_weather.dup.tap { |w| w.name = "Lima"; w.country = "PE" }
    WeatherService.stub :fetch_by_coords, ->(lat, lon, name:, **) {
      raise WeatherApiError, "down" if name == "Oslo"

      lima
    } do
      cookies[:atmos_locations] = saved_cookie("Lima" => "PE", "Oslo" => "NO")
      get weather_locations_section_url(name: "Lima", country: "PE", lat: 1.0, lon: 2.0, units: "metric")
    end

    assert_response :success
    assert_select "turbo-frame#my_locations" do
      assert_select "button.city-pill[data-name=Lima][aria-current=true] .temp", text: "18°"
      assert_select "button.city-pill[data-name=Oslo][aria-current=false] .temp", text: "—"
    end
  end

  private

  def saved_cookie(cities)
    cities.each_with_index.map { |(name, country), i| { "name" => name, "country" => country, "lat" => i + 1.0, "lon" => i + 2.0 } }.to_json
  end

  def fake_climate_average
    ClimateAverageService::Result.new(avg_high: 22.0, avg_low: 12.0, years: 10)
  end

  def fake_annual_climate
    (1..12).map { |m| { month: m, avg_high: 20.0 + m, avg_low: 10.0 + m } }
  end

  # Every reading null except the timestamps the API always sends.
  def sparse_weather
    hours = (0...24).map { |h| format("2026-07-04T%02d:00", h) }
    nils = Array.new(24)
    days = (4..10).map { |d| format("2026-07-%02d", d) }
    WeatherService::Result.new(
      name: "Cape Town", country: "ZA", latitude: -33.9, longitude: 18.4, units: "metric",
      condition: WeatherCode.decode(nil),
      current: { "time" => "2026-07-04T12:15" }.merge(WeatherService::CURRENT_FIELDS.index_with { nil }),
      hourly: { "time" => hours }.merge(WeatherService::HOURLY_FIELDS.index_with { nils }),
      daily: { "time" => days }.merge(WeatherService::DAILY_FIELDS.index_with { Array.new(7) }),
      aqi: nil, pollutants: nil, pollen: nil,
      moon: MoonService.calculate(Date.new(2026, 7, 4))
    )
  end

  def fake_weather
    WeatherService::Result.new(
      name: "Cape Town", country: "ZA", latitude: -33.9, longitude: 18.4, units: "metric",
      condition: WeatherCode.decode(0),
      current: {
        "time" => "2026-07-04T12:00", "temperature_2m" => 18, "apparent_temperature" => 17,
        "relative_humidity_2m" => 60, "dew_point_2m" => 10, "wind_speed_10m" => 10,
        "wind_gusts_10m" => 15, "wind_direction_10m" => 180, "pressure_msl" => 1015,
        "visibility" => 20_000, "uv_index" => 4
      },
      hourly: {
        "time" => ["2026-07-04T12:00"], "weather_code" => [0],
        "temperature_2m" => [18], "precipitation_probability" => [0]
      },
      daily: {
        "time" => ["2026-07-04"], "weather_code" => [0],
        "temperature_2m_max" => [20], "temperature_2m_min" => [10],
        "sunrise" => ["2026-07-04T07:00"], "sunset" => ["2026-07-04T18:00"],
        "uv_index_max" => [5], "precipitation_sum" => [0], "precipitation_probability_max" => [0]
      },
      aqi: 30,
      pollen: { "alder_pollen" => nil, "birch_pollen" => nil, "grass_pollen" => nil,
                "mugwort_pollen" => nil, "olive_pollen" => nil, "ragweed_pollen" => nil },
      moon: MoonService.calculate(Date.new(2026, 7, 4))
    )
  end
end
