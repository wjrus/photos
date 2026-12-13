module Api
  class SlideshowsController < ActionController::API
    include ActionController::DataStreaming
    include StoredBlobDelivery

    PAGE_SIZE = 100
    MAX_ID = 2**63 - 1

    before_action :authenticate_slideshow!

    def show
      return head :ok if request.head?

      after = params[:after]
      if after && !(after.is_a?(String) && after.match?(/\A\d{1,19}\z/) && after.to_i <= MAX_ID)
        return render json: { error: "Invalid slide cursor." }, status: :bad_request
      end

      photos = @slideshow.photos
      photos = photos.where("photos.id > ?", after.to_i) if after
      rows = photos.left_outer_joins(:metadata).reorder("photos.id ASC").limit(PAGE_SIZE + 1)
        .pluck("photos.id", "photo_metadata.width", "photo_metadata.height", Arel.sql("photo_metadata.raw ->> 'Orientation'"),
          "photos.captured_at", "photo_metadata.photo_place_id", "photo_metadata.latitude", "photo_metadata.longitude")
      slides = rows.take(PAGE_SIZE).map do |id, width, height, orientation, captured_at, place_id, latitude, longitude|
        width, height = PhotoMetadata.oriented_dimensions(width, height, orientation)
        slide = { id: id, width: width, height: height, image_url: slideshow_image_path(@slideshow, id) }
        if @slideshow.shuffle? && (height.to_i <= 0 || width.to_i <= 0 || height > width)
          slide.merge!(@slideshow.portrait_groups(captured_at: captured_at, place_id: place_id, latitude: latitude, longitude: longitude))
        end
        slide
      end
      render json: {
        name: @slideshow.name,
        interval_seconds: @slideshow.interval_seconds,
        shuffle: @slideshow.shuffle,
        ken_burns: @slideshow.ken_burns,
        exclude_people: @slideshow.exclude_people,
        slides: slides,
        next_cursor: (slides.last.fetch(:id) if rows.size > PAGE_SIZE)
      }
    end

    def image
      photos = @slideshow.photos.where(id: params[:photo_id])
      return head(photos.exists? ? :ok : :not_found) if request.head?

      photo = photos.preload(original_attachment: :blob).take
      return head :not_found unless photo&.original&.variable?

      image = photo.processed_original_variant_record(:kiosk)&.image || photo.original.variant(:kiosk).processed.image
      send_stored_blob image.blob, type: "image/jpeg", disposition: "inline", filename: "photo-#{photo.id}.jpg"
    rescue ActiveStorage::FileNotFoundError, ActionController::MissingFile
      head :not_found
    end

    private

    def authenticate_slideshow!
      response.set_header("Cache-Control", "private, no-store")
      response.set_header("Referrer-Policy", "no-referrer")
      response.set_header("X-Robots-Tag", "noindex, nofollow")

      scheme, key = request.authorization.to_s.split(" ", 2)
      if scheme&.casecmp?("Bearer") && key.present?
        @slideshow = Slideshow.find_by(id: params[:id])
        return if @slideshow&.authenticates?(key)
      end

      response.set_header("WWW-Authenticate", 'Bearer realm="slideshow"')
      head :unauthorized
    end
  end
end
