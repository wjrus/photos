require "application_system_test_case"
require_relative "../support/photo_book_test_helper"

class KioskSlideshowTest < ApplicationSystemTestCase
  include PhotoBookTestHelper

  setup do
    owner = users(:one)
    @album = owner.photo_albums.create!(title: "Kiosk source", source: "manual")
    @slideshow = owner.slideshows.create!(name: "Kiosk test", photo_album: @album, shuffle: false, interval_seconds: 300)
  end

  test "full HD kiosk combines portraits across pages and landscapes with no cropping or motion" do
    %i[portrait landscape portrait portrait landscape portrait portrait].each { |shape| add_photo(shape) }
    browser = page.driver.browser
    browser.execute_cdp("Emulation.setDeviceMetricsOverride", width: 1920, height: 1080, deviceScaleFactor: 1, mobile: false)
    stub_const(Api::SlideshowsController, :PAGE_SIZE, 2) do
      visit kiosk_slideshow_path(@slideshow, anchor: @slideshow.key)
      assert_frame 1, 3, 4
      assert_equal [ 1920, 1080 ], page.evaluate_script("[innerWidth, innerHeight]")
      assert page.evaluate_script(<<~JS)
        Array.from(document.querySelectorAll(".kiosk-current img")).every(img => {
          const r = img.getBoundingClientRect(), style = getComputedStyle(img)
          return img.naturalHeight > img.naturalWidth && style.objectFit === "contain" &&
            style.animationName === "none" && r.left >= 0 && r.right <= innerWidth && r.height === innerHeight
        })
      JS
      assert_title "Kiosk test"
      click_button "Pause"
      assert_button "Play"
      assert_selector ".kiosk-current", style: { opacity: "1" }
      click_button "Fullscreen"
      click_button "Exit fullscreen"

      click_button "Next"
      assert_frame 2
      assert_selector ".kiosk-current", style: { opacity: "1" }
      assert_equal "kiosk-pan", page.evaluate_script("getComputedStyle(document.querySelector('.kiosk-current img')).animationName")
      browser.execute_cdp("Emulation.setEmulatedMedia", features: [ { name: "prefers-reduced-motion", value: "reduce" } ])
      assert_equal "none", page.evaluate_script("getComputedStyle(document.querySelector('.kiosk-current img')).animationName")
      click_button "Next"
      assert_frame 5
      click_button "Next"
      assert_frame 6, 7
      click_button "Next"
      assert_frame 1, 3, 4
      click_button "Previous"
      assert_frame 6, 7
    end
  ensure
    browser&.execute_cdp("Emulation.clearDeviceMetricsOverride")
    browser&.execute_cdp("Emulation.setEmulatedMedia", features: [])
  end

  test "four portraits lacking dimensions still play automatically as two complete pairs" do
    @slideshow.update!(interval_seconds: 3)
    4.times { add_photo(:portrait).metadata.destroy! }
    visit kiosk_slideshow_path(@slideshow, anchor: @slideshow.key)
    assert_frame 1, 2
    assert_frame 3, 4
    assert_frame 1, 2
  end

  test "a single portrait stays centered and paused screens drop restricted and revoked content" do
    portrait = add_photo(:portrait)
    add_photo(:landscape)
    visit kiosk_slideshow_path(@slideshow, anchor: @slideshow.key)
    assert_frame 1
    assert_no_selector ".kiosk-current.kiosk-landscape"
    click_button "Pause"
    portrait.restrict!
    page.execute_script("document.dispatchEvent(new Event('visibilitychange'))")
    assert_selector ".kiosk-current.kiosk-landscape"
    @slideshow.revoke!
    page.execute_script("document.dispatchEvent(new Event('visibilitychange'))")
    assert_text "This slideshow link is unavailable."
    assert_no_selector ".kiosk-stage img", visible: :all
  end

  test "empty albums and incomplete links explain how to recover" do
    visit kiosk_slideshow_path(@slideshow)
    assert_text "Open the complete kiosk URL, including its key."
    visit kiosk_slideshow_path(@slideshow, anchor: @slideshow.key)
    assert_text "No photos are available."
  end

  test "an unavailable rendition does not strand the player on the first photo" do
    missing = add_photo(:landscape).original.blob
    missing.service.delete(missing.key)
    add_photo(:landscape)
    visit kiosk_slideshow_path(@slideshow, anchor: @slideshow.key)
    assert_frame 2
  end

  test "enabling the people filter replaces an already displayed photo" do
    add_photo(:landscape)
    landscape = add_photo(:landscape)
    landscape.analysis_runs.create!(provider: "openrouter", model: "test-vision", status: "complete",
      summary: "A view of the coast.", raw: { normalized: { people_present: false } })
    visit kiosk_slideshow_path(@slideshow, anchor: @slideshow.key)
    assert_selector ".kiosk-current img[alt='Photo 1 of 2']"
    click_button "Pause"
    @slideshow.update!(exclude_people: true)
    page.execute_script("document.dispatchEvent(new Event('visibilitychange'))")
    assert_selector ".kiosk-current img[alt='Photo 1 of 1']"
    assert_button "Play"
  end

  private

  def add_photo(shape)
    width, height = shape == :portrait ? [ 300, 480 ] : [ 480, 270 ]
    photo = book_photo(width: width, height: height, patterned: true)
    @album.photos << photo
    photo
  end

  def assert_frame(*numbers)
    assert_selector ".kiosk-current img", count: numbers.length, wait: 8
    numbers.each { |number| assert_selector ".kiosk-current img[alt^='Photo #{number} of ']", wait: 8 }
  end
end
