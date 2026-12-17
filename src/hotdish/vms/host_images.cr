require "./queries/host_image_list"
require "./commands/fetch_image"
require "./image_fetch_job"
require "./commands/delete_host_image"
require "./image_usage"
require "json"
require "../host"
require "../hosts"
require "../audit"
require "../events"
require "../jobs/runner"
require "./errors"
require "./images"
require "./systems"
require "./rescue"
require "./cached_images"

module Hotdish
  module VMs
    class ImageInUseError < Error
    end

    module HostImages
      record Row,
        file : String,
        image_id : Int64?,
        os_id : String?,
        label : String,
        arch : String,
        state : String,
        size_bytes : Int64?,
        downloaded_at : Int64?,
        published : String?,
        sha256 : String?,
        source_url : String?,
        used_by : Array(String),
        rescue_for : Array(String),
        custom : Bool,
        enabled : Bool do
        include JSON::Serializable

        def downloaded? : Bool
          state != "missing"
        end

        def missing? : Bool
          state == "missing"
        end

        def in_use? : Bool
          !used_by.empty? || !rescue_for.empty?
        end
      end

      record Listing, host_id : Int64, host_name : String, arch : String, rows : Array(Row), error : String?

      def self.listing(host : Host) : Listing
        Queries::HostImageList.new.listing(host)
      end

      def self.rows(host : Host, arch : String, files : Array(HostTypes::ImageFile), listed : Bool) : Array(Row)
        Queries::HostImageList.new.rows(host, arch, files, listed)
      end

      def self.build(file_name : String, image : Image, state : String, found : HostTypes::ImageFile?, used : Array(String), rescue_for : Array(String)) : Row
        Queries::HostImageList.new.build(file_name, image, state, found, used, rescue_for)
      end

      def self.rescue_users(host : Host, image : Image, vms : Array(VM)) : Array(String)
        Queries::HostImageList.new.rescue_users(host, image, vms)
      end

      def self.image_for(host : Host, os_id : String) : Image
        Queries::HostImageList.new.image_for(host, os_id)
      end

      def self.fetch(host : Host, image : Image, refresh : Bool, actor : Audit::Actor) : Int64
        Commands::FetchImage.new(host, image, refresh, actor).call
      end

      def self.run_fetch(host : Host, image : Image, refresh : Bool, actor : Audit::Actor, reporter : Jobs::Reporter) : Nil
        ImageFetchJob.new.run_fetch(host, image, refresh, actor, reporter)
      end

      def self.install_waiting : Nil
        ImageFetchJob.new.install_waiting
      end

      def self.delete(host : Host, file : String, actor : Audit::Actor) : Nil
        Commands::DeleteHostImage.new(host, file, actor).call
      end

      def self.refusal(host : Host, label : String, used : Array(String), rescue_for : Array(String)) : String
        ImageUsage.new.refusal(host, label, used, rescue_for)
      end

      def self.names(list : Array(String)) : String
        ImageUsage.new.names(list)
      end
    end
  end
end
