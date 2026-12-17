# Raised for any failure talking to the weather/geocoding APIs. `status` is
# the HTTP status when the API answered with an error (nil for network
# failures), so callers can tell "busy" from "unreachable". The message is
# technical detail for the logs, not for showing to users.
class WeatherApiError < StandardError
  attr_reader :status

  def initialize(message = nil, status: nil)
    super(message)
    @status = status
  end

  def rate_limited?
    status == 429
  end
end
