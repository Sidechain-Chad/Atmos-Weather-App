# Labels a raw lat/lon pair (e.g. from browser geolocation) with a city name.
# City search happens in the browser (see weather_controller.js).
class GeocodingService
  REVERSE_URL = "https://api.bigdatacloud.net/data/reverse-geocode-client"
  UNKNOWN_PLACE = "Current Location"

  def self.reverse(lat, lon)
    json = HttpJson.get(REVERSE_URL, latitude: lat, longitude: lon, localityLanguage: "en")
    name = json["city"].presence || json["locality"].presence || UNKNOWN_PLACE
    [name, json["countryCode"]]
  rescue WeatherApiError
    [UNKNOWN_PLACE, nil]
  end
end
