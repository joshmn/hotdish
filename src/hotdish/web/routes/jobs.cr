require "kemal"
require "json"
require "../helpers"
require "./vms"

module Hotdish
  module Web
    module Routes
      module Jobs
        extend Helpers

        def self.draw : Nil
          get "/jobs" do |env|
            index(env)
          end

          get "/jobs/:id" do |env|
            show(env)
          end

          post "/jobs/:id/cancel" do |env|
            cancel(env)
          end

          get "/api/v1/jobs/:id" do |env|
            api_show(env)
          end

          post "/api/v1/jobs/:id/cancel" do |env|
            api_cancel(env)
          end
        end

        def self.job_id(env : HTTP::Server::Context) : Int64?
          env.params.url["id"]?.try(&.to_i64?)
        end

        def self.index(env : HTTP::Server::Context) : String
          title = "Jobs"
          nav = "jobs"
          jobs = Hotdish::Jobs.recent(100)
          render "src/views/jobs/index.ecr", "src/views/layout.ecr"
        end

        def self.show(env : HTTP::Server::Context) : String
          id = job_id(env)
          job = id ? Hotdish::Jobs.find(id) : nil
          return redirect_with(env, "/jobs", "error", "There's no job with that id.") unless job
          title = "Job #{job.id}"
          nav = "jobs"
          env.set "scripts", "js/vms.js"
          render "src/views/jobs/show.ecr", "src/views/layout.ecr"
        end

        def self.request_cancel(env : HTTP::Server::Context, job : Hotdish::Jobs::Job) : Bool
          accepted = !job.finished? && Hotdish::Jobs.cancel(job.id)
          Hotdish::Audit.record("job.cancel", actor(env), "job:#{job.id}", {"kind" => job.kind, "accepted" => accepted.to_s}, accepted ? Hotdish::Audit::Result::Ok : Hotdish::Audit::Result::Failed)
          accepted
        end

        def self.cancel(env : HTTP::Server::Context) : String
          id = job_id(env)
          job = id ? Hotdish::Jobs.find(id) : nil
          return redirect_with(env, "/jobs", "error", "There's no job with that id.") unless job
          if request_cancel(env, job)
            redirect_with(env, "/jobs/#{job.id}", "success", "Asked job #{job.id} to stop. It ends at its next safe point.")
          else
            redirect_with(env, "/jobs/#{job.id}", "error", "Job #{job.id} isn't running, so there is nothing to cancel.")
          end
        end

        def self.api_show(env : HTTP::Server::Context) : String
          env.response.content_type = "application/json"
          id = job_id(env)
          job = id ? Hotdish::Jobs.find(id) : nil
          unless job
            env.response.status_code = 404
            return {error: "there's no job with that id"}.to_json
          end
          {job: job}.to_json
        end

        def self.api_cancel(env : HTTP::Server::Context) : String
          env.response.content_type = "application/json"
          id = job_id(env)
          job = id ? Hotdish::Jobs.find(id) : nil
          unless job
            env.response.status_code = 404
            return {error: "there's no job with that id"}.to_json
          end
          unless request_cancel(env, job)
            env.response.status_code = 409
            return {error: "job #{job.id} isn't running"}.to_json
          end
          {cancelled: true, job_id: job.id}.to_json
        end
      end
    end
  end
end
