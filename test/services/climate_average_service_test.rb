require "test_helper"
require "minitest/mock"

class ClimateAverageServiceTest < ActiveSupport::TestCase
  test "averages correctly over stubbed years" do
    date = Date.new(2020, 6, 15)
    years = ((date.year - ClimateAverageService::YEARS_BACK)...date.year).to_a

    HttpJson.stub :get, ->(url, params = {}) { archive_json_for(Date.parse(params[:start_date]).year) } do
      result = ClimateAverageService.fetch(1.0, 2.0, date, units: "metric")

      expected_high = years.map { |y| 20 + (y % 10) }.sum / years.size.to_f
      expected_low = years.map { |y| 10 + (y % 10) }.sum / years.size.to_f

      assert_equal years.size, result.years
      assert_in_delta expected_high.round(1), result.avg_high, 0.05
      assert_in_delta expected_low.round(1), result.avg_low, 0.05
    end
  end

  test "retries a failing year once and skips it if the retry also fails" do
    date = Date.new(2020, 6, 15)
    years = ((date.year - ClimateAverageService::YEARS_BACK)...date.year).to_a
    failing_year = years.first
    call_counts = Hash.new(0)

    HttpJson.stub :get, ->(url, params = {}) {
      year = Date.parse(params[:start_date]).year
      call_counts[year] += 1
      raise WeatherApiError, "down" if year == failing_year

      archive_json_for(year)
    } do
      result = ClimateAverageService.fetch(3.0, 4.0, date, units: "metric")

      assert_equal years.size - 1, result.years
      assert_equal 2, call_counts[failing_year]
    end
  end

  test "returns nil when every year fails" do
    HttpJson.stub :get, ->(*) { raise WeatherApiError, "down" } do
      result = ClimateAverageService.fetch(5.0, 6.0, Date.new(2020, 6, 15), units: "metric")

      assert_nil result
    end
  end

  test "does not cache a nil result" do
    with_memory_cache do
      HttpJson.stub :get, ->(*) { raise WeatherApiError, "429" } do
        assert_nil ClimateAverageService.fetch(7.0, 8.0, Date.new(2020, 6, 15))
      end

      HttpJson.stub :get, ->(url, params = {}) { archive_json_for(Date.parse(params[:start_date]).year) } do
        result = ClimateAverageService.fetch(7.0, 8.0, Date.new(2020, 6, 15))

        assert_equal ClimateAverageService::YEARS_BACK, result&.years
      end
    end
  end

  test "caches a partial result only briefly, a complete one for a week" do
    date = Date.new(2020, 6, 15)
    failing_year = date.year - ClimateAverageService::YEARS_BACK
    with_memory_cache do
      HttpJson.stub :get, ->(url, params = {}) {
        year = Date.parse(params[:start_date]).year
        raise WeatherApiError, "429" if year == failing_year

        archive_json_for(year)
      } do
        assert_equal ClimateAverageService::YEARS_BACK - 1, ClimateAverageService.fetch(9.0, 10.0, date).years
      end

      travel 2.hours
      HttpJson.stub :get, ->(url, params = {}) { archive_json_for(Date.parse(params[:start_date]).year) } do
        assert_equal ClimateAverageService::YEARS_BACK, ClimateAverageService.fetch(9.0, 10.0, date).years
      end

      travel 6.days
      HttpJson.stub :get, ->(*) { flunk "complete result should still be cached" } do
        assert_equal ClimateAverageService::YEARS_BACK, ClimateAverageService.fetch(9.0, 10.0, date).years
      end
    end
  end

  test "does not cache a nil annual result, and caches a partial one only briefly" do
    with_memory_cache do
      HttpJson.stub :get, ->(*) { raise WeatherApiError, "429" } do
        assert_nil ClimateAverageService.fetch_annual(11.0, 12.0)
      end

      first_year = Date.current.year - ClimateAverageService::ANNUAL_YEARS_BACK
      calls = 0
      HttpJson.stub :get, ->(url, params = {}) {
        calls += 1
        year = Date.parse(params[:start_date]).year
        raise WeatherApiError, "429" if year == first_year

        annual_json_for(year)
      } do
        assert_equal 12, ClimateAverageService.fetch_annual(11.0, 12.0)&.size
      end
      assert_equal ClimateAverageService::ANNUAL_YEARS_BACK, calls

      travel 2.hours do
        calls = 0
        HttpJson.stub :get, ->(url, params = {}) { calls += 1; annual_json_for(Date.parse(params[:start_date]).year) } do
          ClimateAverageService.fetch_annual(11.0, 12.0)
        end
        assert_equal ClimateAverageService::ANNUAL_YEARS_BACK, calls, "partial annual result should have expired"
      end
    end
  end

  private

  def with_memory_cache(&block)
    Rails.stub(:cache, ActiveSupport::Cache::MemoryStore.new, &block)
  end

  def annual_json_for(year)
    days = (Date.new(year, 1, 1)..Date.new(year, 12, 31)).to_a
    { "daily" => { "time" => days.map(&:iso8601),
                   "temperature_2m_max" => days.map { 20.0 }, "temperature_2m_min" => days.map { 10.0 } } }
  end

  def archive_json_for(year)
    { "daily" => { "temperature_2m_max" => [20 + (year % 10)], "temperature_2m_min" => [10 + (year % 10)] } }
  end
end
