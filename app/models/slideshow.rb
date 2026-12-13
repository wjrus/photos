class Slideshow < ApplicationRecord
  INTERVAL_RANGE = 3..300

  belongs_to :owner, class_name: "User", inverse_of: :slideshows
  belongs_to :photo_album, optional: true

  attribute :key_nonce, default: -> { SecureRandom.uuid }
  normalizes :name, with: ->(name) { name.strip }
  normalizes :location_id, with: ->(id) { id.presence }

  validates :name, presence: true, length: { maximum: 80 }
  validates :interval_seconds, numericality: { only_integer: true, in: INTERVAL_RANGE }
  validate :owner_can_manage_slideshows, if: :will_save_change_to_owner_id?
  validate :valid_source, if: -> { new_record? || will_save_change_to_photo_album_id? || will_save_change_to_location_id? || will_save_change_to_owner_id? }

  def self.eligible_photos
    Photo.where(restricted: false, archived_at: nil).still_images
  end

  def self.geotagged_photos(owner)
    eligible_photos.where(owner: owner).joins(:metadata).merge(PhotoMetadata.geotagged)
  end

  def self.location_options(owner)
    PhotoLocationArea.groups(geotagged_photos(owner), sort: "geography").map do |location|
      [ [ location.title, location.geographic_context.presence ].compact.join(" · "), location.id ]
    end
  end

  def photos
    exclude_people? ? source_photos.without_detected_people : source_photos
  end

  def key
    return unless persisted?

    secret = Rails.application.key_generator.generate_key("kiosk-slideshow-key", 32)
    digest = OpenSSL::HMAC.digest("SHA256", secret, "#{id}:#{key_nonce}")
    Base64.urlsafe_encode64(digest, padding: false)
  end

  def authenticates?(candidate)
    persisted? && !revoked? && owner.owner? && candidate.is_a?(String) &&
      ActiveSupport::SecurityUtils.secure_compare(key, candidate)
  end

  def portrait_groups(captured_at:, place_id:, latitude:, longitude:)
    groups = {}
    if captured_at
      groups[:capture_group] = group_token("capture", captured_at.to_i.div(30.minutes.to_i))
    end
    place = if place_id
      PhotoLocation.id_for_place(place_id)
    elsif latitude && longitude
      PhotoLocation.id_for_coordinates(latitude, longitude)
    end
    groups[:place_group] = group_token("place", place) if place
    groups
  end

  def rotate_key!
    with_lock { update!(key_nonce: SecureRandom.uuid) unless revoked? }
  end

  def revoke!
    with_lock { update!(revoked_at: Time.current) unless revoked? }
  end

  def revoked?
    revoked_at.present?
  end

  private

  def group_token(kind, value)
    # The kiosk can compare groups, but only the server knows the nonce needed
    # to test a guessed time or place. Rotation invalidates the grouping tokens.
    digest = OpenSSL::HMAC.digest("SHA256", key_nonce, "#{id}:#{kind}:#{value}")
    Base64.urlsafe_encode64(digest.byteslice(0, 16), padding: false)
  end

  def source_photos
    if photo_album_id
      self.class.eligible_photos.where(id: PhotoAlbumMembership.where(photo_album_id: photo_album_id).select(:photo_id))
    elsif location_id.present?
      PhotoLocationArea.current_scope_for(self.class.geotagged_photos(owner), location_id)
    else
      Photo.none
    end
  end

  def owner_can_manage_slideshows
    errors.add(:owner, "must have the owner role") unless owner&.owner?
  end

  def valid_source
    if photo_album_id.present? == location_id.present?
      errors.add(:base, "Choose one album or location.")
    elsif photo_album_id
      errors.add(:photo_album, "must belong to the slideshow owner") unless photo_album && photo_album.owner_id == owner_id
    elsif !owner || !source_photos.exists?
      errors.add(:location_id, "must match an available location")
    end
  end
end
