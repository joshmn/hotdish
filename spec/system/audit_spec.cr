require "../spec_helper"
require "csv"
require "../../src/hotdish/web/presenters/audit_entries"

alias AuditEntries = Hotdish::Web::Presenters::AuditEntries

def seed_audit : Nil
  Hotdish::Audit.record("vm.create", Hotdish::Audit::Actor.new("admin", "10.0.0.1"), target: "web01")
  Hotdish::Audit.record("vm.delete", Hotdish::Audit::Actor.new("admin", "10.0.0.1"), target: "web02", result: Hotdish::Audit::Result::Failed)
  Hotdish::Audit.record("auth.login", Hotdish::Audit::Actor.new("ops", "10.0.0.2"))
  Hotdish::Audit.record("vm.start", Hotdish::Audit::Actor.new("admin", "10.0.0.3", "ci"), target: "100%_done", details: {note: "x"})
end

describe AuditEntries::Filter do
  it "filters by actor, action and target with contains matching" do
    seed_audit
    AuditEntries.entries(AuditEntries::Filter.new(actor: "ops"), 50).map(&.action).should eq(["auth.login"])
    AuditEntries.entries(AuditEntries::Filter.new(action: "vm."), 50).map(&.action).should eq(["vm.start", "vm.delete", "vm.create"])
    AuditEntries.entries(AuditEntries::Filter.new(target: "web0"), 50).map(&.target).should eq(["web02", "web01"])
    AuditEntries.entries(AuditEntries::Filter.new(actor: "admin", action: "delete"), 50).map(&.target).should eq(["web02"])
    AuditEntries.entries(AuditEntries::Filter.new, 50).size.should eq(4)
  end

  it "treats like wildcards as plain text" do
    seed_audit
    AuditEntries.entries(AuditEntries::Filter.new(target: "%"), 50).map(&.target).should eq(["100%_done"])
    AuditEntries.entries(AuditEntries::Filter.new(target: "_"), 50).map(&.target).should eq(["100%_done"])
    AuditEntries.entries(AuditEntries::Filter.new(actor: "'; DROP TABLE audit_log; --"), 50).should be_empty
    AuditEntries.count(AuditEntries::Filter.new).should eq(4)
  end

  it "filters by an inclusive date range in local time" do
    seed_audit
    today = Time.local.to_s("%F")
    yesterday = (Time.local - 1.day).to_s("%F")
    tomorrow = (Time.local + 1.day).to_s("%F")
    AuditEntries.count(AuditEntries::Filter.new(from: today, to: today)).should eq(4)
    AuditEntries.count(AuditEntries::Filter.new(from: tomorrow)).should eq(0)
    AuditEntries.count(AuditEntries::Filter.new(to: yesterday)).should eq(0)
    AuditEntries.count(AuditEntries::Filter.new(from: yesterday, to: tomorrow)).should eq(4)
  end

  it "reports bad dates" do
    AuditEntries::Filter.new(from: "yesterday").errors.should eq(["From isn't a date. Use YYYY-MM-DD."])
    AuditEntries::Filter.new(from: "2026-12-01", to: "2026-12-02").errors.should be_empty
    AuditEntries::Filter.new(to: "2026-13-45").errors.size.should eq(1)
  end

  it "builds a query string without empty fields" do
    filter = AuditEntries::Filter.new(actor: "admin", action: "vm.delete")
    filter.to_query.should eq("actor=admin&action=vm.delete")
    filter.to_query({"page" => "3"}).should eq("actor=admin&action=vm.delete&page=3")
    AuditEntries::Filter.new.to_query.should eq("")
  end

  it "filters by exact ip or by an ip prefix ending in a star" do
    seed_audit
    AuditEntries.entries(AuditEntries::Filter.new(ip: "10.0.0.1"), 50).map(&.action).should eq(["vm.delete", "vm.create"])
    AuditEntries.entries(AuditEntries::Filter.new(ip: "10.0.0."), 50).should be_empty
    AuditEntries.entries(AuditEntries::Filter.new(ip: "10.0.0.*"), 50).size.should eq(4)
    AuditEntries.entries(AuditEntries::Filter.new(ip: "10.0.0.3", actor: "admin"), 50).map(&.action).should eq(["vm.start"])
    AuditEntries::Filter.new(ip: "10.0.0.2").to_query.should eq("ip=10.0.0.2")
    AuditEntries::Filter.from_params({"ip" => " 10.0.0.2 "}).ip.should eq("10.0.0.2")
  end

  it "reads params" do
    filter = AuditEntries::Filter.from_params({"actor" => " admin ", "from" => "2026-12-01"})
    filter.actor.should eq("admin")
    filter.from.should eq("2026-12-01")
    filter.target.should eq("")
  end
end

