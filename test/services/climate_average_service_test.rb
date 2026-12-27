require "test_helper"
require "minitest/mock"

class ClimateAverageServiceTest < ActiveSupport::TestCase
  YEARS = ClimateAverageService::YEARS_BACK

  test "averages correctly over stubbed years" do
    date = Date.new(2020, 6, 15)
    years = ((date.year - YEARS)...date.year).to_a

    HttpJson.stub :get, ->(url, params = {}) { archive_json(params) } do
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
    failing_year = date.year - YEARS
    call_counts = Hash.new(0)

    HttpJson.stub :get, ->(url, params = {}) {
      year = Date.parse(params[:start_date]).year
      call_counts[year] += 1
      raise WeatherApiError, "down" if year == failing_year

      archive_json(params)
    } do
      result = ClimateAverageService.fetch(3.0, 4.0, date, units: "metric")

      assert_equal YEARS - 1, result.years
      assert_equal 2, call_counts[failing_year]
    end
  end

  test "returns nil when every year fails" do
    HttpJson.stub :get, ->(*) { raise WeatherApiError, "down" } do
      assert_nil ClimateAverageService.fetch(5.0, 6.0, Date.new(2020, 6, 15), units: "metric")
    end
  end

  # Open-Meteo bills a request for up to 2 weeks of data as one API call, so
  # each per-year request fetches a 14-day block and that block serves the
  # next 13 days from cache.
  test "one round of requests (each at most 14 days) serves a whole 14-day block" do
    requests = []
    with_memory_cache do
      HttpJson.stub :get, ->(url, params = {}) { requests << params; archive_json(params) } do
        (Date.new(2020, 1, 1)..Date.new(2020, 1, 14)).each do |day|
          assert_equal YEARS, ClimateAverageService.fetch(1.0, 2.0, day).years, "no data for #{day}"
        end
        assert_equal YEARS, requests.size, "the block should be fetched once, one request per year"
        assert(requests.all? { |p| (Date.parse(p[:end_date]) - Date.parse(p[:start_date])).to_i == 13 })

        ClimateAverageService.fetch(1.0, 2.0, Date.new(2020, 1, 15))
        assert_equal YEARS * 2, requests.size, "the next day starts a new block"
      end
    end
  end

  test "the year-end block never requests into the following year" do
    requests = []
    HttpJson.stub :get, ->(url, params = {}) { requests << params; archive_json(params) } do
      assert_equal YEARS, ClimateAverageService.fetch(1.0, 2.0, Date.new(2020, 12, 31)).years
    end
    assert(requests.all? { |p| Date.parse(p[:start_date]).year == Date.parse(p[:end_date]).year })
  end

  test "Feb 29 averages over leap years only" do
    HttpJson.stub :get, ->(url, params = {}) { archive_json(params) } do
      result = ClimateAverageService.fetch(1.0, 2.0, Date.new(2020, 2, 29))
      assert_equal 2, result.years # 2012 and 2016 are the leap years in 2010–2019
    end
  end

  test "a block crossing Feb 29 still covers every day in a non-leap year" do
    # 2021 isn't a leap year; its block Feb 26–Mar 11 must reach Mar 11 in the
    # leap years too, where Feb 29 takes up one extra day of the range.
    HttpJson.stub :get, ->(url, params = {}) { archive_json(params) } do
      day = Date.new(2021, 3, 11)
      assert_equal ClimateAverageService.send(:block_start, day), Date.new(2021, 2, 26)
      assert_equal YEARS, ClimateAverageService.fetch(1.0, 2.0, day).years
    end
  end

  test "a total failure is remembered for a minute, then tried again" do
    calls = 0
    with_memory_cache do
      HttpJson.stub :get, ->(*) { calls += 1; raise WeatherApiError, "down" } do
        assert_nil ClimateAverageService.fetch(7.0, 8.0, Date.new(2020, 6, 15))
        after_first = calls
        assert_nil ClimateAverageService.fetch(7.0, 8.0, Date.new(2020, 6, 15))
        assert_equal after_first, calls, "a reload straight after a failure must not send more requests"
      end

      travel 2.minutes
      HttpJson.stub :get, ->(url, params = {}) { archive_json(params) } do
        assert_equal YEARS, ClimateAverageService.fetch(7.0, 8.0, Date.new(2020, 6, 15))&.years
      end
    end
  end

  # More requests during a 429 only prolong it.
  test "stops asking as soon as Open-Meteo rate-limits it" do
    calls = 0
    HttpJson.stub :get, ->(*) { calls += 1; raise WeatherApiError.new("429", status: 429) } do
      assert_nil ClimateAverageService.fetch(7.0, 8.0, Date.new(2020, 6, 15))
      assert_equal ClimateAverageService::BATCH_SIZE, calls, "only the batch already in flight should be sent"

      calls = 0
      assert_nil ClimateAverageService.fetch_annual(7.0, 8.0)
      assert_equal 1, calls
    end
  end

  test "keeps the years it got before being rate-limited" do
    date = Date.new(2020, 6, 15)
    HttpJson.stub :get, ->(url, params = {}) {
      raise WeatherApiError.new("429", status: 429) if Date.parse(params[:start_date]).year >= 2013

      archive_json(params)
    } do
      assert_equal 3, ClimateAverageService.fetch(7.0, 8.0, date).years # 2010, 2011, 2012
    end
  end

  # The averages URLs are public and take any coordinates, and each new pair
  # costs 10+ API calls, so uncached lookups share an hourly budget.
  test "uncached lookups stop at the hourly budget, cached ones still work" do
    travel_to Time.utc(2026, 7, 4, 12, 0)
    date = Date.new(2026, 7, 4)
    calls = 0
    with_memory_cache do
      HttpJson.stub :get, ->(url, params = {}) { calls += 1; archive_json(params) } do
        results = (1..100).map { |i| ClimateAverageService.fetch(i.to_f, 1.0, date) }

        assert_operator calls, :<=, ClimateAverageService::HOURLY_BUDGET
        assert_equal ClimateAverageService::HOURLY_BUDGET / YEARS, results.compact.size
        assert_equal YEARS, ClimateAverageService.fetch(1.0, 1.0, date).years, "cached averages cost nothing"
        assert_nil ClimateAverageService.fetch_annual(1.0, 1.0), "the annual chart draws on the same budget"

        travel 1.hour
        assert_equal YEARS, ClimateAverageService.fetch(100.0, 1.0, date)&.years, "the next hour has a new budget"
      end
    end
  end

  test "caches a partial block only briefly, a complete one for the block's span" do
    date = Date.new(2020, 6, 15)
    failing_year = date.year - YEARS
    with_memory_cache do
      HttpJson.stub :get, ->(url, params = {}) {
        raise WeatherApiError, "429" if Date.parse(params[:start_date]).year == failing_year

        archive_json(params)
      } do
        assert_equal YEARS - 1, ClimateAverageService.fetch(9.0, 10.0, date).years
      end

      travel 2.hours
      HttpJson.stub :get, ->(url, params = {}) { archive_json(params) } do
        assert_equal YEARS, ClimateAverageService.fetch(9.0, 10.0, date).years
      end

      travel 13.days
      HttpJson.stub :get, ->(*) { flunk "complete block should still be cached" } do
        assert_equal YEARS, ClimateAverageService.fetch(9.0, 10.0, date).years
      end
    end
  end

  test "caches a failed annual result for a minute and a partial one for an hour" do
    with_memory_cache do
      HttpJson.stub :get, ->(*) { raise WeatherApiError, "429" } do
        assert_nil ClimateAverageService.fetch_annual(11.0, 12.0)
      end

      travel 2.minutes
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

      travel 2.hours
      calls = 0
      HttpJson.stub :get, ->(url, params = {}) { calls += 1; annual_json_for(Date.parse(params[:start_date]).year) } do
        ClimateAverageService.fetch_annual(11.0, 12.0)
      end
      assert_equal ClimateAverageService::ANNUAL_YEARS_BACK, calls, "partial annual result should have expired"
    end
  end

  test "a complete annual result is cached for weeks, but refreshed in a new year" do
    travel_to Time.zone.local(2026, 3, 1)
    calls = 0
    fetch_stub = ->(url, params = {}) { calls += 1; annual_json_for(Date.parse(params[:start_date]).year) }
    with_memory_cache do
      HttpJson.stub(:get, fetch_stub) { ClimateAverageService.fetch_annual(13.0, 14.0) }
      assert_equal ClimateAverageService::ANNUAL_YEARS_BACK, calls

      travel 20.days
      HttpJson.stub(:get, fetch_stub) { assert_equal 12, ClimateAverageService.fetch_annual(13.0, 14.0).size }
      assert_equal ClimateAverageService::ANNUAL_YEARS_BACK, calls, "complete annual result should still be cached"

      travel_to Time.zone.local(2027, 1, 2)
      HttpJson.stub(:get, fetch_stub) { ClimateAverageService.fetch_annual(13.0, 14.0) }
      assert_equal ClimateAverageService::ANNUAL_YEARS_BACK * 2, calls, "a new year averages a new set of years"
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

  # Archive response for the requested date range: every day of year Y has a
  # high of 20 + Y % 10 and a low of 10 + Y % 10.
  def archive_json(params)
    days = (Date.parse(params[:start_date])..Date.parse(params[:end_date])).to_a
    { "daily" => { "time" => days.map(&:iso8601),
                   "temperature_2m_max" => days.map { |d| 20 + (d.year % 10) },
                   "temperature_2m_min" => days.map { |d| 10 + (d.year % 10) } } }
  end
end
