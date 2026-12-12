require "test_helper"

class KioskSlideshowsControllerTest < ActionDispatch::IntegrationTest
  test "the player permits framing by the home kiosk without trusting the request origin" do
    get kiosk_slideshow_path(1), headers: { "Origin" => "https://untrusted.example" }
    assert_response :success
    directives = response.headers.fetch("Content-Security-Policy").split("; ")
    assert_equal [ "frame-ancestors 'self' https://192.168.1.176" ], directives.grep(/\Aframe-ancestors /)
    assert_includes directives, "default-src 'none'"
    assert_includes directives, "connect-src 'self'"
    assert_equal "SAMEORIGIN", response.headers.fetch("X-Frame-Options")
    assert_equal "no-referrer", response.headers.fetch("Referrer-Policy")
    assert_includes response.headers.fetch("Cache-Control"), "no-store"
  end

  test "sign in keeps the default framing restriction" do
    get sign_in_path
    assert_response :success
    assert_equal "SAMEORIGIN", response.headers.fetch("X-Frame-Options")
    assert_not_includes response.headers["Content-Security-Policy"].to_s, "192.168.1.176"
  end
end
