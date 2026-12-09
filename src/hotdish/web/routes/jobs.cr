require "kemal"
require "json"
require "../helpers"
require "../presenters/vm_presenter"
require "../presenters/api"
require "../presenters/pages"
require "../presenters/job_subjects"
require "../presenters/upcoming"

module Hotdish
  module Web
    module Routes
      module Jobs
        extend Helpers

        Log      = ::Log.for("web.jobs")
        MAX_LIST = 200

        record Filters, status : String, kind : String, host : String, hosts : Array({Int64, String}) do
          def any? : Bool
            status != "all" || kind != "all" || !host.empty?
          end
        end

        def self.draw : Nil
          get "/jobs" do |env|
            index(env)
          end

          get "/jobs/upcoming" do |env|
            upcoming(env)
          end

          get "/jobs/:id" do |env|
            show(env)
          end

          get "/jobs/:id/log.txt" do |env|
            log_text(env)
          end

          post "/jobs/:id/cancel" do |env|
            cancel(env)
          end

          get "/api/v1/jobs" do |env|
            Api.call(env) { api_index(env) }
          end

          get "/api/v1/jobs/:id" do |env|
            Api.call(env) do
              job = find!(env)
              {job: job, place: place_json(job.waiting? ? Hotdish::Jobs::Slots.place(job.id) : nil)}.to_json
            end
          end

          get "/api/v1/jobs/:id/log" do |env|
            Api.call(env) do
              job = find!(env)
              lines = job.lines.map { |line| {at_ms: line.at_ms, source: line.source, line: line.text} }
              {job_id: job.id, status: job.status, log: job.log, lines: lines}.to_json
            end
          end

          post "/api/v1/jobs/:id/cancel" do |env|
            Api.call(env) do
              job = find!(env)
              raise Hotdish::VMs::Error.new("that job can't be cancelled") unless request_cancel(env, job)
              {cancelled: true, job_id: job.id}.to_json
            end
          end
        end

        def self.find(env : HTTP::Server::Context) : Hotdish::Jobs::Job?
          id = env.params.url["id"]?.try(&.to_i64?)
          id ? Hotdish::Jobs.find(id) : nil
        end

        def self.find!(env : HTTP::Server::Context) : Hotdish::Jobs::Job
          find(env) || raise Hotdish::VMs::NotFoundError.new("there's no job with that id")
        end

        def self.not_found(env : HTTP::Server::Context) : String
          Pages.not_found(env, "jobs", "No such job", "There's no job with that id.", "/jobs", "Back to jobs")
        end

        def self.summary(job : Hotdish::Jobs::Job, place : Hotdish::Jobs::Slots::Place? = nil) : NamedTuple
          {
            id: job.id, host_id: job.host_id, vm_id: job.vm_id, vm_name: job.vm_name, kind: job.kind, status: job.status,
            phase: job.phase, percent: job.percent, error: job.error, actor: job.actor,
            source_ip: job.source_ip, token_name: job.token_name, subject: job.subject,
            created_at: job.created_at, started_at: job.started_at, finished_at: job.finished_at,
            place: place_json(place),
          }
        end

        def self.place_json(place : Hotdish::Jobs::Slots::Place?) : NamedTuple(position: Int32, host_id: Int64, host_name: String)?
          place.try { |found| {position: found.position, host_id: found.host_id, host_name: found.host_name} }
        end

        def self.places_for(jobs : Array(Hotdish::Jobs::Job)) : Hash(Int64, Hotdish::Jobs::Slots::Place)
          Hotdish::Jobs::Slots.places(jobs.select(&.waiting?).map(&.id))
        end

        def self.api_index(env : HTTP::Server::Context) : String
          query = env.params.query
          limit = (query["limit"]?.try(&.to_i?) || 50).clamp(1, MAX_LIST)
          subject_id = query["subject_id"]?.presence
          parsed_id = subject_id.try(&.to_i64?)
          raise Hotdish::VMs::ValidationError.new("subject_id must be a number") if subject_id && parsed_id.nil?
          host_id = query["host"]?.presence.try { |value| host_id_for(value) || raise Hotdish::VMs::ValidationError.new("there's no host called #{value}") }
          filter = begin
            Hotdish::Jobs::Filter.build(query["status"]?, query["kind"]?, host_id)
          rescue error : Hotdish::Jobs::FilterError
            raise Hotdish::VMs::ValidationError.new(error.message.to_s)
          end
          jobs = Hotdish::Jobs.list(limit,
            vm_name: query["vm"]?.presence,
            subject_type: query["subject_type"]?.presence,
            subject_id: parsed_id,
            filter: filter)
          places = places_for(jobs)
          {jobs: jobs.map { |job| summary(job, places[job.id]?) }}.to_json
        end

        def self.index(env : HTTP::Server::Context) : String
          title = "Jobs"
          nav = "jobs"
          filters = filters_for(env.params.query)
          jobs = Hotdish::Jobs.list(MAX_LIST, filter: filter_for(filters))
          subject_paths = JobSubjects.paths_for(jobs)
          places = places_for(jobs)
          jobs_tab = "recent"
          render "src/views/jobs/index.ecr", "src/views/layout.ecr"
        end

        def self.upcoming(env : HTTP::Server::Context) : String
          title = "Upcoming jobs"
          nav = "jobs"
          now = Time.local
          upcoming = Upcoming.items(now)
          jobs_tab = "upcoming"
          render "src/views/jobs/upcoming.ecr", "src/views/layout.ecr"
        end

        def self.filters_for(query : URI::Params) : Filters
          status = query["status"]?.to_s.strip.downcase
          status = "all" unless Hotdish::Jobs::Filter::STATUS_CHOICES.any? { |(key, _)| key == status }
          kind = query["kind"]?.to_s.strip.downcase
          kind = "all" unless Hotdish::Jobs::Filter.kind_choices.any? { |(key, _)| key == kind }
          hosts = Hotdish.db.reader.query_all("SELECT id, name FROM hosts ORDER BY name", as: {Int64, String})
          host = query["host"]?.to_s.strip
          host = "" unless hosts.any? { |(id, _)| id.to_s == host }
          Filters.new(status, kind, host, hosts)
        end

        def self.filter_for(filters : Filters) : Hotdish::Jobs::Filter
          Hotdish::Jobs::Filter.build(filters.status, filters.kind, filters.host.to_i64?)
        end

        def self.host_id_for(value : String) : Int64?
          text = value.strip
          Hotdish.db.reader.query_one?("SELECT id FROM hosts WHERE name = ? OR CAST(id AS TEXT) = ? ORDER BY name = ? DESC LIMIT 1", text, text, text, as: Int64)
        end

        def self.show(env : HTTP::Server::Context) : String
          job = find(env)
          return not_found(env) unless job
          title = "Job #{job.id}"
          nav = "jobs"
          subject_paths = JobSubjects.paths_for([job])
          place = job.waiting? ? Hotdish::Jobs::Slots.place(job.id) : nil
          env.set "scripts", "js/vms.js"
          render "src/views/jobs/show.ecr", "src/views/layout.ecr"
        end

        def self.log_text(env : HTTP::Server::Context) : String
          job = find(env)
          return not_found(env) unless job
          env.response.content_type = "text/plain; charset=utf-8"
          env.response.headers["Content-Disposition"] = %(attachment; filename="job-#{job.id}-log.txt")
          env.response.headers["Cache-Control"] = "no-store"
          env.response.headers["X-Content-Type-Options"] = "nosniff"
          job.log
        end

        def self.request_cancel(env : HTTP::Server::Context, job : Hotdish::Jobs::Job) : Bool
          accepted = JobText.cancellable?(job) && Hotdish::Jobs.cancel(job.id)
          Hotdish::Audit.record("job.cancel", actor(env), "job:#{job.id}", {"kind" => job.kind, "accepted" => accepted.to_s}, accepted ? Hotdish::Audit::Result::Ok : Hotdish::Audit::Result::Failed)
          accepted
        end

        def self.cancel(env : HTTP::Server::Context) : String
          job = find(env)
          return not_found(env) unless job
          if request_cancel(env, job)
            redirect_with(env, "/jobs/#{job.id}", "success", "Asked job #{job.id} to stop. It stops at the next safe point.")
          else
            redirect_with(env, "/jobs/#{job.id}", "error", "Job #{job.id} can't be cancelled.")
          end
        end
      end
    end
  end
end
