require "../presenters/job_listing"
require "json"
require "../controller"
require "../presenters/vm_presenter"
require "../presenters/api"
require "../presenters/pages"
require "../presenters/job_subjects"
require "../presenters/upcoming"

module Hotdish
  module Web
    module Controllers
      class JobsController < Controller
        include Presenters::JobListing

        def self.routes : Nil
          get "/jobs" do |env|
            JobsController.new(env).list
          rescue error : Hotdish::Web::Halt
            env.response.status_code = error.status
            error.body
          end
          get "/jobs/upcoming" do |env|
            JobsController.new(env).scheduled
          rescue error : Hotdish::Web::Halt
            env.response.status_code = error.status
            error.body
          end
          get "/jobs/:id" do |env|
            JobsController.new(env).details
          rescue error : Hotdish::Web::Halt
            env.response.status_code = error.status
            error.body
          end
          get "/jobs/:id/log.txt" do |env|
            JobsController.new(env).download_log
          rescue error : Hotdish::Web::Halt
            env.response.status_code = error.status
            error.body
          end
          post "/jobs/:id/cancel" do |env|
            JobsController.new(env).request_cancellation
          rescue error : Hotdish::Web::Halt
            env.response.status_code = error.status
            error.body
          end
          get "/api/v1/jobs" do |env|
            JobsController.new(env).api_list
          rescue error : Hotdish::Web::Halt
            env.response.status_code = error.status
            error.body
          end
          get "/api/v1/jobs/:id" do |env|
            JobsController.new(env).api_show
          rescue error : Hotdish::Web::Halt
            env.response.status_code = error.status
            error.body
          end
          get "/api/v1/jobs/:id/log" do |env|
            JobsController.new(env).api_log
          rescue error : Hotdish::Web::Halt
            env.response.status_code = error.status
            error.body
          end
          post "/api/v1/jobs/:id/cancel" do |env|
            JobsController.new(env).api_cancel
          rescue error : Hotdish::Web::Halt
            env.response.status_code = error.status
            error.body
          end
        end

        def list : String
          title = "Jobs"
          nav = "jobs"
          filters = filters_for(request.query_params)
          jobs = Hotdish::Jobs.list(MAX_LIST, filter: filter_for(filters))
          subject_paths = JobSubjects.paths_for(jobs)
          places = places_for(jobs)
          jobs_tab = "recent"
          env = context
          render "src/views/jobs/index.ecr", "src/views/layout.ecr"
        end

        def scheduled : String
          title = "Upcoming jobs"
          nav = "jobs"
          now = Time.local
          upcoming = Upcoming.items(now)
          jobs_tab = "upcoming"
          env = context
          render "src/views/jobs/upcoming.ecr", "src/views/layout.ecr"
        end

        def details : String
          job = find
          return not_found unless job
          title = "Job #{job.id}"
          nav = "jobs"
          subject_paths = JobSubjects.paths_for([job])
          place = job.waiting? ? Hotdish::Jobs::Slots.place(job.id) : nil
          context.set "scripts", "js/vms.js"
          env = context
          render "src/views/jobs/show.ecr", "src/views/layout.ecr"
        end

        def download_log : String
          job = find
          return not_found unless job
          context.response.content_type = "text/plain; charset=utf-8"
          context.response.headers["Content-Disposition"] = %(attachment; filename="job-#{job.id}-log.txt")
          context.response.headers["Cache-Control"] = "no-store"
          context.response.headers["X-Content-Type-Options"] = "nosniff"
          job.log
        end

        def request_cancellation : String
          job = find
          return not_found unless job
          if request_cancel(job)
            redirect_with(context, "/jobs/#{job.id}", "success", "Asked job #{job.id} to stop. It stops at the next safe point.")
          else
            redirect_with(context, "/jobs/#{job.id}", "error", "Job #{job.id} can't be cancelled.")
          end
        end

        def api_list : String?
          Api.call(context) { api_index }
        end

        def api_show : String?
          Api.call(context) do
            job = find!
            {job: job, place: place_json(job.waiting? ? Hotdish::Jobs::Slots.place(job.id) : nil)}.to_json
          end
        end

        def api_log : String?
          Api.call(context) do
            job = find!
            lines = job.lines.map { |line| {at_ms: line.at_ms, source: line.source, line: line.text} }
            {job_id: job.id, status: job.status, log: job.log, lines: lines}.to_json
          end
        end

        def api_cancel : String?
          Api.call(context) do
            job = find!
            raise Hotdish::VMs::Error.new("that job can't be cancelled") unless request_cancel(job)
            {cancelled: true, job_id: job.id}.to_json
          end
        end

        private def find : Hotdish::Jobs::Job?
          id = context.params.url["id"]?.try(&.to_i64?)
          id ? Hotdish::Jobs.find(id) : nil
        end

        private def find! : Hotdish::Jobs::Job
          find || raise Hotdish::VMs::NotFoundError.new("there's no job with that id")
        end

        private def not_found : String
          Pages.not_found(context, "jobs", "No such job", "There's no job with that id.", "/jobs", "Back to jobs")
        end

        private def api_index : String
          query = request.query_params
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

        private def request_cancel(job : Hotdish::Jobs::Job) : Bool
          accepted = JobText.cancellable?(job) && Hotdish::Jobs.cancel(job.id)
          Hotdish::Audit.record("job.cancel", actor(context), "job:#{job.id}", {"kind" => job.kind, "accepted" => accepted.to_s}, accepted ? Hotdish::Audit::Result::Ok : Hotdish::Audit::Result::Failed)
          accepted
        end
      end
    end
  end
end
