require "application_system_test_case"
require_relative "../support/photo_book_test_helper"

class KioskSlideshowTest < ApplicationSystemTestCase
  include PhotoBookTestHelper

  setup do
    owner = users(:one)
    @album = owner.photo_albums.create!(title: "Kiosk source", source: "manual")
    @slideshow = owner.slideshows.create!(name: "Kiosk test", photo_album: @album, shuffle: false, interval_seconds: 300)
  end

  test "full HD kiosk fills the screen and animates each portrait inside its own tile" do
    %i[portrait landscape portrait portrait landscape portrait portrait].each { |shape| add_photo(shape) }
    browser = page.driver.browser
    browser.execute_cdp("Emulation.setDeviceMetricsOverride", width: 1920, height: 1080, deviceScaleFactor: 1, mobile: false)
    stub_const(Api::SlideshowsController, :PAGE_SIZE, 2) do
      visit kiosk_slideshow_path(@slideshow, anchor: @slideshow.key)
      assert_frame 1, 3, 4
      assert_equal [ 1920, 1080 ], page.evaluate_script("[innerWidth, innerHeight]")
      assert_title "Kiosk test"
      click_button "Pause"
      assert_button "Play"
      # Inspect the moving images partway through their animation while the tiles stay fixed.
      assert page.evaluate_script(<<~JS)
        Array.from(document.querySelectorAll(".kiosk-current img")).every((img, i) => {
          const animation = img.getAnimations()[0]
          if (!animation || getComputedStyle(img).animationPlayState !== "paused") return false
          animation.currentTime = animation.effect.getTiming().duration * 0.6
          const tile = img.parentElement, bounds = tile.getBoundingClientRect()
          return getComputedStyle(tile).overflow === "hidden" && getComputedStyle(img).objectFit === "cover" &&
            img.getBoundingClientRect().width > bounds.width &&
            bounds.left === i * 640 && bounds.width === 640 && bounds.height === 1080
        })
      JS
      assert_photo_coverage(3)
      click_button "Fullscreen"
      click_button "Exit fullscreen"

      click_button "Next"
      assert_frame 2
      assert_photo_coverage(1)
      assert_equal "kiosk-pan", page.evaluate_script("getComputedStyle(document.querySelector('.kiosk-current img')).animationName")
      browser.execute_cdp("Emulation.setEmulatedMedia", features: [ { name: "prefers-reduced-motion", value: "reduce" } ])
      assert_equal "none", page.evaluate_script("getComputedStyle(document.querySelector('.kiosk-current img')).animationName")
      click_button "Next"
      assert_frame 5
      click_button "Next"
      assert_frame 6, 7
      assert page.evaluate_script("Array.from(document.querySelectorAll('.kiosk-current img')).every(img => getComputedStyle(img).animationName === 'none')")
      assert_photo_coverage(2)
      click_button "Next"
      assert_frame 1, 3, 4
      click_button "Previous"
      assert_frame 6, 7
    end
  ensure
    browser&.execute_cdp("Emulation.clearDeviceMetricsOverride")
    browser&.execute_cdp("Emulation.setEmulatedMedia", features: [])
  end

  test "full HD grouping chooses pairs for broad portraits and trios for narrow portraits" do
    @slideshow.update!(ken_burns: false)
    6.times { add_photo(:broad_portrait) }
    6.times { add_photo(:narrow_portrait) }
    browser = page.driver.browser
    browser.execute_cdp("Emulation.setDeviceMetricsOverride", width: 1920, height: 1080, deviceScaleFactor: 1, mobile: false)
    visit kiosk_slideshow_path(@slideshow, anchor: @slideshow.key)
    assert_frame 1, 2
    assert page.evaluate_script("Array.from(document.querySelectorAll('.kiosk-current img')).every(img => getComputedStyle(img).animationName === 'none')")
    [ [ 3, 4 ], [ 5, 6 ], [ 7, 8, 9 ], [ 10, 11, 12 ] ].each do |numbers|
      click_button "Next"
      assert_frame(*numbers)
    end
  ensure
    browser&.execute_cdp("Emulation.clearDeviceMetricsOverride")
  end

  test "four portraits lacking dimensions still play automatically as two complete pairs" do
    @slideshow.update!(interval_seconds: 3)
    4.times { add_photo(:portrait).metadata.destroy! }
    visit kiosk_slideshow_path(@slideshow, anchor: @slideshow.key)
    assert_frame 1, 2
    assert_frame 3, 4
    assert_frame 1, 2
  end

  test "shuffle moves intact portrait pairs with stored or missing dimensions" do
    @slideshow.update!(shuffle: true)
    # The widths identify the actual decoded photos independently of their alt text.
    photos = (301..304).map do |width|
      photo = book_photo(width: width, height: 480)
      @album.photos << photo
      photo
    end
    with_fixed_shuffle do
      visit kiosk_slideshow_path(@slideshow, anchor: @slideshow.key)
      assert_shuffled_portrait_pairs

      photos.each { |photo| photo.metadata.destroy! }
      page.refresh
      assert_shuffled_portrait_pairs
    end
  end

  test "shuffled portraits pair by capture time and then place across manifest pages" do
    @slideshow.update!(shuffle: true)
    east = PhotoPlace.create!(name: "East gallery", identity_key: "test:east-gallery")
    west = PhotoPlace.create!(name: "West gallery", identity_key: "test:west-gallery")
    # The first four have competing time and place matches. The last four each
    # occupy a different half hour, leaving their places to determine the pairs.
    captures = [ [ 1, east ], [ 31, east ], [ 28, west ], [ 58, west ],
      [ 61, east ], [ 91, west ], [ 121, east ], [ 151, west ] ]
    captures.each_with_index do |(minute, place), i|
      photo = book_photo(width: 381 + i, height: 480)
      photo.update!(captured_at: Time.utc(2026, 1, 1, 12) + minute.minutes)
      photo.metadata.update!(photo_place: place)
      @album.photos << photo
    end
    # Photo 9 shares photo 5's time bin, but decoding reveals it is a landscape.
    landscape = book_photo(width: 389, height: 240)
    landscape.update!(captured_at: Time.utc(2026, 1, 1, 13, 6))
    landscape.metadata.destroy!
    @album.photos << landscape

    with_fixed_shuffle do
      stub_const(Api::SlideshowsController, :PAGE_SIZE, 2) do
        visit kiosk_slideshow_path(@slideshow, anchor: @slideshow.key)
        frames = 5.times.map do |i|
          assert_selector ".kiosk-current img"
          numbers = page.evaluate_script("Array.from(document.querySelectorAll('.kiosk-current img'), img => img.naturalWidth - 380)")
          if i < 4
            previous_alt = first(".kiosk-current img")[:alt]
            click_button "Next"
            assert_no_selector ".kiosk-current img[alt='#{previous_alt}']"
          end
          numbers.sort
        end
        assert_equal [ [ 1, 3 ], [ 2, 4 ], [ 5, 7 ], [ 6, 8 ], [ 9 ] ], frames.sort
      end
    end
  end

  test "tiles can pan in opposite directions and zoom both in and out" do
    add_photo(:landscape)
    2.times { add_photo(:portrait) }
    visit kiosk_slideshow_path(@slideshow, anchor: @slideshow.key)
    assert_frame 1
    click_button "Pause"
    # Exercise two distinct camera paths without relying on a lucky random draw.
    page.execute_script(<<~JS)
      const rolls = [0.125, 0.125, 0.625, 0.625]
      Math.random = () => rolls.shift() ?? 0.5
    JS
    click_button "Next"
    assert_frame 2, 3
    paths = page.evaluate_script(<<~JS)
      Array.from(document.querySelectorAll(".kiosk-current img"), img => {
        const pan = img.getAnimations()[0], duration = pan.effect.getTiming().duration
        pan.currentTime = duration * 0.01
        const start = new DOMMatrix(getComputedStyle(img).transform)
        pan.currentTime = duration * 0.99
        const end = new DOMMatrix(getComputedStyle(img).transform)
        const zoomed = end.a > start.a ? end : start
        return [end.a - start.a, zoomed.e, zoomed.f]
      })
    JS
    first, second = paths
    assert_operator first[0] * second[0], :<, 0, "The tiles should zoom in opposite directions"
    assert_operator first[1] * second[1], :<, 0, "Horizontal pan headings should differ"
    assert_operator first[2] * second[2], :<, 0, "Vertical pan headings should differ"
    page.execute_script(<<~JS)
      for (const img of document.querySelectorAll(".kiosk-current img")) {
        const pan = img.getAnimations()[0]
        pan.currentTime = pan.effect.getTiming().duration
      }
    JS
    assert_photo_coverage(2)
  end

  test "a single portrait stays centered and paused screens drop restricted and revoked content" do
    portrait = add_photo(:portrait)
    add_photo(:landscape)
    visit kiosk_slideshow_path(@slideshow, anchor: @slideshow.key)
    assert_selector ".kiosk-current img[alt='Photo 1 of 2']"
    click_button "Pause"
    assert_photo_coverage(1)
    portrait.restrict!
    page.execute_script("document.dispatchEvent(new Event('visibilitychange'))")
    assert_selector ".kiosk-current img[alt='Photo 1 of 1']"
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
    width, height = { portrait: [ 300, 480 ], landscape: [ 480, 320 ],
      broad_portrait: [ 384, 480 ], narrow_portrait: [ 270, 480 ] }.fetch(shape)
    photo = book_photo(width: width, height: height, patterned: true)
    @album.photos << photo
    photo
  end

  def assert_frame(*numbers)
    assert_selector ".kiosk-current img", count: numbers.length, wait: 8
    numbers.each { |number| assert_selector ".kiosk-current img[alt^='Photo #{number} of ']", wait: 8 }
  end

  def assert_shuffled_portrait_pairs
    assert_selector ".kiosk-current img", count: 2
    widths = "Array.from(document.querySelectorAll('.kiosk-current img'), img => img.naturalWidth)"
    assert_equal [ 303, 304 ], page.evaluate_script(widths)
    assert_frame 3, 4
    click_button "Next"
    assert_frame 1, 2
    assert_equal [ 301, 302 ], page.evaluate_script(widths)
  end

  def with_fixed_shuffle
    browser = page.driver.browser
    # A zero draw swaps a two-frame playlist, making the first frame predictable.
    script = browser.execute_cdp("Page.addScriptToEvaluateOnNewDocument", source: "Math.random = () => 0")
    yield
  ensure
    browser.execute_cdp("Page.removeScriptToEvaluateOnNewDocument", identifier: script.fetch("identifier")) if script
  end

  def assert_photo_coverage(columns)
    assert_selector ".kiosk-current", style: { opacity: "1" }
    screenshot = Vips::Image.new_from_buffer(page.driver.browser.screenshot_as(:png), "")
    # The synthetic photos have saturated colors throughout, so dark pixels
    # here reveal letterboxing or gaps between otherwise full-sized elements.
    edges = [ 0, screenshot.width - 1 ]
    (1...columns).each do |i|
      seam = screenshot.width * i / columns
      edges.concat([ seam - 1, seam ])
    end
    edges.product([ 0, screenshot.height / 2, screenshot.height - 1 ]).each do |x, y|
      assert_operator screenshot.getpoint(x, y).first(3).max, :>, 80, "Uncovered screen pixel at (#{x}, #{y})"
    end
  end
end
