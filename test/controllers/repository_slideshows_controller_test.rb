require "test_helper"

class RepositorySlideshowsControllerTest < ActionDispatch::IntegrationTest
  setup do
    @owner = users(:one)
    @album = @owner.photo_albums.create!(title: "Sample album")
    @tab = repository_status_path(section: "slideshows")
  end

  test "owner creates, edits, rotates and revokes a kiosk link" do
    sign_in_as(@owner)
    assert_difference "Slideshow.count", 1 do
      post repository_slideshows_path, params: { slideshow: { name: "Hall screen", source: "album:#{@album.id}", exclude_people: "1" } }
    end
    assert_redirected_to @tab
    follow_redirect!
    assert_select "turbo-frame[src=?]", repository_status_path(section: "slideshows", synchronous: 1)
    get repository_status_path(section: "slideshows", synchronous: 1)
    slideshow = @owner.slideshows.sole
    assert_predicate slideshow, :exclude_people?
    assert_select "article", text: /Exclude people/
    assert_includes response.headers.fetch("Cache-Control"), "no-store"
    assert_select "meta[name='turbo-cache-control'][content='no-cache']"
    assert_select "input[readonly][value=?]", kiosk_slideshow_url(slideshow, anchor: slideshow.key)
    assert_select "input[readonly][value=?]", slideshow_manifest_url(slideshow)

    photo = @owner.photos.build
    File.open(Rails.root.join("public/icon.png"), "rb") do |file|
      photo.original.attach(io: file, filename: "sample.png", content_type: "image/png")
      photo.save!
    end
    photo.create_metadata!(latitude: 10, longitude: 20)
    location_id = PhotoLocationArea.id_for_coordinates(10, 20)
    get repository_status_path(section: "slideshows", edit_slideshow: slideshow.id, synchronous: 1)
    assert_select "option[selected][value=?]", "album:#{@album.id}"
    assert_select "input[name='slideshow[exclude_people]'][type=checkbox][checked]"
    assert_select "optgroup[label=Locations] option[value=?]", "location:#{location_id}"
    patch repository_slideshow_path(slideshow), params: { slideshow: {
      source: "location:#{location_id}", interval_seconds: 25, shuffle: "0", ken_burns: "0", exclude_people: "0"
    } }
    assert_redirected_to @tab
    assert_equal [ nil, location_id, 25, false, false ], slideshow.reload.values_at(:photo_album_id, :location_id, :interval_seconds, :shuffle, :ken_burns)
    refute_predicate slideshow, :exclude_people?
    previous_key = slideshow.key
    patch rotate_repository_slideshow_path(slideshow)
    assert_redirected_to @tab
    assert_not_equal previous_key, slideshow.reload.key
    delete repository_slideshow_path(slideshow)
    assert_redirected_to @tab
    assert_predicate slideshow.reload, :revoked?
    get repository_status_path(section: "slideshows", synchronous: 1)
    assert_select "article", text: /Revoked/
    assert_select "input[data-clipboard-target]", count: 0
    patch rotate_repository_slideshow_path(slideshow)
    assert_response :not_found
  end

  test "owner can permanently delete active and revoked slideshows while preserving their source" do
    sign_in_as(@owner)
    photo = File.open(Rails.root.join("public/icon.png"), "rb") do |file|
      @owner.photos.create!(original: { io: file, filename: "sample.png", content_type: "image/png" })
    end
    @album.photos << photo
    active = @owner.slideshows.create!(name: "Active screen", photo_album: @album)
    revoked = @owner.slideshows.create!(name: "Retired screen", photo_album: @album)
    delete revoke_repository_slideshow_path(revoked)
    assert_predicate revoked.reload, :revoked?

    [ active, revoked ].each do |slideshow|
      headers = { "Authorization" => "Bearer #{slideshow.key}" }
      assert_difference "Slideshow.count", -1 do
        delete permanently_delete_repository_slideshow_path(slideshow)
      end
      assert_redirected_to @tab
      get slideshow_manifest_path(slideshow), headers: headers
      assert_response :unauthorized
      get slideshow_image_path(slideshow, photo), headers: headers
      assert_response :unauthorized
    end
    assert_equal [ photo ], @album.reload.photos.to_a
  end

  test "anonymous and signed-in viewers cannot list or change slideshows" do
    slideshow = @owner.slideshows.create!(name: "Sample screen", photo_album: @album)
    original_key = slideshow.key
    [ nil, users(:two) ].each do |viewer|
      sign_in_as(viewer) if viewer
      get repository_status_path(section: "slideshows", synchronous: 1)
      assert_redirected_to root_path
      assert_no_difference "Slideshow.count" do
        post repository_slideshows_path, params: { slideshow: { name: "Another screen", source: "album:#{@album.id}" } }
      end
      assert_redirected_to root_path
      patch repository_slideshow_path(slideshow), params: { slideshow: { name: "Changed" } }
      assert_redirected_to root_path
      patch rotate_repository_slideshow_path(slideshow)
      assert_redirected_to root_path
      delete repository_slideshow_path(slideshow)
      assert_redirected_to root_path
      delete permanently_delete_repository_slideshow_path(slideshow)
      assert_redirected_to root_path
    end
    assert_equal "Sample screen", slideshow.reload.name
    assert_equal original_key, slideshow.key
    refute_predicate slideshow, :revoked?
  end

  test "management is scoped to the creating owner and their sources" do
    sign_in_as(@owner)
    other = users(:two)
    other.update!(role: "owner")
    foreign_album = other.photo_albums.create!(title: "Another album")
    foreign_show = other.slideshows.create!(name: "Another screen", photo_album: foreign_album)
    get repository_status_path(section: "slideshows", synchronous: 1)
    assert_select "option[value=?]", "album:#{foreign_album.id}", count: 0
    assert_select "a[href=?]", kiosk_slideshow_url(foreign_show, anchor: foreign_show.key), count: 0
    assert_no_difference "Slideshow.count" do
      post repository_slideshows_path, params: { slideshow: { name: "Hall screen", source: "album:#{foreign_album.id}" } }
    end
    get repository_status_path(section: "slideshows", edit_slideshow: foreign_show.id, synchronous: 1)
    assert_response :not_found
    patch repository_slideshow_path(foreign_show), params: { slideshow: { name: "Changed" } }
    assert_response :not_found
    patch rotate_repository_slideshow_path(foreign_show)
    assert_response :not_found
    delete repository_slideshow_path(foreign_show)
    assert_response :not_found
    assert_no_difference "Slideshow.count" do
      delete permanently_delete_repository_slideshow_path(foreign_show)
      assert_response :not_found
    end
  end

  private

  def sign_in_as(user)
    user.update!(password: "synthetic-password")
    post password_sign_in_path, params: { email: user.email, password: "synthetic-password" }
    assert_redirected_to root_path
  end
end
