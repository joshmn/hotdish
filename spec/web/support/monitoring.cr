module WebSpec
  def sample_vm(stats : Hotdish::HostTypes::DomainStats, host_id : Int64 = 1_i64) : Nil
    Hotdish::Monitoring.store.record_domains(host_id, [stats], Hotdish::Monitoring.now_unix)
  end

  def sample_host(stats : Hotdish::HostTypes::HostStats, host_id : Int64 = 1_i64) : Nil
    Hotdish::Monitoring.store.record_host(host_id, stats, Hotdish::Monitoring.now_unix)
  end

  def stored_metric(subject : String, metric : String, ts : Int64, value : Float64, host_id : Int64 = 1_i64, table : String = "metrics_1m") : Nil
    Hotdish.db.writer.exec("INSERT INTO #{table} (host_id, subject, metric, ts, avg, max) VALUES (?, ?, ?, ?, ?, ?)", host_id, subject, metric, ts, value, value)
  end
end
