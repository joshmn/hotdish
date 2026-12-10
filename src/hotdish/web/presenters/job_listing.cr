require "json"
require "../presenters/vm_presenter"
require "../presenters/api"
require "../presenters/pages"
require "../presenters/job_subjects"
require "../presenters/upcoming"

module Hotdish
  module Web
    module Presenters
      module JobListing
        extend self

        Log      = ::Log.for("web.jobs")
        MAX_LIST = 200

        record Filters, status : String, kind : String, host : String, hosts : Array({Int64, String}) do
          def any? : Bool
            status != "all" || kind != "all" || !host.empty?
          end
        end

        def summary(job : Hotdish::Jobs::Job, place : Hotdish::Jobs::Slots::Place? = nil) : NamedTuple
          {
            id: job.id, host_id: job.host_id, vm_id: job.vm_id, vm_name: job.vm_name, kind: job.kind, status: job.status,
            phase: job.phase, percent: job.percent, error: job.error, actor: job.actor,
            source_ip: job.source_ip, token_name: job.token_name, subject: job.subject,
            created_at: job.created_at, started_at: job.started_at, finished_at: job.finished_at,
            place: place_json(place),
          }
        end

        def place_json(place : Hotdish::Jobs::Slots::Place?) : NamedTuple(position: Int32, host_id: Int64, host_name: String)?
          place.try { |found| {position: found.position, host_id: found.host_id, host_name: found.host_name} }
        end

        def places_for(jobs : Array(Hotdish::Jobs::Job)) : Hash(Int64, Hotdish::Jobs::Slots::Place)
          Hotdish::Jobs::Slots.places(jobs.select(&.waiting?).map(&.id))
        end

        def filters_for(query : URI::Params) : Filters
          status = query["status"]?.to_s.strip.downcase
          status = "all" unless Hotdish::Jobs::Filter::STATUS_CHOICES.any? { |(key, _)| key == status }
          kind = query["kind"]?.to_s.strip.downcase
          kind = "all" unless Hotdish::Jobs::Filter.kind_choices.any? { |(key, _)| key == kind }
          hosts = Hotdish.db.reader.query_all("SELECT id, name FROM hosts ORDER BY name", as: {Int64, String})
          host = query["host"]?.to_s.strip
          host = "" unless hosts.any? { |(id, _)| id.to_s == host }
          Filters.new(status, kind, host, hosts)
        end

        def filter_for(filters : Filters) : Hotdish::Jobs::Filter
          Hotdish::Jobs::Filter.build(filters.status, filters.kind, filters.host.to_i64?)
        end

        def host_id_for(value : String) : Int64?
          text = value.strip
          Hotdish.db.reader.query_one?("SELECT id FROM hosts WHERE name = ? OR CAST(id AS TEXT) = ? ORDER BY name = ? DESC LIMIT 1", text, text, text, as: Int64)
        end
      end
    end
  end
end
