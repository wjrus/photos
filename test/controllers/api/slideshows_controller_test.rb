require "test_helper"

class Api::SlideshowsControllerTest < ActionDispatch::IntegrationTest
  setup do
    @owner = users(:one)
    @album = @owner.photo_albums.create!(title: "Sample album")
    @slideshow = Slideshow.create!(owner: @owner, photo_album: @album, name: "Kitchen screen")
    @headers = { "Authorization" => "Bearer #{@slideshow.key}" }
  end

  test "manifest describes playback and only exposes authenticated slide paths" do
    photo = attached_photo
    @album.photos << photo
    get slideshow_manifest_path(@slideshow), headers: @headers
    assert_response :success
    assert_equal(
      { "name" => "Kitchen screen", "interval_seconds" => 10, "shuffle" => true, "ken_burns" => true, "exclude_people" => false,
        "slides" => [ { "id" => photo.id, "width" => nil, "height" => nil, "image_url" => slideshow_image_path(@slideshow, photo) } ],
        "next_cursor" => nil },
      response.parsed_body
    )
    assert_includes response.headers.fetch("Cache-Control"), "no-store"

    get slideshow_image_path(@slideshow, photo), headers: @headers
    assert_response :success
    assert_equal "image/jpeg", response.media_type
    assert_equal photo.original.variant(:kiosk).processed.download, response.body.b
    assert_includes response.headers.fetch("Cache-Control"), "no-store"
  end

  test "location slides use oriented dimensions for portrait grouping" do
    photo = attached_photo
    photo.create_metadata!(latitude: 1, longitude: 2, width: 4000, height: 3000, raw: { "Orientation" => "6" })
    location = Slideshow.create!(owner: @owner, name: "Nearby", location_id: PhotoLocationArea.id_for_coordinates(1, 2))
    headers = { "Authorization" => "Bearer #{location.key}" }
    get slideshow_manifest_path(location), headers: headers
    assert_response :success
    slide = response.parsed_body.fetch("slides").sole
    assert_equal [ photo.id, 3000, 4000 ], slide.values_at("id", "width", "height")
    assert slide.key?("place_group")
    get slide.fetch("image_url"), headers: headers
    assert_response :success
    photo.metadata.update!(latitude: 3)
    get slide.fetch("image_url"), headers: headers
    assert_response :not_found
  end

  test "a widescreen photo is served at the kiosk's full resolution" do
    png = Vips::Image.black(2400, 1350).pngsave_buffer
    photo = @owner.photos.create!(original: { io: StringIO.new(png), filename: "widescreen.png", content_type: "image/png" })
    @album.photos << photo
    get slideshow_image_path(@slideshow, photo), headers: @headers
    assert_response :success
    image = Vips::Image.new_from_buffer(response.body.b, "")
    assert_equal [ 1920, 1080 ], [ image.width, image.height ]
  end

  test "the people filter applies to manifest, image and paused-screen access checks" do
    landscape = attached_photo
    unchecked = attached_photo
    @album.photos << [ landscape, unchecked ]
    landscape.analysis_runs.create!(provider: "openrouter", model: "test-vision", status: "complete",
      summary: "A river flows over rocks.", raw: { normalized: { people_present: false } })
    @slideshow.update!(exclude_people: true)

    get slideshow_manifest_path(@slideshow), headers: @headers
    assert_response :success
    assert response.parsed_body.fetch("exclude_people")
    assert_equal [ landscape.id ], response.parsed_body.fetch("slides").pluck("id")
    get slideshow_image_path(@slideshow, unchecked), headers: @headers
    assert_response :not_found

    path = slideshow_image_path(@slideshow, landscape)
    get path, headers: @headers
    assert_response :success
    landscape.photo_people_tags.create!(user: users(:two), tagged_by: @owner)
    head path, headers: @headers
    assert_response :not_found
    get path, headers: @headers
    assert_response :not_found

    @slideshow.update!(exclude_people: false)
    get path, headers: @headers
    assert_response :success
  end

  test "manifest paginates without gaps and rejects malformed cursors" do
    photo = attached_photo
    @album.photos << photo
    Api::SlideshowsController::PAGE_SIZE.times do
      @album.photos << @owner.photos.create!(original: photo.original.blob)
    end
    ids = @album.photos.order(:id).ids
    captured_at = Time.utc(2024, 6, 1, 17, 0)
    ids.last(2).each_with_index do |id, index|
      portrait = Photo.find(id)
      portrait.update!(captured_at: captured_at + index * 10.minutes)
      portrait.create_metadata!(width: 300, height: 480, latitude: 4.01, longitude: 3.01)
    end
    get slideshow_manifest_path(@slideshow), headers: @headers
    first_page = response.parsed_body
    assert_equal ids[0...-1], first_page.fetch("slides").pluck("id")
    assert_equal ids[-2], first_page.fetch("next_cursor")
    get slideshow_manifest_path(@slideshow), params: { after: first_page.fetch("next_cursor") }, headers: @headers
    assert_equal [ ids.last ], response.parsed_body.fetch("slides").pluck("id")
    last_on_first = first_page.fetch("slides").last
    first_on_second = response.parsed_body.fetch("slides").sole
    %w[capture_group place_group].each do |field|
      assert_equal last_on_first.fetch(field), first_on_second.fetch(field)
    end
    assert_nil response.parsed_body.fetch("next_cursor")

    [ "invalid", "-2", "99999999999999999999", [ "3" ] ].each do |cursor|
      get slideshow_manifest_path(@slideshow), params: { after: cursor }, headers: @headers
      assert_response :bad_request
    end
  end

  test "group hints conceal capture and place data and stay scoped to one slideshow" do
    first, same_place, nearby, landscape = Array.new(4) { attached_photo }
    @album.photos << [ first, same_place, nearby, landscape ]
    first.update!(captured_at: Time.utc(2024, 1, 1, 12, 29, 59))
    same_place.update!(captured_at: Time.utc(2024, 1, 1, 12, 30))
    first.create_metadata!(width: 300, height: 480, latitude: 4.01, longitude: 3.01)
    same_place.create_metadata!(latitude: 4.04, longitude: 3.04)
    place = assign_photo_place(first, name: "Sample grove")
    assign_photo_place(same_place, place: place)
    nearby.create_metadata!(width: 300, height: 480, latitude: 4.01, longitude: 3.01)
    landscape.update!(captured_at: first.captured_at)
    landscape.create_metadata!(width: 480, height: 300, latitude: 4.01, longitude: 3.01)

    get slideshow_manifest_path(@slideshow), headers: @headers
    slides = response.parsed_body.fetch("slides").index_by { |slide| slide.fetch("id") }
    portrait = slides.fetch(first.id)
    unresolved_size = slides.fetch(same_place.id)
    assert_equal %w[capture_group height id image_url place_group width], portrait.keys.sort
    assert_equal portrait.fetch("place_group"), unresolved_size.fetch("place_group")
    refute_equal portrait.fetch("capture_group"), unresolved_size.fetch("capture_group")
    refute_equal portrait.fetch("place_group"), slides.fetch(nearby.id).fetch("place_group")
    refute slides.fetch(nearby.id).key?("capture_group")
    assert_equal %w[height id image_url width], slides.fetch(landscape.id).keys.sort
    %w[capture_group place_group].each { |field| assert_match(/\A[A-Za-z0-9_-]{22}\z/, portrait.fetch(field)) }
    refute_includes response.body, place.name

    other = @owner.slideshows.create!(photo_album: @album, name: "Second screen")
    get slideshow_manifest_path(other), headers: { "Authorization" => "Bearer #{other.key}" }
    other_portrait = response.parsed_body.fetch("slides").find { |slide| slide.fetch("id") == first.id }
    %w[capture_group place_group].each { |field| refute_equal portrait.fetch(field), other_portrait.fetch(field) }

    @slideshow.update!(shuffle: false)
    get slideshow_manifest_path(@slideshow), headers: @headers
    response.parsed_body.fetch("slides").each do |slide|
      assert_equal %w[height id image_url width], slide.keys.sort
    end
  end

  test "both endpoints require the current key for the requested slideshow" do
    photo = attached_photo
    @album.photos << photo
    other = Slideshow.create!(owner: @owner, photo_album: @album, name: "Second screen")
    paths = [ slideshow_manifest_path(@slideshow), slideshow_image_path(@slideshow, photo) ]
    @owner.update!(password: "synthetic-password")
    post password_sign_in_path, params: { email: @owner.email, password: "synthetic-password" }
    assert_redirected_to root_path
    paths.each do |path|
      get path
      assert_response :unauthorized
      get path, params: { key: @slideshow.key }
      assert_response :unauthorized
      get path, headers: { "Authorization" => "Bearer #{other.key}" }
      assert_response :unauthorized
    end
    @slideshow.rotate_key!
    paths.each do |path|
      get path, headers: @headers
      assert_response :unauthorized
    end
    rotated = { "Authorization" => "Bearer #{@slideshow.reload.key}" }
    head slideshow_manifest_path(@slideshow), headers: rotated
    assert_response :success
    @slideshow.revoke!
    paths.each do |path|
      get path, headers: rotated
      assert_response :unauthorized
      assert_includes response.headers.fetch("Cache-Control"), "no-store"
    end
  end

  test "media requests recheck the album and each photo's current eligibility" do
    photo = attached_photo
    @album.photos << photo
    path = slideshow_image_path(@slideshow, photo)
    head path, headers: @headers
    assert_response :success
    photo.update!(restricted: true)
    head path, headers: @headers
    assert_response :not_found
    get path, headers: @headers
    assert_response :not_found
    photo.update!(restricted: false, archived_at: Time.current)
    get path, headers: @headers
    assert_response :not_found
    photo.update!(archived_at: nil)
    @album.photos.delete(photo)
    get path, headers: @headers
    assert_response :not_found
    get slideshow_manifest_path(@slideshow), headers: @headers
    assert_empty response.parsed_body.fetch("slides")
  end

  private

  def attached_photo
    File.open(Rails.root.join("public/icon.png")) do |file|
      @owner.photos.create!(original: { io: file, filename: "sample.png", content_type: "image/png" })
    end
  end
end
