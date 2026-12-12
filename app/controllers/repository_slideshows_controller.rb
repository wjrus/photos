class RepositorySlideshowsController < ApplicationController
  owner_access_message "Only the owner can manage slideshows."
  before_action :require_owner!

  def create
    slideshow = current_user.slideshows.build(slideshow_params)
    save_slideshow(slideshow, "Slideshow created.")
  end

  def update
    slideshow = active_slideshow
    slideshow.assign_attributes(slideshow_params)
    save_slideshow(slideshow, "Slideshow updated.")
  end

  def rotate
    active_slideshow.rotate_key!
    redirect_to slideshows_tab, status: :see_other, notice: "Key rotated. Copy the new URL to your kiosk."
  end

  def revoke
    current_user.slideshows.find(params[:id]).revoke!
    redirect_to slideshows_tab, status: :see_other, notice: "Slideshow access revoked."
  end

  def destroy
    current_user.slideshows.find(params[:id]).destroy!
    redirect_to slideshows_tab, status: :see_other, notice: "Slideshow permanently deleted."
  end

  private

  def active_slideshow
    current_user.slideshows.where(revoked_at: nil).find(params[:id])
  end

  def slideshow_params
    attributes = params.expect(slideshow: %i[name source interval_seconds shuffle ken_burns exclude_people])
    if attributes.key?(:source)
      kind, id = attributes.delete(:source).to_s.split(":", 2)
      attributes[:photo_album_id] = (id if kind == "album" && id&.match?(/\A[1-9]\d{0,18}\z/))
      attributes[:location_id] = kind == "location" ? id : nil
    end
    attributes
  end

  def save_slideshow(slideshow, notice)
    if slideshow.save
      redirect_to slideshows_tab, status: :see_other, notice: notice
    else
      redirect_to slideshows_tab(edit_slideshow: slideshow.id), status: :see_other, alert: slideshow.errors.full_messages.to_sentence
    end
  end

  def slideshows_tab(**options)
    repository_status_path(section: "slideshows", **options)
  end
end
