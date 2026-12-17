module Hotdish
  module Web
    module Helpers
      module Badges
        def state_dot(state : String) : String
          kind = case state
                 when "running", "ready", "succeeded", "ok", "passed", "online", "resolved"
                   "success"
                 when "failed", "failing", "crashed", "firing", "offline", "error"
                   "danger"
                 when "provisioning", "queued", "waiting", "deleting", "catching_up", "reconnecting", "warning", "paused", "in shutdown", "shutting_down", "shutdown"
                   "warning"
                 when "running_job", "info", "moving", "rescue"
                   "primary"
                 else
                   "secondary"
                 end
          label = state.tr("_", " ")
          %(<span class="d-inline-flex align-items-center gap-2"><span class="dot bg-#{kind}"></span>#{h(label[0..0].upcase + label[1..])}</span>)
        end

        def state_badge(state : String) : String
          state_dot(state)
        end

        def status_dot(kind : String, text : String) : String
          %(<span class="d-inline-flex align-items-center gap-2"><span class="dot bg-#{h(kind)}"></span>#{h(text)}</span>)
        end

        def label_badge(text : String, kind : String = "secondary") : String
          css = case kind
                when "warning" then "bg-warning-subtle text-warning-emphasis border border-warning-subtle"
                when "danger"  then "bg-danger-subtle text-danger-emphasis border border-danger-subtle"
                when "success" then "bg-success-subtle text-success-emphasis border border-success-subtle"
                when "primary" then "bg-primary-subtle text-primary-emphasis border border-primary-subtle"
                else                "bg-body-secondary text-body-secondary border"
                end
          %(<span class="badge #{css}">#{h(text)}</span>)
        end
      end
    end
  end
end
