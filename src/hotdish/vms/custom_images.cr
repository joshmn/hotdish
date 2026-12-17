require "./custom_image_repository"
require "./inputs/custom_image"
require "./commands/add_custom_image"
require "./commands/update_custom_image"
require "./commands/delete_custom_image"
require "./image_cleanup"
require "digest/sha256"
require "uri"
require "../os_profiles"
require "../settings"
require "../audit"
require "../hosts"
require "../isos"
require "./errors"
require "./images"
require "./systems"
require "./host_images"

module Hotdish
  module VMs
    module CustomImages
      PREFIX      = "custom-"
      LABEL_LIMIT = 60
      SLUG_LIMIT  = 40
      ARCHES      = {"amd64", "arm64"}

      record Input, name : String?, url : String?, checksum : String?, arch : String? = nil, like : String? = nil

      def self.all : Array(Image)
        CustomImageRepository.new.all
      end

      def self.find!(ref : String) : Image
        CustomImageRepository.new.find!(ref)
      end

      def self.slug_for(label : String) : String
        Inputs::CustomImage.new.slug_for(label)
      end

      def self.file_for(id : String, url : String, checksum : String) : String
        Inputs::CustomImage.new.file_for(id, url, checksum)
      end

      def self.check_label!(raw : String?) : String
        Inputs::CustomImage.new.check_label!(raw)
      end

      def self.check_url!(raw : String?) : String
        Inputs::CustomImage.new.check_url!(raw)
      end

      def self.check_checksum!(raw : String?) : String
        Inputs::CustomImage.new.check_checksum!(raw)
      end

      def self.check_like!(raw : String?) : String
        Inputs::CustomImage.new.check_like!(raw)
      end

      def self.check_arch!(raw : String?) : String
        Inputs::CustomImage.new.check_arch!(raw)
      end

      def self.add(input : Input, actor : Audit::Actor) : Image
        Commands::AddCustomImage.new(input, actor).call
      end

      def self.update(image : Image, input : Input, actor : Audit::Actor) : Image
        Commands::UpdateCustomImage.new(image, input, actor).call
      end

      def self.users_by_image : Hash(Int64, Array(String))
        CustomImageRepository.new.users_by_image
      end

      def self.users(image : Image) : Array(String)
        CustomImageRepository.new.users(image)
      end

      def self.delete(image : Image, actor : Audit::Actor) : Nil
        Commands::DeleteCustomImage.new(image, actor).call
      end

      def self.clean_up(file : String) : Nil
        ImageCleanup.new.clean_up(file)
      end
    end
  end
end
