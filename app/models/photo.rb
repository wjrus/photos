class Photo < ApplicationRecord
  VISIBILITIES = %w[private public].freeze
  CHECKSUM_STATUSES = %w[pending complete failed].freeze
  STILL_IMAGE_EXTENSIONS = %w[
    .avif
    .gif
    .heic
    .heif
    .jpeg
    .jpg
    .png
    .tif
    .tiff
    .webp
  ].freeze
  STREAM_PAGE_SIZE = 60
  STREAM_SORT_EXPRESSIONS = [
    "CASE WHEN photos.captured_at IS NULL THEN 0 ELSE 1 END",
    "COALESCE(photos.captured_at, TIMESTAMP '0001-01-01')",
    "photos.created_at",
    "photos.id"
  ].freeze
  STREAM_TUPLE_SQL = "(#{STREAM_SORT_EXPRESSIONS.join(', ')})".freeze
  STREAM_TUPLE_GREATER_THAN_SQL = "#{STREAM_TUPLE_SQL} > (:has_capture, :captured_at, :created_at, :id)".freeze
  STREAM_TUPLE_LESS_THAN_SQL = "#{STREAM_TUPLE_SQL} < (:has_capture, :captured_at, :created_at, :id)".freeze

  belongs_to :owner, class_name: "User", inverse_of: :photos
  belongs_to :upload_batch, optional: true
  has_one :metadata, class_name: "PhotoMetadata", dependent: :destroy, inverse_of: :photo
  # Cards and map markers need dimensions/coordinates, not the potentially large EXIF payload.
  has_one :display_metadata, -> { select(:id, :photo_id, :width, :height, :latitude, :longitude, :photo_place_id).readonly }, class_name: "PhotoMetadata"
  has_one :print_metadata, -> { select(:id, :photo_id, :width, :height, Arel.sql("raw ->> 'Orientation' AS orientation")).readonly }, class_name: "PhotoMetadata"
  has_one :drive_archive_object, dependent: :destroy
  has_many :file_health_checks, dependent: :destroy
  has_many :analysis_runs, class_name: "PhotoAnalysisRun", dependent: :destroy
  has_many :analysis_tags, class_name: "PhotoAnalysisTag", dependent: :destroy
  has_many :analysis_objects, class_name: "PhotoAnalysisObject", dependent: :destroy
  has_many :embeddings, class_name: "PhotoEmbedding", dependent: :destroy
  has_many :photo_album_memberships, dependent: :destroy
  has_many :photo_albums, through: :photo_album_memberships
  has_many :photo_book_memberships, dependent: :destroy
  has_many :photo_books, through: :photo_book_memberships
  has_many :covered_photo_albums, class_name: "PhotoAlbum", foreign_key: :cover_photo_id, inverse_of: :cover_photo
  has_many :photo_location_covers, foreign_key: :cover_photo_id, dependent: :destroy, inverse_of: :cover_photo
  has_many :photo_people_tags, dependent: :destroy
  has_many :google_takeout_imports, dependent: :nullify, inverse_of: :photo
  has_many :tagged_users, through: :photo_people_tags, source: :user
  has_one_attached :original do |attachable|
    attachable.variant :stream, resize_to_fill: [ 700, 700 ], format: :jpg, saver: { strip: true, quality: 72 }
    attachable.variant :display, resize_to_limit: [ 1800, 1800 ], format: :jpg, saver: { strip: true, quality: 82 }
    attachable.variant :kiosk, resize_to_limit: [ 1920, 1080 ], format: :jpg, saver: { strip: true, quality: 82 }
  end
  has_one_attached :video_preview
  has_one_attached :video_display
  has_many_attached :sidecars

  validates :visibility, inclusion: { in: VISIBILITIES }
  validates :checksum_status, inclusion: { in: CHECKSUM_STATUSES }
  validates :original, presence: true
  validate :original_must_be_supported_media
  validate :sidecars_must_be_aae

  before_validation :copy_original_blob_attributes, if: -> { original.attached? }
  before_validation :set_title_from_original, if: -> { title.blank? && original_filename.present? }
  before_destroy :replace_album_cover_references
  after_save :normalize_original_blob_content_type, if: -> { original.attached? }
  after_create_commit :enqueue_checksum, unless: :checksum_complete?
  after_create_commit :enqueue_drive_archive, if: :checksum_complete?
  after_create_commit :enqueue_metadata_extraction
  after_create_commit :enqueue_derivatives, if: :derivative_media?

  scope :visible_to, ->(user) {
    if user&.owner?
      where(restricted: false, archived_at: nil)
    elsif user
      tagged_photo_ids = PhotoPeopleTag.where(user_id: user.id).select(:photo_id)
      shared_photo_ids = PhotoAlbumMembership
        .joins(photo_album: :photo_album_shares)
        .where(photo_album_shares: { user_id: user.id })
        .select(:photo_id)
      where(restricted: false, archived_at: nil).where(
        "photos.visibility = :public_visibility OR photos.id IN (#{tagged_photo_ids.to_sql}) OR photos.id IN (#{shared_photo_ids.to_sql})",
        public_visibility: "public"
      )
    else
      where(visibility: "public", restricted: false, archived_at: nil)
    end
  }
  scope :restricted, -> { where(restricted: true) }
  scope :still_images, -> {
    where("photos.content_type LIKE :image_type OR LOWER(photos.original_filename) ~ :extensions",
      image_type: "image/%", extensions: "(#{STILL_IMAGE_EXTENSIONS.map { |extension| Regexp.escape(extension) }.join('|')})$")
  }
  scope :archived, -> { where(restricted: false).where.not(archived_at: nil) }
  scope :not_archived, -> { where(archived_at: nil) }
  scope :publicly_visible, -> { where(visibility: "public", restricted: false, archived_at: nil) }
  scope :stream_order, -> {
    order(Arel.sql(stream_tuple_order(direction: "DESC")))
  }
  scope :reverse_stream_order, -> {
    reorder(Arel.sql(stream_tuple_order(direction: "ASC")))
  }
  scope :chronological_order, -> {
    reorder(Arel.sql("photos.captured_at ASC NULLS LAST, photos.created_at ASC, photos.id ASC"))
  }
  scope :reverse_chronological_order, -> {
    reorder(Arel.sql("photos.captured_at DESC NULLS FIRST, photos.created_at DESC, photos.id DESC"))
  }
  scope :with_original_variant_records, -> {
    includes(:display_metadata, :video_preview_attachment,
      original_attachment: { blob: { variant_records: { image_attachment: :blob } } })
  }
  scope :in_map_bounds, ->(bounds) {
    north = bounds[:north]
    south = bounds[:south]
    east = bounds[:east]
    west = bounds[:west]

    if north && south
      where(photo_metadata: { latitude: south..north })
    else
      all
    end.then do |scope|
      if east && west && east < west
        scope.where("photo_metadata.longitude >= :west OR photo_metadata.longitude <= :east", west: west, east: east)
      elsif east && west
        scope.where(photo_metadata: { longitude: west..east })
      else
        scope
      end
    end
  }

  def self.before_stream_cursor(cursor)
    captured_at, created_at, id = decode_stream_cursor(cursor)
    return all unless created_at && id

    where(
      STREAM_TUPLE_LESS_THAN_SQL,
      has_capture: captured_at.present? ? 1 : 0,
      captured_at: captured_at || Time.utc(1, 1, 1),
      created_at: created_at,
      id: id
    )
  end

  def self.after_stream_cursor(cursor)
    captured_at, created_at, id = decode_stream_cursor(cursor)
    return none unless created_at && id

    where(
      STREAM_TUPLE_GREATER_THAN_SQL,
      {
        has_capture: captured_at.present? ? 1 : 0,
        captured_at: captured_at || Time.utc(1, 1, 1),
        created_at: created_at,
        id: id
      }
    )
  end

  def self.after_chronological_cursor(cursor)
    captured_at, created_at, id = decode_stream_cursor(cursor)
    return all unless created_at && id

    if captured_at
      where(
        "photos.captured_at > :captured_at OR
          (photos.captured_at = :captured_at AND photos.created_at > :created_at) OR
          (photos.captured_at = :captured_at AND photos.created_at = :created_at AND photos.id > :id) OR
          photos.captured_at IS NULL",
        captured_at: captured_at,
        created_at: created_at,
        id: id
      )
    else
      where(
        "photos.captured_at IS NULL AND
          (photos.created_at > :created_at OR
            (photos.created_at = :created_at AND photos.id > :id))",
        created_at: created_at,
        id: id
      )
    end
  end

  def self.before_chronological_cursor(cursor)
    captured_at, created_at, id = decode_stream_cursor(cursor)
    return none unless created_at && id

    if captured_at
      where(
        "photos.captured_at < :captured_at OR
          (photos.captured_at = :captured_at AND photos.created_at < :created_at) OR
          (photos.captured_at = :captured_at AND photos.created_at = :created_at AND photos.id < :id)",
        captured_at: captured_at,
        created_at: created_at,
        id: id
      )
    else
      where(
        "photos.captured_at IS NOT NULL OR
          (photos.captured_at IS NULL AND
            (photos.created_at < :created_at OR
              (photos.created_at = :created_at AND photos.id < :id)))",
        created_at: created_at,
        id: id
      )
    end
  end

  def self.stream_before(photo)
    stream_tuple_greater_than(photo).reverse_stream_order.first
  end

  def self.stream_after(photo)
    stream_tuple_less_than(photo).reorder(Arel.sql(stream_tuple_order(direction: "DESC"))).first
  end

  def self.chronological_before(photo)
    before_chronological_cursor(photo.stream_cursor).reverse_chronological_order.first
  end

  def self.decode_stream_cursor(cursor)
    captured_at, created_at, id = cursor.to_s.split("_", 3)
    [
      captured_at == "none" ? nil : Time.zone.iso8601(captured_at),
      Time.zone.iso8601(created_at),
      Integer(id)
    ]
  rescue ArgumentError, TypeError
    [ nil, nil, nil ]
  end

  def self.stream_cursor_before(captured_at)
    [
      captured_at.utc.iso8601(6),
      Time.utc(1, 1, 1).iso8601(6),
      0
    ].join("_")
  end

  def self.stream_cursor_after(captured_at)
    [
      captured_at.utc.iso8601(6),
      Time.utc(1, 1, 1).iso8601(6),
      0
    ].join("_")
  end

  def stream_cursor
    "#{captured_at&.utc&.iso8601(6) || 'none'}_#{created_at.utc.iso8601(6)}_#{id}"
  end

  def public?
    visibility == "public"
  end

  def private?
    visibility == "private"
  end

  def publish!
    update!(visibility: "public", published_at: Time.current)
  end

  def unpublish!
    update!(visibility: "private", published_at: nil)
  end

  def archived?
    archived_at.present?
  end

  def archive!
    update!(archived_at: Time.current)
  end

  def restore!
    update!(archived_at: nil)
  end

  def replace_album_cover_references
    covered_photo_albums.find_each do |album|
      album.update!(cover_photo: album.replacement_cover(excluding_photo_ids: id))
    end
  end

  def restrict!
    update!(visibility: "private", published_at: nil, archived_at: nil, restricted: true)
  end

  def unrestrict!
    update!(visibility: "private", published_at: nil, archived_at: nil, restricted: false)
  end

  def checksum_complete?
    checksum_status == "complete"
  end

  def archive_status
    drive_archive_object&.status || "pending"
  end

  def latest_file_health_check
    file_health_checks.latest_first.first
  end

  def image?
    content_type.to_s.start_with?("image/") || still_image_filename?
  end

  def video?
    content_type.to_s.start_with?("video/") && !still_image_filename?
  end

  def derivative_media?
    image? || video?
  end

  def video_derivatives_ready?
    video? && video_preview.attached? && video_display.attached?
  end

  def sidecar_count
    sidecars.attachments.size
  end

  def processed_original_variant_record(variant_name)
    return unless image? && original.attached? && original.variable?

    variation_digest = original.variant(variant_name).variation.digest
    variant_records = original.blob.variant_records

    if variant_records.loaded?
      variant_records.find { |record| record.variation_digest == variation_digest }
    else
      variant_records.eager_load(image_attachment: :blob).find_by(variation_digest: variation_digest)
    end
  end

  private

  def self.stream_tuple_greater_than(photo)
    where(
      STREAM_TUPLE_GREATER_THAN_SQL,
      stream_tuple_values(photo)
    )
  end

  def self.stream_tuple_less_than(photo)
    where(
      STREAM_TUPLE_LESS_THAN_SQL,
      stream_tuple_values(photo)
    )
  end

  # Keep these expressions identical to the stream cursor indexes. Both the
  # comparison and ORDER BY must match for PostgreSQL to seek directly to a page.
  def self.stream_tuple_order(direction:)
    STREAM_SORT_EXPRESSIONS.map { |expression| "#{expression} #{direction}" }.join(", ")
  end

  def self.stream_tuple_values(photo)
    {
      has_capture: photo.captured_at.present? ? 1 : 0,
      captured_at: photo.captured_at || Time.utc(1, 1, 1),
      created_at: photo.created_at,
      id: photo.id
    }
  end

  def copy_original_blob_attributes
    self.original_filename = original.filename.to_s
    self.content_type = normalized_original_content_type
    self.byte_size = original.byte_size
  end

  def set_title_from_original
    self.title = File.basename(original_filename, ".*").tr("-_", " ").humanize
  end

  def original_must_be_supported_media
    return unless original.attached?
    return if original.content_type.to_s.start_with?("image/", "video/") || still_image_filename?

    errors.add(:original, "must be an image or video")
  end

  def still_image_filename?
    STILL_IMAGE_EXTENSIONS.include?(File.extname(original_filename.to_s).downcase)
  end

  def normalized_original_content_type
    return "image/heic" if original_filename.to_s.downcase.end_with?(".heic")
    return "image/heif" if original_filename.to_s.downcase.end_with?(".heif")

    original.content_type
  end

  def normalize_original_blob_content_type
    return unless original.blob.persisted?
    return if original.blob.content_type == content_type
    return unless content_type.to_s.start_with?("image/")

    original.blob.update!(content_type: content_type)
  end

  def sidecars_must_be_aae
    sidecars.each do |sidecar|
      next if File.extname(sidecar.filename.to_s).casecmp?(".aae")

      errors.add(:sidecars, "must be Apple .AAE sidecar files")
    end
  end

  def enqueue_checksum
    ChecksumOriginalJob.perform_later(self)
  end

  def enqueue_drive_archive
    MirrorOriginalToDriveJob.perform_later(self)
  end

  def enqueue_metadata_extraction
    ExtractPhotoMetadataJob.perform_later(self)
  end

  def enqueue_derivatives
    GenerateVideoPreviewJob.perform_later(self) if video?
    GeneratePhotoDerivativesJob.perform_later(self)
  end
end