describe AuditEntries do
  it "pages newest first" do
    seed_audit
    filter = AuditEntries::Filter.new
    AuditEntries.entries(filter, 2, 0).map(&.action).should eq(["vm.start", "auth.login"])
    AuditEntries.entries(filter, 2, 2).map(&.action).should eq(["vm.delete", "vm.create"])
    AuditEntries.entries(filter, 2, 4).should be_empty
  end

  it "applies a since cutoff" do
    seed_audit
    AuditEntries.entries(AuditEntries::Filter.new, 50, since: Time.utc - 1.hour).size.should eq(4)
    AuditEntries.entries(AuditEntries::Filter.new, 50, since: Time.utc + 1.hour).should be_empty
  end

  it "parses since values" do
    now = Time.utc(2026, 12, 1, 12, 0, 0)
    AuditEntries.parse_since("24h", now).should eq(Time.utc(2026, 11, 30, 12, 0, 0))
    AuditEntries.parse_since("30m", now).should eq(Time.utc(2026, 12, 1, 11, 30, 0))
    AuditEntries.parse_since("7d", now).should eq(Time.utc(2026, 11, 24, 12, 0, 0))
    AuditEntries.parse_since("2w", now).should eq(Time.utc(2026, 11, 17, 12, 0, 0))
    AuditEntries.parse_since("10s", now).should eq(Time.utc(2026, 12, 1, 11, 59, 50))
    AuditEntries.parse_since("", now).should be_nil
    AuditEntries.parse_since(nil, now).should be_nil
    AuditEntries.parse_since("yesterday", now).should be_nil
    AuditEntries.parse_since("-5h", now).should be_nil
    AuditEntries.parse_since("99999999999999999999d", now).should be_nil
    AuditEntries.parse_since("9223372036854775807w", now).should be_nil
    AuditEntries.parse_since("4000d", now).should be_nil
    AuditEntries.parse_since("3650d", now).should_not be_nil
  end

  it "neutralizes spreadsheet formulas in csv cells" do
    AuditEntries.csv_cell("=HYPERLINK(\"x\")").should eq("'=HYPERLINK(\"x\")")
    AuditEntries.csv_cell("+1").should eq("'+1")
    AuditEntries.csv_cell("@sum").should eq("'@sum")
    AuditEntries.csv_cell("-2").should eq("'-2")
    AuditEntries.csv_cell("web01").should eq("web01")
    AuditEntries.csv_cell(nil).should eq("")
  end

  it "exports every matching row as csv" do
    seed_audit
    Hotdish::Audit.record("vm.create", Hotdish::Audit::Actor.new("=cmd", "10.0.0.1"), target: "has,comma \"quote\"")
    io = IO::Memory.new
    AuditEntries.write_csv(io, AuditEntries::Filter.new(action: "vm.create"))
    rows = CSV.parse(io.to_s)
    rows[0].should eq(["id", "time", "actor", "token", "source_ip", "action", "target", "result", "details"])
    rows.size.should eq(3)
    rows[1][2].should eq("'=cmd")
    rows[1][6].should eq("has,comma \"quote\"")
    rows[2][6].should eq("web01")
    all = IO::Memory.new
    AuditEntries.write_csv(all, AuditEntries::Filter.new)
    CSV.parse(all.to_s).size.should eq(6)
  end

  it "exports more rows than one batch" do
    (AuditEntries::EXPORT_PAGE + 5).times { |index| Hotdish::Audit.record("bulk.row", target: index.to_s) }
    io = IO::Memory.new
    AuditEntries.write_csv(io, AuditEntries::Filter.new)
    rows = CSV.parse(io.to_s)
    rows.size.should eq(AuditEntries::EXPORT_PAGE + 5 + 1)
    rows.skip(1).map(&.first).uniq.size.should eq(AuditEntries::EXPORT_PAGE + 5)
  end

  it "serializes entries with parsed details" do
    seed_audit
    entry = AuditEntries.entries(AuditEntries::Filter.new(action: "vm.start"), 1).first
    json = JSON.parse(AuditEntries.entry_json(entry).to_json)
    json["actor"].as_s.should eq("admin")
    json["token_name"].as_s.should eq("ci")
    json["details"]["note"].as_s.should eq("x")
    json["result"].as_s.should eq("ok")
    json["hash"]?.should be_nil
  end

  it "keeps the chain verifiable after filtered reads" do
    seed_audit
    Hotdish::Audit.verify.should be_nil
  end
end

describe "audit chain across the ip change" do
  it "verifies old rows written without an ip next to new rows with one" do
    old_ts = Time.utc.to_unix - 86400 * 400
    prev = Hotdish::Audit::GENESIS
    details = %({"via":"old panel"})
    old_hash = Hotdish::Audit.row_hash(prev, old_ts, "josh", nil, nil, "vm.start", "web01", details, "ok")
    Hotdish.db.writer.exec("INSERT INTO audit_log (ts, actor, token_name, source_ip, action, target, details, result, prev_hash, hash) VALUES (?, 'josh', NULL, NULL, 'vm.start', 'web01', ?, 'ok', ?, ?)", old_ts, details, prev, old_hash)
    Hotdish::Audit.record("vm.stop", Hotdish::Audit::Actor.new("josh", "203.0.113.9", "deploy"), target: "web01")
    job_id = Hotdish::Jobs.enqueue("drift.refresh", host_id: 1_i64, actor: Hotdish::Audit::Actor.new("josh", "203.0.113.9")) { |_| }
    Hotdish::Jobs.wait_for_idle(2.seconds)
    Hotdish::Audit.record("drift.done", Hotdish::Jobs.find(job_id).not_nil!.audit_actor, target: "host:local")
    Hotdish::Audit.verify.should be_nil
    Hotdish.db.reader.query_all("SELECT source_ip FROM audit_log ORDER BY id", as: String?).should eq([nil, "203.0.113.9", "203.0.113.9"])
  end
end
