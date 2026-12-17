require "test_helper"

class WeatherGraphicsHelperTest < ActionView::TestCase
  test "moon's lit side mirrors in the southern hemisphere" do
    # Waxing crescent: lit on the right in the north (rect starts at cx=40),
    # on the left in the south (rect starts at cx - r = 10).
    north = moon_icon_svg(25, true, 80, southern: false)
    south = moon_icon_svg(25, true, 80, southern: true)

    assert_includes north, %(<rect x="40")
    assert_includes south, %(<rect x="10")
  end

  test "sun arc keeps the sun and arc inside the viewBox at solar noon" do
    svg = sunset_arc_svg("06:00", "18:00", 12) # sun at the very top of the arc
    _, _, _, view_h = svg[/viewBox="([^"]+)"/, 1].split.map(&:to_f)
    sun_y = svg[/<circle cx="[^"]+" cy="([^"]+)" r="5"/, 1].to_f
    horizon_y = svg[/<line x1="20" y1="([^"]+)"/, 1].to_f

    assert_operator sun_y - 5, :>=, 0, "sun dot is clipped at the top"
    assert_operator sun_y - 1, :>=, 0, "arc stroke is clipped at the top"
    assert_operator horizon_y + 1, :<=, view_h, "horizon is clipped at the bottom"
  end

  test "pressure gauges draw only the empty track without a reading" do
    assert_includes pressure_gauge_svg(1013), "rotate("
    assert_not_includes pressure_gauge_svg(nil), "rotate("
    assert_includes pressure_gauge_detail_svg(nil), ">—</text>"
  end
end
