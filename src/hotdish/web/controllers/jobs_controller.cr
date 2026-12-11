require "../presenters/job_listing"
require "../presenters/job_row"
require "../presenters/upcoming_page"
require "json"
require "../controller"
require "../presenters/vm_presenter"
require "../api"
require "../pages"
require "../presenters/job_subjects"
require "../presenters/upcoming"

module Hotdish
  module Web
    module Controllers
      class JobsController < Controller
        include Presenters::JobListing

        def self.routes : Nil
          Amber::Server.router.draw :web do
            route :get, "/jobs", JobsController, :list
            route :head, "/jobs", JobsController, :list
            route :get, "/jobs/upcoming", JobsController, :scheduled
            route :head, "/jobs/upcoming", JobsController, :scheduled
            route :get, "/jobs/:id", JobsController, :details
            route :head, "/jobs/:id", JobsController, :details
            route :get, "/jobs/:id/log.txt", JobsController, :download_log
            route :head, "/jobs/:id/log.txt", JobsController, :download_log
            route :post, "/jobs/:id/cancel", JobsController, :request_cancellation
            route :get, "/api/v1/jobs", JobsController, :api_list
            route :head, "/api/v1/jobs", JobsController, :api_list
            route :get, "/api/v1/jobs/:id", JobsController, :api_show
            route :head, "/api/v1/jobs/:id", JobsController, :api_show
            route :get, "/api/v1/jobs/:id/log", JobsController, :api_log
            route :head, "/api/v1/jobs/:id/log", JobsController, :api_log
            route :post, "/api/v1/jobs/:id/cancel", JobsController, :api_cancel
          end
        end

        def list : String
          title = "Jobs"
          nav = "jobs"
          filters = filters_for(request.query_params)
          jobs = Hotdish::Jobs.list(MAX_LIST, filter: filter_for(filters))
          subject_paths = Presenters::JobSubjects.paths_for(jobs)
          places = places_for(jobs)
          job_rows = Presenters::JobRow.build_all(jobs, subject_paths, places)
          status_choices = Hotdish::Jobs::Filter::STATUS_CHOICES
          kind_choices = Hotdish::Jobs::Filter.kind_choices
          jobs_tab = "recent"
          application_layout = Presenters::ApplicationLayout.load(context)
          render "jobs/index.ecr"
        end

        def scheduled : String
          title = "Upcoming jobs"
          nav = "jobs"
          now = Time.local
          upcoming_page = Presenters::UpcomingPage.build(Presenters::Upcoming.items(now), now)
          jobs_tab = "upcoming"
          application_layout = Presenters::ApplicationLayout.load(context)
          render "jobs/upcoming.ecr"
        end

        def details : String
          job = find
          return not_found unless job
          title = "Job #{job.id}"
          nav = "jobs"
          subject_paths = Presenters::JobSubjects.paths_for([job])
          place = job.waiting? ? Hotdish::Jobs::Slots.place(job.id) : nil
          job_row = Presenters::JobRow.build(job, subject_paths, place)
          job_log = job.log
          context.page.scripts = "js/vms.js"
          application_layout = Presenters::ApplicationLayout.load(context)
          render "jobs/show.ecr"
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
          id = request.matched_route.params["id"]?.try(&.to_i64?)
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
          accepted = Presenters::JobText.cancellable?(job) && Hotdish::Jobs.cancel(job.id)
          Hotdish::Audit.record("job.cancel", actor(context), "job:#{job.id}", {"kind" => job.kind, "accepted" => accepted.to_s}, accepted ? Hotdish::Audit::Result::Ok : Hotdish::Audit::Result::Failed)
          accepted
        end
      end
    end
  end
end
