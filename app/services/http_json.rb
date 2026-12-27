require "net/http"
require "json"

# Tiny shared GET-and-parse-JSON client for the Open-Meteo / BigDataCloud APIs.
module HttpJson
  module_function

  # Everything Net::HTTP can raise for a network-level failure: DNS
  # (SocketError), timeouts (Net::Open/ReadTimeout < Timeout::Error),
  # refused/reset/unreachable (Errno::* < SystemCallError), dropped
  # connections (EOFError < IOError), TLS failures, and garbled responses
  # (including a corrupt gzip body, Zlib::Error).
  NETWORK_ERRORS = [
    SocketError, Timeout::Error, SystemCallError, IOError,
    OpenSSL::SSL::SSLError, Net::HTTPBadResponse, Net::ProtocolError, Zlib::Error
  ].freeze

  def get(url, params = {})
    uri = URI(url)
    uri.query = URI.encode_www_form(params)
    response = Net::HTTP.start(uri.host, uri.port, use_ssl: uri.scheme == "https",
                                open_timeout: 5, read_timeout: 5) { |http| http.get(uri) }
    unless response.is_a?(Net::HTTPSuccess)
      raise WeatherApiError.new("#{uri.host} responded with #{response.code}", status: response.code.to_i)
    end

    json = JSON.parse(response.body)
    raise WeatherApiError, "#{uri.host} sent #{json.class} instead of a JSON object" unless json.is_a?(Hash)

    json
  rescue *NETWORK_ERRORS, JSON::ParserError => e
    raise WeatherApiError, e.message
  end
end
