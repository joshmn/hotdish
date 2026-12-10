require "./job_subjects"
require "./job_text"
require "./job_listing"

module Hotdish
  module Web
    module Presenters
      record JobRow,
        job : Hotdish::Jobs::Job,
        label : String,
        heading : String,
        subject_label : String,
        subject_type : String,
        subject_path : String?,
        place_line : String?,
        finished : Bool,
        cancellable : Bool,
        percent : Float64,
        began : Int64,
        elapsed : Int64?,
        rate : Int64?,
        eta_seconds : Int64? do
        def self.build(job : Hotdish::Jobs::Job, paths : Hash({String, Int64}, String), place : Hotdish::Jobs::Slots::Place? = nil, now : Int64 = Time.utc.to_unix) : self
          subject = job.subject
          label = JobText.label(job.kind)
          began = job.started_at || job.created_at
          elapsed = job.finished_at.try { |finished| finished - began } || (job.started_at ? now - began : nil)
          percent = (job.percent || (job.status == "succeeded" ? 100.0 : 0.0)).clamp(0.0, 100.0)
          new(job, label, label + (job.vm_name ? " #{job.vm_name}" : ""), subject.label, JobSubjects.type_label(subject.type), JobSubjects.lookup(subject, paths), JobText.line(place), job.finished?, JobText.cancellable?(job), percent, began, elapsed, job.rate, job.eta_seconds)
        end

        def self.build_all(jobs : Array(Hotdish::Jobs::Job), paths : Hash({String, Int64}, String), places : Hash(Int64, Hotdish::Jobs::Slots::Place)) : Array(self)
          now = Time.utc.to_unix
          jobs.map { |job| build(job, paths, places[job.id]?, now) }
        end
      end
    end
  end
end
