class AddExcludePeopleToSlideshows < ActiveRecord::Migration[8.1]
  def change
    add_column :slideshows, :exclude_people, :boolean, default: false, null: false
  end
end
