# frozen_string_literal: true

class Media
  include Singleton
  include Turbo::Broadcastable
  extend ActiveModel::Naming

  class << self
    def sync(type, file_paths = [])
      return if file_paths.blank?

      case type
      when :added
        add_files(file_paths)
      when :removed
        remove_files(file_paths)
      when :modified
        remove_files(file_paths)
        add_files(file_paths)
      end
    end

    def syncing?
      Rails.cache.fetch("media_syncing") { false }
    end

    def syncing=(is_syncing)
      return if is_syncing == syncing?
      Rails.cache.write("media_syncing", is_syncing, expires_in: 1.hour)
    end

    def clean_up(file_hashes = [])
      Song.where.not(md5_hash: file_hashes).destroy_all if file_hashes.present?

      # Clean up no content albums and artist.
      Album.where.missing(:songs).destroy_all
      Artist.where.missing(:songs, :albums).destroy_all
    end

    def fetch_external_metadata
      return unless Setting.discogs_token.present?

      jobs = []

      Artist.lack_metadata.find_each do |artist|
        jobs << AttachCoverImageFromDiscogsJob.new(artist)
      end

      Album.lack_metadata.find_each do |album|
        jobs << AttachCoverImageFromDiscogsJob.new(album)
      end

      ActiveJob.perform_all_later(jobs)
    end

    private

    def add_files(file_paths)
      file_paths.map do |file_path|
        file_info = MediaFile.file_info(file_path)
        file_info[:md5_hash] if attach(file_info)
      rescue
        next
      end.compact
    end

    def remove_files(file_paths)
      file_path_hashes = file_paths.map { |file_path| MediaFile.get_md5_hash(file_path) }
      Song.where(file_path_hash: file_path_hashes).destroy_all

      clean_up
    end

    def attach(file_info)
      artist = Artist.create_or_find_by!(name: file_info[:artist_name] || Artist::UNKNOWN_NAME)
      album_artist = album_artist_for(artist, file_info[:albumartist_name])

      album_attributes = album_info(file_info)

      album = Album.create_or_find_by!(
        artist_id: album_artist.id,
        name: file_info[:album_name] || Album::UNKNOWN_NAME
      ) do |item|
        item.attributes = album_attributes
      end

      album.update!(album_attributes)

      attach_cover_image(album, file_info[:image])

      song_attributes = song_info(file_info).merge(album_id: album.id, artist_id: artist.id)

      Song.create_or_find_by!(md5_hash: file_info[:md5_hash]) do |item|
        item.attributes = song_attributes
      end.update!(song_attributes)
    end

    def attach_cover_image(album, image)
      return if image.blank? || album.has_cover_image?

      album.cover_image.attach(image)
    end

    def song_info(file_info)
      file_info.slice(:name, :tracknum, :discnum, :duration, :file_path, :file_path_hash, :bit_depth, :lyrics).compact
    end

    def album_info(file_info)
      file_info.slice(:year, :genre).compact
    end

    def album_artist_for(artist, name)
      return artist if name.blank?

      name = Artist::VARIOUS_NAME if name.casecmp?(Artist::VARIOUS_NAME)
      album_artist = name == artist.name ? artist : Artist.create_or_find_by!(name: name)
      album_artist.update!(various: true) if name == Artist::VARIOUS_NAME && !album_artist.various?

      album_artist
    end
  end
end
