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
    get slideshow_manifest_path(@slideshow), headers: @headers
    first_page = response.parsed_body
    assert_equal ids[0...-1], first_page.fetch("slides").pluck("id")
    assert_equal ids[-2], first_page.fetch("next_cursor")
    get slideshow_manifest_path(@slideshow), params: { after: first_page.fetch("next_cursor") }, headers: @headers
    assert_equal [ ids.last ], response.parsed_body.fetch("slides").pluck("id")
    assert_nil response.parsed_body.fetch("next_cursor")

    [ "invalid", "-2", "99999999999999999999", [ "3" ] ].each do |cursor|
      get slideshow_manifest_path(@slideshow), params: { after: cursor }, headers: @headers
      assert_response :bad_request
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
