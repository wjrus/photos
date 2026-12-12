class CreateSlideshows < ActiveRecord::Migration[8.1]
  def change
    create_table :slideshows do |t|
      t.references :owner, null: false, foreign_key: { to_table: :users, on_delete: :cascade }
      t.references :photo_album, foreign_key: { on_delete: :cascade }
      t.string :location_id, limit: 80
      t.string :name, limit: 80, null: false
      t.integer :interval_seconds, default: 10, null: false
      t.boolean :shuffle, default: true, null: false
      t.boolean :ken_burns, default: true, null: false
      t.uuid :key_nonce, null: false
      t.datetime :revoked_at
      t.timestamps

      t.check_constraint "num_nonnulls(photo_album_id, location_id) = 1", name: "slideshows_one_source"
      t.check_constraint "interval_seconds BETWEEN 3 AND 300", name: "slideshows_interval_seconds"
    end
  end
end
