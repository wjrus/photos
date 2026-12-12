class KioskSlideshowsController < ActionController::Base
  def show
    no_store
    response.set_header("Referrer-Policy", "no-referrer")
    response.set_header("X-Robots-Tag", "noindex, nofollow")
    # frame-ancestors takes precedence over Rails' SAMEORIGIN fallback in modern browsers.
    response.set_header("Content-Security-Policy",
      "default-src 'none'; script-src 'self'; style-src 'self'; img-src 'self' blob:; connect-src 'self'; " \
      "base-uri 'none'; form-action 'none'; frame-ancestors 'self' #{kiosk_origins}")
    render layout: false
  end

  private

  def kiosk_origins
    return "http://127.0.0.1:3000 http://127.0.0.1:3100" if Rails.env.development?

    "https://192.168.1.176"
  end
end
