require "test_helper"
require "minitest/mock"

class HttpJsonTest < ActiveSupport::TestCase
  # Every way the network can fail must surface as WeatherApiError, which the
  # controller and services already handle (stale cache, fallback city,
  # banner), rather than escaping as a 500.
  [
    Errno::ECONNREFUSED, Errno::ECONNRESET, Errno::EHOSTUNREACH, Errno::ENETUNREACH,
    OpenSSL::SSL::SSLError, EOFError, IOError, Net::OpenTimeout, Net::ReadTimeout,
    SocketError, Net::HTTPBadResponse, Zlib::DataError
  ].each do |error_class|
    test "wraps #{error_class} as WeatherApiError" do
      Net::HTTP.stub :start, ->(*, **) { raise error_class } do
        assert_raises(WeatherApiError) { HttpJson.get("https://api.example.test/v1", a: 1) }
      end
    end
  end

  test "an HTTP error response keeps its status code" do
    response = Net::HTTPTooManyRequests.new("1.1", "429", "Too Many Requests")
    Net::HTTP.stub :start, ->(*, **) { response } do
      error = assert_raises(WeatherApiError) { HttpJson.get("https://api.example.test/v1") }
      assert_equal 429, error.status
      assert_predicate error, :rate_limited?
    end
  end

  # Callers dig into the result, so anything but a JSON object is a failure too.
  { "invalid JSON" => "<html>not json</html>", "a null body" => "null", "a JSON array" => "[1]" }.each do |label, body|
    test "wraps #{label} as WeatherApiError" do
      response = Net::HTTPOK.new("1.1", "200", "OK")
      response.instance_variable_set(:@read, true)
      response.instance_variable_set(:@body, body)

      Net::HTTP.stub :start, ->(*, **) { response } do
        assert_raises(WeatherApiError) { HttpJson.get("https://api.example.test/v1") }
      end
    end
  end
end
