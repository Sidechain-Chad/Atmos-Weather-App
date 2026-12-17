require "test_helper"

class WeatherHelperTest < ActionView::TestCase
  test "feels-like copy names wind only when it's windy enough to explain it" do
    windy = { "apparent_temperature" => 12, "temperature_2m" => 15, "wind_speed_10m" => 30, "relative_humidity_2m" => 50 }
    calm = windy.merge("wind_speed_10m" => 3)

    assert_equal "Wind is making it feel 3° cooler.", feels_like_sentence(windy, "metric")
    assert_equal "Feels 3° cooler than the actual temperature.", feels_like_sentence(calm, "metric")
  end

  test "feels-like copy names humidity only when it's humid enough to explain it" do
    humid = { "apparent_temperature" => 30, "temperature_2m" => 27, "wind_speed_10m" => 5, "relative_humidity_2m" => 80 }
    dry = humid.merge("relative_humidity_2m" => 20)

    assert_equal "Humidity is making it feel 3° warmer.", feels_like_sentence(humid, "metric")
    assert_equal "Feels 3° warmer than the actual temperature.", feels_like_sentence(dry, "metric")
  end

  test "feels-like copy handles equal and missing readings" do
    assert_equal "Similar to the actual temperature.",
      feels_like_sentence({ "apparent_temperature" => 15.2, "temperature_2m" => 15.0 }, "metric")
    assert_nil feels_like_sentence({ "apparent_temperature" => nil, "temperature_2m" => 15 }, "metric")
  end

  test "precipitation amounts get two decimals in inches, one in mm" do
    assert_equal "0.04", precipitation_amount(0.04, "imperial")
    assert_equal "1.3", precipitation_amount(1.26, "metric")
    assert_equal "0.0", precipitation_amount(nil, "metric")
  end

  # ---------- precipitation alerts (characterization: pins existing behaviour) ----------

  test "alerts are nil when nothing notable is coming" do
    w = hourly_weather(codes: { 3 => 3, 5 => 61 }, pops: { 5 => 20 }) # overcast; light rain below 40%
    assert_nil hourly_alert_text(w)
    assert_nil hero_alert_text(w)
  end

  test "hourly alert picks the worst precipitation, hero alert the soonest" do
    # +2 light rain, +5 heavy rain, +8 thunder but only 30% (ignored)
    w = hourly_weather(codes: { 2 => 61, 5 => 65, 8 => 95 }, pops: { 2 => 50, 5 => 60, 8 => 30 })
    assert_equal "Heavy rain expected around 15:00.", hourly_alert_text(w)
    assert_equal "Rain expected around 12:00", hero_alert_text(w)
  end

  test "precipitation in the current hour reads as now / next hour" do
    w = hourly_weather(codes: { 0 => 63 }, pops: { 0 => nil })
    assert_equal "Rain right now.", hourly_alert_text(w)
    assert_equal "Rain expected for the next hour", hero_alert_text(w)
  end

  test "equally bad hours: the hourly alert keeps the earliest" do
    w = hourly_weather(codes: { 1 => 63, 3 => 63 }, pops: { 1 => 80, 3 => 80 })
    assert_equal "Rain expected around 11:00.", hourly_alert_text(w)
    assert_equal "Rain expected for the next hour", hero_alert_text(w)
  end

  test "alerts respect their windows and a missing probability series" do
    w = hourly_weather(codes: { 7 => 73, 11 => 95 }, pops: nil) # snow at +7, thunder at +11
    assert_equal "Thunderstorm expected around 21:00.", hourly_alert_text(w)
    assert_nil hero_alert_text(w), "+7 is outside the hero's 6-hour window"
    assert_equal "Snow expected around 17:00", hero_alert_text(w, window: 8)
  end

  private

  # 24 hourly slots from 10:00, "now" at 10:20, so slot 0 is the current hour.
  # codes/pops map an offset from now to a value; unspecified codes are 0 (clear).
  def hourly_weather(codes:, pops:)
    times = (0...24).map { |h| format("2026-07-04T%02d:00", 10 + h) }
    hourly = { "time" => times, "weather_code" => (0...24).map { |i| codes.fetch(i, 0) } }
    hourly["precipitation_probability"] = (0...24).map { |i| pops.fetch(i, 0) } if pops
    WeatherService::Result.new(current: { "time" => "2026-07-04T10:20" }, hourly: hourly)
  end
end
