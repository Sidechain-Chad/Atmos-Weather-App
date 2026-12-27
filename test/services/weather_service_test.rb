require "test_helper"
require "minitest/mock"

class WeatherServiceTest < ActiveSupport::TestCase
  test "successful fetch builds a Result" do
    HttpJson.stub :get, http_json_stub(forecast_json, air_json) do
      result = WeatherService.fetch_by_coords(1.0, 2.0, name: "Test City", country: "TC", units: "metric")

      assert_instance_of WeatherService::Result, result
      assert_equal "Test City", result.name
      assert_equal "TC", result.country
      assert_equal 18, result.current["temperature_2m"]
      assert_equal 30, result.aqi
    end
  end

  # ---------- last good forecast ----------

  test "live weather has no last-updated time" do
    HttpJson.stub :get, http_json_stub(week_forecast, air_json) do
      assert_nil fetch_test_city.last_updated
    end
  end

  test "just after an outage starts, the last reading is shown as it was" do
    after_outage_of 30.minutes do |result|
      assert_equal 99, result.current["temperature_2m"], "a half-hour-old reading beats a forecast"
      assert_equal "2026-07-04T12:00", result.current["time"]
      assert_equal Time.utc(2026, 7, 4, 10, 0), result.last_updated
    end
  end

  # The stub's hourly temperature is the hour's position in the week, so 12:00
  # on the first day is 12 and 03:00 two days later is 51.
  test "days into an outage, the last forecast is moved on to the current hour and day" do
    after_outage_of 39.hours do |result|
      assert_equal "2026-07-06T03:00", result.current["time"]
      assert_equal 51, result.current["temperature_2m"]
      assert_equal "Rain", result.condition.label, "the condition should be the forecast one for now"
      assert_equal "2026-07-06", result.daily["time"].first
      assert_equal 22, result.daily["temperature_2m_max"].first
      assert_equal 5, result.daily["time"].size
      assert_equal Time.utc(2026, 7, 4, 10, 0), result.last_updated
    end
  end

  test "a forecast more than three days old is not shown" do
    assert_raises(WeatherApiError) { after_outage_of(73.hours) { flunk "too old to show" } }
  end

  test "viewing a cached forecast doesn't extend how long it is kept" do
    travel_to Time.utc(2026, 7, 4, 10, 0)
    with_memory_cache do
      HttpJson.stub(:get, http_json_stub(week_forecast, air_json)) { fetch_test_city }
      travel 9.minutes
      HttpJson.stub(:get, http_json_stub(week_forecast, air_json)) { fetch_test_city }
      travel 3.days - 5.minutes
      HttpJson.stub(:get, ->(*) { raise WeatherApiError, "down" }) { assert_raises(WeatherApiError) { fetch_test_city } }
    end
  end

  test "propagates the error when the forecast fetch fails with no stale copy" do
    with_memory_cache do
      HttpJson.stub :get, ->(*) { raise WeatherApiError, "rate limited" } do
        assert_raises(WeatherApiError) do
          WeatherService.fetch_by_coords(3.0, 4.0, name: "Nowhere", country: "NW", units: "metric")
        end
      end
    end
  end

  test "returns a nil aqi when the air-quality fetch fails" do
    HttpJson.stub :get, ->(url, params = {}) {
      url == WeatherService::FORECAST_URL ? forecast_json : raise(WeatherApiError, "aqi down")
    } do
      result = WeatherService.fetch_by_coords(1.0, 2.0, name: "Test City", country: "TC", units: "metric")

      assert_nil result.aqi
    end
  end

  # The default city is the fallback for every error, so it must not depend on
  # any other API being up.
  test "the default city needs no geocoding request" do
    hosts = []
    HttpJson.stub :get, ->(url, params = {}) { hosts << URI(url).host; url == WeatherService::FORECAST_URL ? forecast_json : air_json } do
      result = WeatherService.fetch_default_city(units: "metric")

      assert_equal ["Cape Town", "ZA"], [result.name, result.country]
      assert_in_delta(-33.93, result.latitude, 0.01)
      assert_in_delta 18.42, result.longitude, 0.01
    end
    assert_equal %w[air-quality-api.open-meteo.com api.open-meteo.com], hosts.sort
  end

  private

  def fetch_test_city
    WeatherService.fetch_by_coords(1.0, 2.0, name: "Test City", country: "TC", units: "metric")
  end

  # Loads the forecast at 12:00 local time (10:00 UTC), then yields what the
  # service returns when Open-Meteo has been failing for `duration`.
  def after_outage_of(duration)
    travel_to Time.utc(2026, 7, 4, 10, 0)
    with_memory_cache do
      HttpJson.stub(:get, http_json_stub(week_forecast, air_json)) { fetch_test_city }
      travel duration
      HttpJson.stub(:get, ->(*) { raise WeatherApiError.new("429", status: 429) }) { yield fetch_test_city }
    end
  end

  # A full 7-day response for a UTC+2 city: clear now, rain from the third day.
  def week_forecast
    hours = (0...168).map { |h| (Time.utc(2026, 7, 4) + h.hours).strftime("%Y-%m-%dT%H:%M") }
    days = (4..10).map { |d| format("2026-07-%02d", d) }
    codes = Array.new(168) { |h| h < 48 ? 0 : 63 }
    {
      "utc_offset_seconds" => 7200,
      "current" => { "time" => "2026-07-04T12:00" }.merge(WeatherService::CURRENT_FIELDS.index_with { 1 })
                                                   .merge("weather_code" => 0, "temperature_2m" => 99),
      "hourly" => { "time" => hours }.merge(WeatherService::HOURLY_FIELDS.index_with { (0...168).to_a }).merge("weather_code" => codes),
      "daily" => { "time" => days }.merge(WeatherService::DAILY_FIELDS.index_with { (20..26).to_a })
    }
  end

  def with_memory_cache
    original = Rails.cache
    Rails.cache = ActiveSupport::Cache::MemoryStore.new
    yield
  ensure
    Rails.cache = original
  end

  def http_json_stub(forecast, air)
    ->(url, params = {}) { url == WeatherService::FORECAST_URL ? forecast : air }
  end

  def forecast_json
    {
      "current" => { "time" => "2026-07-04T12:00", "weather_code" => 0, "temperature_2m" => 18 },
      "hourly" => { "time" => ["2026-07-04T12:00"], "temperature_2m" => [18] },
      "daily" => { "time" => ["2026-07-04"], "temperature_2m_max" => [20], "temperature_2m_min" => [10] }
    }
  end

  def air_json
    {
      "current" => {
        "us_aqi" => 30, "pm2_5" => 5, "pm10" => 10, "ozone" => 20,
        "nitrogen_dioxide" => 1, "sulphur_dioxide" => 1, "carbon_monoxide" => 100,
        "alder_pollen" => nil, "birch_pollen" => nil, "grass_pollen" => nil,
        "mugwort_pollen" => nil, "olive_pollen" => nil, "ragweed_pollen" => nil
      }
    }
  end
end
