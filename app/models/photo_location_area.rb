require "digest"

# Browsing areas summarize precise places without changing any photo assignment.
class PhotoLocationArea
  CELL_SIZE = 0.125 # About 8.6 miles north/south; a bounded fallback, not a radius.
  PLUS_CODE_PREFIX = '^[23456789CFGHJMPQRVWX]{4,8}\+[23456789CFGHJMPQRVWX]{2,3}([[:space:]]+|$)'.freeze
  RAW_COMPONENTS_JOIN = <<~SQL.squish.freeze
    LEFT JOIN LATERAL (
      SELECT
        MAX(component->>'long_name') FILTER (WHERE component->'types' ? 'locality') AS locality,
        MAX(component->>'long_name') FILTER (WHERE component->'types' ? 'postal_town') AS postal_town,
        MAX(component->>'long_name') FILTER (WHERE component->'types' ? 'country') AS country,
        MAX(component->>'short_name') FILTER (WHERE component->'types' ? 'country') AS country_code,
        MAX(component->>'long_name') FILTER (WHERE component->'types' ? 'administrative_area_level_1') AS region,
        MAX(component->>'long_name') FILTER (WHERE component->'types' ? 'administrative_area_level_2') AS county
      FROM jsonb_array_elements(CASE
        WHEN jsonb_typeof(location_area_places.raw->'address_components') = 'array'
        THEN location_area_places.raw->'address_components' ELSE '[]'::jsonb END) AS component
    ) location_area_components ON TRUE
  SQL
  LOCALITY_SQL = "COALESCE(NULLIF(location_area_components.locality, ''), NULLIF(location_area_components.postal_town, ''))".freeze
  COUNTRY_SQL = "CASE WHEN LOWER(location_area_components.country) = 'united kingdom' THEN 'gb' ELSE LOWER(location_area_components.country) END".freeze
  LONDON_SQL = "(#{COUNTRY_SQL}) = 'gb' AND LOWER(location_area_components.county) = 'greater london' AND NULLIF(location_area_components.region, '') IS NOT NULL".freeze
  CITY_KEY_SQL = <<~SQL.squish.freeze
    'google-components:v1:[' || array_to_string(ARRAY[
      to_jsonb('locality'::text)::text, to_jsonb((#{COUNTRY_SQL}))::text,
      to_jsonb(LOWER(location_area_components.region))::text,
      to_jsonb(LOWER(location_area_components.county))::text, to_jsonb(LOWER(#{LOCALITY_SQL}))::text
    ], ',') || ']'
  SQL
  DERIVED_REGION_KEY_SQL = <<~SQL.squish.freeze
    CASE
      WHEN NULLIF(location_area_places.map_region_key, '') IS NOT NULL
        AND NULLIF(location_area_places.map_region_name, '') IS NOT NULL
      THEN location_area_places.map_region_key
      WHEN location_area_places.raw->>'grouping_version' = 'grouping-v2'
      THEN NULL
      WHEN #{LONDON_SQL}
      THEN 'google-components:v1:[' || array_to_string(ARRAY[
        to_jsonb('metro'::text)::text, to_jsonb('gb'::text)::text,
        to_jsonb(LOWER(location_area_components.region))::text, to_jsonb('greater london'::text)::text
      ], ',') || ']'
      WHEN #{LOCALITY_SQL} IS NOT NULL AND NULLIF(location_area_components.country, '') IS NOT NULL
        AND NULLIF(location_area_components.region, '') IS NOT NULL AND NULLIF(location_area_components.county, '') IS NOT NULL
      THEN #{CITY_KEY_SQL}
    END
  SQL
  DERIVED_REGION_NAME_SQL = <<~SQL.squish.freeze
    CASE WHEN NULLIF(location_area_places.map_region_key, '') IS NOT NULL
      AND NULLIF(location_area_places.map_region_name, '') IS NOT NULL
      THEN location_area_places.map_region_name WHEN #{LONDON_SQL} THEN 'London' ELSE #{LOCALITY_SQL} END
  SQL
  UNCERTAIN_SQL = <<~SQL.squish.freeze
    (location_area_places.id IS NULL OR location_area_places.place_type = 'coordinate'
      OR location_area_places.identity_key LIKE 'coordinate:%')
  SQL
  COORDINATE_DEPENDENT_SQL = <<~SQL.squish.freeze
    NOT (NULLIF(location_area_places.map_region_key, '') IS NOT NULL AND NULLIF(location_area_places.map_region_name, '') IS NOT NULL)
    AND COALESCE(location_area_places.raw->>'grouping_version', '') != 'grouping-v2'
    AND #{LOCALITY_SQL} IS NOT NULL AND NULLIF(location_area_components.country, '') IS NOT NULL
    AND NULLIF(location_area_components.region, '') IS NOT NULL AND NULLIF(location_area_components.county, '') IS NULL
  SQL
  PLACE_DETAILS_SQL = <<~SQL.squish.freeze
    SELECT location_area_places.id, location_area_places.name, location_area_places.place_type, location_area_places.identity_key,
      location_area_places.raw->'previous_map_region_ids' AS previous_region_ids,
      #{DERIVED_REGION_KEY_SQL} AS region_key,
      #{DERIVED_REGION_NAME_SQL} AS region_name, (#{COORDINATE_DEPENDENT_SQL}) AS coordinate_dependent,
      location_area_components.*
    FROM photo_places location_area_places #{RAW_COMPONENTS_JOIN}
  SQL
  # These derived-table boundaries keep JSON extraction and stable identity
  # hashing on the place table, instead of repeating them for every photo.
  PLACE_IDENTITY_SELECT_SQL = <<~SQL.squish.freeze
    SELECT place_details.*,
      CASE WHEN region_key LIKE 'google-locality:v1:%' THEN 'city-' ELSE 'region-' END
        || encode(sha256(convert_to(region_key, 'UTF8')), 'hex') AS region_id
  SQL
  PLACES_SQL = "#{PLACE_IDENTITY_SELECT_SQL} FROM (#{PLACE_DETAILS_SQL} OFFSET 0) place_details OFFSET 0".freeze
  COMPONENT_COLUMNS_JOIN = <<~SQL.squish.freeze
    LEFT JOIN LATERAL (SELECT location_area_places.locality, location_area_places.postal_town,
      location_area_places.country, location_area_places.country_code, location_area_places.region, location_area_places.county
    ) location_area_components ON TRUE
  SQL
  COMPONENTS_JOIN = <<~SQL.squish.freeze
    LEFT JOIN LATERAL (#{PLACE_IDENTITY_SELECT_SQL}
      FROM (#{PLACE_DETAILS_SQL} WHERE location_area_places.id = photo_metadata.photo_place_id OFFSET 0) place_details
      OFFSET 0) location_area_places ON TRUE
    #{COMPONENT_COLUMNS_JOIN}
  SQL
  REGION_KEY_SQL = <<~SQL.squish.freeze
    CASE WHEN location_area_places.coordinate_dependent
      THEN 'saved-components:v1:' || jsonb_build_array(
        LOWER(location_area_components.country), LOWER(location_area_components.region),
        FLOOR(photo_metadata.latitude)::text || '_' || FLOOR(photo_metadata.longitude)::text,
        LOWER(#{LOCALITY_SQL}))::text
      ELSE location_area_places.region_key END
  SQL
  REGION_NAME_SQL = "location_area_places.region_name".freeze
  ID_SQL = <<~SQL.squish.freeze
    CASE WHEN location_area_places.coordinate_dependent
      THEN 'region-' || encode(sha256(convert_to((#{REGION_KEY_SQL}), 'UTF8')), 'hex')
      WHEN location_area_places.region_id IS NOT NULL THEN location_area_places.region_id
      WHEN #{UNCERTAIN_SQL}
      THEN 'nearby-' || FLOOR(photo_metadata.latitude / #{CELL_SIZE})::bigint::text
        || '_' || FLOOR(photo_metadata.longitude / #{CELL_SIZE})::bigint::text
      ELSE 'place-id-' || location_area_places.id::text END
  SQL
  HINT_SQL = <<~SQL.squish.freeze
    COALESCE(#{LOCALITY_SQL}, CASE WHEN location_area_places.name ~* '#{PLUS_CODE_PREFIX}'
      THEN NULLIF(BTRIM(regexp_replace(location_area_places.name, '#{PLUS_CODE_PREFIX}', '', 'i')), '') END)
  SQL
  TITLE_SQL = <<~SQL.squish.freeze
    CASE WHEN MAX((#{REGION_KEY_SQL})) IS NOT NULL
      THEN MAX((#{REGION_NAME_SQL}))
      WHEN BOOL_OR(#{UNCERTAIN_SQL})
      THEN CASE WHEN COUNT(DISTINCT (#{HINT_SQL})) = 1 THEN MAX((#{HINT_SQL})) END
      ELSE MAX(location_area_places.name) END
  SQL
  COUNTRY_NAME_SQL = <<~SQL.squish.freeze
    CASE WHEN COUNT(DISTINCT LOWER(NULLIF(location_area_components.country, ''))) = 1
      THEN MAX(NULLIF(location_area_components.country, '')) END
  SQL
  STATE_NAME_SQL = <<~SQL.squish.freeze
    CASE WHEN (MAX(location_area_components.country_code) = 'US' OR LOWER((#{COUNTRY_NAME_SQL})) IN ('united states', 'united states of america'))
      AND COUNT(DISTINCT LOWER(NULLIF(location_area_components.region, ''))) = 1
      THEN MAX(NULLIF(location_area_components.region, '')) END
  SQL
  GROUP_TOTALS_SQL = <<~SQL.squish.freeze
    SUM(photo_metadata.photo_count) AS photo_count,
    SUM(photo_metadata.image_count) AS image_count,
    SUM(photo_metadata.video_count) AS video_count,
    SUM(photo_metadata.latitude_sum) / NULLIF(SUM(photo_metadata.latitude_count), 0) AS latitude,
    SUM(photo_metadata.longitude_sum) / NULLIF(SUM(photo_metadata.longitude_count), 0) AS longitude,
    MAX(photo_metadata.newest_at) AS newest_at, MIN(photo_metadata.oldest_at) AS oldest_at,
    (ARRAY_AGG(photo_metadata.representative_photo_id ORDER BY photo_metadata.newest_at DESC, photo_metadata.representative_photo_id DESC))[1] AS representative_photo_id
  SQL

  def self.grouped_id?(id)
    id.to_s.match?(/\A(?:region|city)-[a-f0-9]{64}\z/) || nearby_buckets(id).present?
  end

  def self.id_for_region(key)
    "#{key.start_with?('google-locality:v1:') ? 'city' : 'region'}-#{Digest::SHA256.hexdigest(key)}"
  end

  def self.id_for_coordinates(latitude, longitude)
    "nearby-#{(latitude.to_f / CELL_SIZE).floor}_#{(longitude.to_f / CELL_SIZE).floor}"
  end

  def self.group_count(scope)
    cells = place_cells(scope).reselect("photo_metadata.photo_place_id,
      MIN(photo_metadata.latitude) AS latitude, MIN(photo_metadata.longitude) AS longitude")
    joined(Photo.from(cells, :photo_metadata)).distinct.count(Arel.sql(ID_SQL))
  end

  def self.groups(scope, limit: nil, offset: 0, sort: "count")
    # Summarize each place/cell before deriving town headings and geographic
    # context. Nearby cells also preserve coordinate-dependent legacy town IDs.
    place_totals = place_cells(scope)
      .reselect("photo_metadata.photo_place_id, #{PhotoLocation::SELECT_SQL},
        SUM(photo_metadata.latitude) AS latitude_sum, COUNT(photo_metadata.latitude) AS latitude_count,
        SUM(photo_metadata.longitude) AS longitude_sum, COUNT(photo_metadata.longitude) AS longitude_count")
    rows = joined(Photo.from(place_totals, :photo_metadata))
      .select("#{ID_SQL} AS location_id, #{TITLE_SQL} AS area_name, #{COUNTRY_NAME_SQL} AS country_name, #{STATE_NAME_SQL} AS state_name, MIN(location_area_places.place_type) AS place_type, jsonb_agg(DISTINCT location_area_places.previous_region_ids) AS previous_region_ids, #{GROUP_TOTALS_SQL}")
      .group(Arel.sql(ID_SQL))
    ordering = case sort
    when "geography", "name"
      "LOWER((#{COUNTRY_NAME_SQL})) ASC NULLS LAST, LOWER((#{STATE_NAME_SQL})) ASC NULLS LAST, LOWER(#{TITLE_SQL}) ASC NULLS LAST, location_id ASC"
    else
      "photo_count DESC, newest_at DESC, location_id ASC"
    end
    rows.order(Arel.sql(ordering)).limit(limit).offset(offset).map do |row|
      nearby = row.location_id.start_with?("nearby-")
      PhotoLocationGroup.new(
        id: row.location_id, title: row.area_name.presence || "Nearby #{PhotoLocation.title_for(row.latitude, row.longitude)}",
        country_name: row.country_name, state_name: row.state_name,
        photo_count: row.photo_count.to_i, image_count: row.image_count.to_i, video_count: row.video_count.to_i,
        latitude: row.latitude, longitude: row.longitude,
        place_type: nearby ? "nearby_area" : row.location_id.start_with?("region-", "city-") ? "town_or_area" : row.place_type,
        newest_at: row.newest_at, oldest_at: row.oldest_at, representative_photo_id: row.representative_photo_id,
        location_ids: [ row.location_id, *Array(row.previous_region_ids).flatten.compact ].uniq
      )
    end
  end

  def self.scope_for(scope, id)
    return scope.none unless grouped_id?(id)

    if id.start_with?("region-", "city-")
      keys = PhotoPlace.where("jsonb_exists(raw->'previous_map_region_ids', ?)", id)
        .where(id: scope.except(:order, :includes, :preload, :eager_load).reselect("photo_metadata.photo_place_id")).distinct.limit(2).pluck(:map_region_key).compact
      if keys.many?
        # A current valid gallery wins over ambiguous historical aliases.
        return region_scope(scope, id)
      elsif keys.one?
        replacement = id_for_region(keys.first)
        if replacement != id
          current = region_scope(scope, id)
          return current if current.exists?
          id = replacement
        end
      end
    end

    current_scope_for(scope, id)
  end

  # Persistent access grants must match the selected directory group even when
  # old gallery URLs have been aliased to a larger region after regrouping.
  def self.current_scope_for(scope, id)
    if (place_id = PhotoLocation.place_record_id(id))
      scope = scope.where(photo_metadata: { photo_place_id: place_id })
    elsif !grouped_id?(id)
      return scope.none
    elsif id.start_with?("region-", "city-")
      return region_scope(scope, id)
    else
      buckets = nearby_buckets(id)
      south, west = buckets.map { |bucket| bucket * CELL_SIZE.to_d }
      scope = scope.where("photo_metadata.latitude >= ? AND photo_metadata.latitude < ? AND photo_metadata.longitude >= ? AND photo_metadata.longitude < ?",
        south, south + CELL_SIZE.to_d, west, west + CELL_SIZE.to_d)
    end
    joined(scope).where("(#{ID_SQL}) = ?", id)
  end

  def self.identities(scope)
    joined(scope.except(:order, :includes, :preload, :eager_load)).pluck("photos.id", Arel.sql(ID_SQL)).to_h
  end

  def self.ids(scope)
    joined(scope.except(:order, :includes, :preload, :eager_load)).distinct.pluck(Arel.sql(ID_SQL))
  end

  def self.joined(scope)
    scope.joins(COMPONENTS_JOIN)
  end
  private_class_method :joined

  def self.place_cells(scope)
    scope.except(:order, :includes, :preload, :eager_load)
      .group("photo_metadata.photo_place_id", Arel.sql("FLOOR(photo_metadata.latitude / #{CELL_SIZE})"), Arel.sql("FLOOR(photo_metadata.longitude / #{CELL_SIZE})"))
  end
  private_class_method :place_cells

  def self.region_scope(scope, id)
    candidates = PhotoPlace.from("(#{PLACES_SQL}) location_area_places")
      .where("location_area_places.region_id = ? OR location_area_places.coordinate_dependent", id)
      .pluck(Arel.sql("location_area_places.id"), Arel.sql("location_area_places.coordinate_dependent"))
    matching, coordinate_dependent = candidates.partition { |_place_id, dependent| !dependent }
    return scope.where(photo_metadata: { photo_place_id: matching.map(&:first) }) if coordinate_dependent.empty?

    # Legacy town keys without a county depend on each photo's coordinates.
    # Keep that exact filter, but only for places that can belong to this area.
    joined(scope.where(photo_metadata: { photo_place_id: candidates.map(&:first) })).where("(#{ID_SQL}) = ?", id)
  end
  private_class_method :region_scope

  def self.nearby_buckets(id)
    match = /\Anearby-(-?\d{1,4})_(-?\d{1,4})\z/.match(id.to_s)
    return unless match

    latitude, longitude = match.captures.map(&:to_i)
    [ latitude, longitude ] if (-720..720).cover?(latitude) && (-1440..1440).cover?(longitude)
  end
  private_class_method :nearby_buckets
end
