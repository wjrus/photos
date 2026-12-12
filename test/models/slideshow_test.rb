require "test_helper"

class SlideshowTest < ActiveSupport::TestCase
  setup do
    @owner = users(:one)
    @album = @owner.photo_albums.create!(title: "Trip", source: "manual")
    @slideshow = @owner.slideshows.create!(name: "Kitchen", photo_album: @album)
  end

  test "keys are specific to one slideshow and rotate independently" do
    another = @owner.slideshows.create!(name: "Hallway", photo_album: @album)
    old_key = @slideshow.key
    assert @slideshow.reload.authenticates?(old_key)
    assert_not another.authenticates?(old_key)
    assert_not @slideshow.authenticates?(nil)
    assert_not @slideshow.authenticates?("")

    @slideshow.rotate_key!
    assert_not @slideshow.reload.authenticates?(old_key)
    assert @slideshow.authenticates?(@slideshow.key)
  end

  test "revocation is terminal and removing the owner role disables playback" do
    key = @slideshow.key
    @owner.update!(role: "viewer")
    assert_not @slideshow.reload.authenticates?(key)

    @owner.update!(role: "owner")
    @slideshow.revoke!
    @slideshow.rotate_key!
    assert @slideshow.reload.revoked?
    assert_not @slideshow.authenticates?(key)
    assert_not @slideshow.authenticates?(@slideshow.key)
  end

  test "requires an owner, exactly one valid source and a supported interval" do
    other_album = users(:two).photo_albums.create!(title: "Other", source: "manual")
    assert_not @owner.slideshows.new(name: "Lobby").valid?
    assert_not users(:two).slideshows.new(name: "Lobby", photo_album: other_album).valid?
    assert_not @owner.slideshows.new(name: "Lobby", photo_album: other_album).valid?
    assert_not @slideshow.update(location_id: "nearby-7_12")
    assert_not @slideshow.update(photo_album: nil, location_id: "nearby-0_0")
    assert_not @slideshow.reload.update(interval_seconds: 2)
    assert_not @slideshow.update(interval_seconds: 301)
    assert @slideshow.update(interval_seconds: 3)
    assert @slideshow.update(interval_seconds: 300)
  end

  test "album playback follows membership and visibility without publishing photos" do
    selected = photo
    video = photo
    restricted = photo
    archived = photo
    @album.photos << [ selected, video, restricted, archived ]
    video.update_columns(content_type: "video/mp4", original_filename: "clip.mp4")
    restricted.restrict!
    archived.archive!

    assert selected.private?
    assert_equal [ selected.id ], @slideshow.photos.pluck(:id)
    @album.photos.delete(selected)
    assert_empty @slideshow.photos
    @album.destroy!
    assert_not Slideshow.exists?(@slideshow.id)
  end

  test "location playback tracks the selectable gallery area and eligible photos" do
    selected = photo
    metadata = selected.create_metadata!(latitude: 1.25, longitude: 2.5)
    elsewhere = photo
    elsewhere.create_metadata!(latitude: -20, longitude: 30)
    other_owner_photo = photo(owner: users(:two))
    other_owner_photo.create_metadata!(latitude: 1.25, longitude: 2.5)

    location_id = PhotoLocationArea.id_for_coordinates(1.25, 2.5)
    assert_includes Slideshow.location_options(@owner).map(&:last), location_id
    slideshow = @owner.slideshows.create!(name: "Location", location_id: location_id)
    assert_equal [ selected.id ], slideshow.photos.pluck(:id)
    metadata.update!(latitude: -20, longitude: 30)
    assert_empty slideshow.photos
    assert_not_includes Slideshow.location_options(@owner).map(&:last), location_id
    slideshow.revoke!
    assert slideshow.reload.revoked?
  end

  test "location grants stay bound to the selected group after regrouping" do
    selected = photo
    selected.create_metadata!(latitude: 1, longitude: 2)
    place = assign_photo_place(selected, name: "Riverbank")
    precise_id = PhotoLocation.id_for_place(place)
    precise = @owner.slideshows.create!(name: "Riverbank", location_id: precise_id)
    assert_equal [ selected.id ], precise.photos.pluck(:id)

    old_key = "owner-area:v1:river"
    place.update!(map_region_key: old_key, map_region_name: "River")
    old_region = PhotoLocationArea.id_for_region(old_key)
    river = @owner.slideshows.create!(name: "River", location_id: old_region)
    assert_empty precise.photos
    assert_equal [ selected.id ], river.photos.pluck(:id)

    new_key = "owner-area:v1:valley"
    place.update!(map_region_key: new_key, map_region_name: "Valley", raw: { "previous_map_region_ids" => [ old_region ] })
    elsewhere = photo
    elsewhere.create_metadata!(latitude: 1.01, longitude: 2.01)
    assign_photo_place(elsewhere, name: "Meadow").update!(map_region_key: new_key, map_region_name: "Valley")

    # Browsing the old gallery still resolves to the new area.
    assert_equal [ selected.id, elsewhere.id ].sort, PhotoLocation.scope_for(Slideshow.geotagged_photos(@owner), old_region).pluck(:id).sort
    assert_empty river.photos
    assert_not @owner.slideshows.new(name: "Retired region", location_id: old_region).valid?
    assert_not @owner.slideshows.new(name: "Retired place", location_id: precise_id).valid?
  end

  test "excluding people requires a completed caption and a clear result from the latest completed run" do
    landscape = photo
    analysis(landscape, caption: "A humanmade dam near Manchester.", normalized: { people_present: false })
    legacy = photo
    analysis(legacy, caption: "A red barn photographed in portrait orientation.", normalized: { readable_text: [ "People's Market" ] })
    detected = photo
    analysis(detected, caption: "A road.")
    analysis(detected, caption: "A road.", normalized: { people_present: true })
    contradictory = photo
    analysis(contradictory, caption: "A woman by the road.", normalized: { people_present: false })
    legacy_people = photo
    analysis(legacy_people, caption: "Two visitors near a pond.")
    malformed = photo
    analysis(malformed, caption: "Autumn trees.", normalized: { people_present: "false" })
    unknown = photo
    analysis(unknown, caption: "Autumn trees.", normalized: { people_present: nil })
    recovered = photo
    analysis(recovered, caption: "Autumn trees.", normalized: { recovered_from_invalid_json: true })
    incomplete = photo
    analysis(incomplete, caption: "\n\t  ")
    failed = photo
    analysis(failed, caption: "An empty field.", status: "failed")
    unexamined = photo
    unexamined.update!(description: "A pine forest.")
    all_photos = [ landscape, legacy, detected, contradictory, legacy_people, malformed, unknown, recovered, incomplete, failed, unexamined ]
    @album.photos << all_photos

    assert_not @slideshow.exclude_people?
    assert_equal all_photos.map(&:id).sort, @slideshow.photos.ids.sort
    @slideshow.update!(exclude_people: true)
    assert_equal [ landscape.id, legacy.id ].sort, @slideshow.photos.ids.sort
  end

  test "location remains a valid source while people exclusions respond to saved tags and detections" do
    picture = photo
    picture.create_metadata!(latitude: 1.25, longitude: 2.5)
    location_id = PhotoLocationArea.id_for_coordinates(1.25, 2.5)
    slideshow = @owner.slideshows.create!(name: "Empty streets", location_id: location_id, exclude_people: true)
    assert_empty slideshow.photos

    run = analysis(picture, caption: "A street.")
    assert_equal [ picture.id ], slideshow.photos.ids
    tag = picture.photo_people_tags.create!(user: users(:two), tagged_by: @owner)
    assert_empty slideshow.photos
    tag.destroy!

    visual = picture.analysis_tags.create!(photo_analysis_run: run, provider: "openrouter", category: "visual", name: "two_people_nearby", raw: { source: "vision" })
    assert_empty slideshow.photos
    visual.update!(category: "text")
    assert_equal [ picture.id ], slideshow.photos.ids

    picture.analysis_objects.create!(photo_analysis_run: run, provider: "openrouter", name: "person", raw: { source: "vision" })
    assert_empty slideshow.photos
    slideshow.update!(exclude_people: false)
    assert_equal [ picture.id ], slideshow.photos.ids
  end

  private

  def analysis(picture, caption:, normalized: {}, status: "complete")
    picture.analysis_runs.create!(provider: "openrouter", status: status, model: "test-vision", summary: caption,
      raw: { normalized: normalized })
  end

  def photo(owner: @owner)
    @blob ||= File.open(Rails.root.join("public/icon.png")) do |file|
      ActiveStorage::Blob.create_and_upload!(io: file, filename: "image.png", content_type: "image/png")
    end
    owner.photos.create!(original: @blob)
  end
end
